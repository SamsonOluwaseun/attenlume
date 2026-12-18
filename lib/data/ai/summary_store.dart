// File-system checks here guard paths before reads and writes, as in
// TranscriptStore.
// ignore_for_file: avoid_slow_async_io
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../../domain/ai/session_summary.dart';
import '../../domain/transcription/transcript.dart' show validateTranscriptId;
import '../filesystem/move_merging.dart';

/// Saved session summaries (P3-02): `summaries-v1/<activityId>.json` under
/// the app data folder, beside `transcripts-v1/`. One summary per session;
/// a new one replaces the old. Writes go to a sibling temporary file first,
/// so a failed write keeps the previous summary.
class SummaryStore {
  SummaryStore(Directory root) : _root = root.absolute;

  final Directory _root;
  static int _temporaryId = 0;

  /// One lock per summary file, shared by every store instance [P1-61].
  static final Map<String, Future<void>> _locks = {};

  /// Summaries of sessions deleted in this app run [P1-61]. A summary still
  /// being made when its session is deleted must not be saved back.
  static final Set<String> _deleted = {};
  static const maxBytes = 1024 * 1024;

  Directory get _directory =>
      Directory.fromUri(_root.uri.resolve('summaries-v1/'));

  File _file(String activityId) => File.fromUri(
    _directory.uri.resolve('${validateTranscriptId(activityId)}.json'),
  );

  /// Null when there is none. Throws [FormatException] when the file
  /// cannot be read as a summary; saving a new one replaces it.
  Future<SessionSummary?> load(String activityId) async {
    final file = _file(activityId);
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
        FileSystemEntityType.file) {
      return null;
    }
    if (await file.length() > maxBytes) {
      throw const FormatException('Saved summary is too large');
    }
    final json = jsonDecode(await file.readAsString());
    if (json is! Map<String, dynamic>) {
      throw const FormatException('Saved summary is not an object');
    }
    final summary = SessionSummary.fromJson(json);
    if (summary.activityId != activityId) {
      throw const FormatException('Saved summary belongs to another session');
    }
    return summary;
  }

  Future<void> save(SessionSummary summary) async {
    final bytes = utf8.encode(jsonEncode(summary.toJson()));
    if (bytes.length > maxBytes) throw ArgumentError('Summary is too large');
    final file = _file(summary.activityId);
    await _locked(file, () async {
      if (_deleted.contains(_key(file))) {
        throw StateError('This session was deleted; its summary is not saved');
      }
      await _checkDirectory(create: true);
      final temp = File('${file.path}.tmp-$pid-${_temporaryId++}');
      try {
        await temp.writeAsBytes(bytes, flush: true);
        await temp.rename(file.path);
      } finally {
        if (await temp.exists()) await temp.delete();
      }
    });
  }

  /// Removes the summary of a deleted session [P1-61]. See [deleteAll].
  Future<void> delete(String activityId) async {
    final failed = await deleteAll([activityId]);
    if (failed.isNotEmpty) throw failed.values.first;
  }

  /// Removes the summaries of sessions being deleted [P1-61], with any copy
  /// a save cut short left behind (one folder scan for the batch). Folders
  /// that are links or files are refused, never followed, as when saving.
  /// Later saves for these sessions are refused until [allowSaves]. Returns
  /// the sessions that failed, with their errors.
  Future<Map<String, Object>> deleteAll(Iterable<String> activityIds) async {
    final failed = <String, Object>{};
    final ids = [for (final id in activityIds) validateTranscriptId(id)];
    for (final id in ids) {
      final file = _file(id);
      try {
        await _locked(file, () async {
          _deleted.add(_key(file));
          await _checkDirectory();
          final type = await FileSystemEntity.type(
            file.path,
            followLinks: false,
          );
          if (type != FileSystemEntityType.notFound &&
              type != FileSystemEntityType.file) {
            throw const FileSystemException(
              'Saved summary must be a regular file',
            );
          }
          if (type == FileSystemEntityType.file) await file.delete();
        });
      } on Object catch (error) {
        failed[id] = error;
      }
    }
    await _deleteTemporaries(ids, failed);
    return failed;
  }

  /// Moves the summaries of sessions whose conference is being deleted into
  /// [into] (`<id>.json`), and deletes any copy a save cut short left
  /// behind (ADR-087) [P1-64]. Same lock and checks as [deleteAll]; later
  /// saves for these sessions are refused until [restoreAll] or
  /// [allowSaves]. Returns the sessions that failed, with their errors.
  Future<Map<String, Object>> stageAll(
    Iterable<String> activityIds,
    Directory into,
  ) async {
    final failed = <String, Object>{};
    final ids = [for (final id in activityIds) validateTranscriptId(id)];
    for (final id in ids) {
      final file = _file(id);
      try {
        await _locked(file, () async {
          _deleted.add(_key(file));
          await _checkDirectory();
          final type = await FileSystemEntity.type(
            file.path,
            followLinks: false,
          );
          if (type == FileSystemEntityType.notFound) return;
          if (type != FileSystemEntityType.file) {
            throw const FileSystemException(
              'Saved summary must be a regular file',
            );
          }
          await into.create(recursive: true);
          await file.rename(p.join(into.path, '$id.json'));
        });
      } on Object catch (error) {
        failed[id] = error;
      }
    }
    await _deleteTemporaries(ids, failed);
    return failed;
  }

  /// Puts back the summaries [stageAll] moved into [from], never
  /// overwriting one saved meanwhile, then allows saves again (ADR-087)
  /// [P1-64]. Returns how many could not be put back; they stay in [from].
  Future<int> restoreAll(Iterable<String> activityIds, Directory from) async {
    var left = 0;
    for (final id in activityIds) {
      final file = _file(id);
      left += await _locked(file, () async {
        try {
          final staged = p.join(from.path, '$id.json');
          if (await FileSystemEntity.type(staged, followLinks: false) ==
              FileSystemEntityType.notFound) {
            return 0;
          }
          await _checkDirectory();
          return await moveMerging(staged, file.path);
        } finally {
          allowSaves([id]);
        }
      });
    }
    return left;
  }

  /// Deletes copies a save cut short left behind (`<id>.json.tmp-*`) for
  /// [ids] not already in [failed], adding any that fail (one folder scan).
  Future<void> _deleteTemporaries(
    List<String> ids,
    Map<String, Object> failed,
  ) async {
    final pending = {
      for (final id in ids)
        if (!failed.containsKey(id)) '$id.json.tmp-': id,
    };
    if (pending.isEmpty) return;
    try {
      if (await _directory.exists()) {
        await for (final entry in _directory.list(followLinks: false)) {
          if (entry is! File) continue;
          final name = entry.uri.pathSegments.lastWhere((p) => p.isNotEmpty);
          final dot = name.indexOf('.json.tmp-');
          if (dot <= 0) continue;
          final id = pending[name.substring(0, dot + '.json.tmp-'.length)];
          if (id == null) continue;
          try {
            await entry.delete();
          } on Object catch (error) {
            failed[id] = error;
          }
        }
      }
    } on Object catch (error) {
      for (final id in pending.values) {
        failed.putIfAbsent(id, () => error);
      }
    }
  }

  /// Saves for these sessions are allowed again: their deletion did not go
  /// ahead [P1-61].
  void allowSaves(Iterable<String> activityIds) {
    for (final id in activityIds) {
      _deleted.remove(_key(_file(id)));
    }
  }

  static String _key(File file) => Platform.isWindows
      ? file.absolute.path.toLowerCase()
      : file.absolute.path;

  Future<T> _locked<T>(File file, Future<T> Function() action) async {
    final key = _key(file);
    final previous = _locks[key] ?? Future<void>.value();
    final complete = Completer<void>();
    _locks[key] = complete.future;
    await previous;
    try {
      return await action();
    } finally {
      complete.complete();
      if (identical(_locks[key], complete.future)) {
        _locks.remove(key)?.ignore();
      }
    }
  }

  Future<void> _checkDirectory({bool create = false}) async {
    for (final directory in [_root, _directory]) {
      // A path ending in a separator is reported as not found, which would
      // let a link or file in a folder's place pass this check [P1-61].
      final type = await FileSystemEntity.type(
        _withoutTrailingSeparator(directory.path),
        followLinks: false,
      );
      if (type != FileSystemEntityType.notFound &&
          type != FileSystemEntityType.directory) {
        throw const FileSystemException(
          'Summary folders must not be links or files',
        );
      }
      if (create && type == FileSystemEntityType.notFound) {
        await directory.create(recursive: true);
      }
    }
  }

  static String _withoutTrailingSeparator(String path) {
    var end = path.length;
    while (end > 1 && (path[end - 1] == '/' || path[end - 1] == r'\')) {
      end--;
    }
    return path.substring(0, end);
  }
}
