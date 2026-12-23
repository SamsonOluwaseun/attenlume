// Disk operations stay asynchronous so persistence cannot block recording UI.
// ignore_for_file: avoid_slow_async_io

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../../domain/transcription/transcript.dart';
import '../filesystem/move_merging.dart';

enum TranscriptLoadState { missing, ready, corrupt, unavailable }

class TranscriptLoadResult {
  const TranscriptLoadResult(this.state, {this.document, this.message});

  final TranscriptLoadState state;
  final TranscriptDocument? document;
  final String? message;
}

/// Atomic, UTF-8 local persistence for completed segments (FR-TRN-06/08/09).
///
/// Owns only `root/transcripts-v1/<activity>/<segment>.json`. There is deliberately
/// no delete operation and no relationship to model removal or audio writes.
/// [carry] renames transcripts a trim or split replaced to
/// `<segment>.json.superseded-<ms>` beside them (ADR-081); they are kept.
/// Atomic replacement uses a sibling temporary file, flushed before rename.
/// App-process writers serialize, including separate store instances; arbitrary
/// external writers/processes are not supported. A failed write keeps old text.
class TranscriptStore {
  TranscriptStore(Directory root) : _root = root.absolute;

  final Directory _root;
  static final Map<String, Future<void>> _writers = {};

  /// Session folders deleted in this app run [P1-61]. A transcription still
  /// running when its session is deleted must not save its text back.
  static final Set<String> _deleted = {};
  static int _temporaryId = 0;
  static const maxDocumentBytes = 16 * 1024 * 1024;

  Directory get _directory =>
      Directory.fromUri(_root.uri.resolve('transcripts-v1/'));

  File _file(String activityId, String segmentId) {
    validateTranscriptId(activityId);
    validateTranscriptId(segmentId);
    return File.fromUri(_directory.uri.resolve('$activityId/$segmentId.json'));
  }

  Future<void> _checkPath(File file, {bool create = false}) async {
    for (final directory in [_root, _directory, file.parent]) {
      // A path ending in a separator is reported as not found, which would
      // let a link or file in a folder's place pass this check [P1-61].
      final type = await FileSystemEntity.type(
        _withoutTrailingSeparator(directory.path),
        followLinks: false,
      );
      if (type != FileSystemEntityType.notFound &&
          type != FileSystemEntityType.directory) {
        throw const FileSystemException(
          'Transcript directories must not be links or files',
        );
      }
      if (create && type == FileSystemEntityType.notFound) {
        await directory.create(recursive: true);
      }
    }
    final type = await FileSystemEntity.type(file.path, followLinks: false);
    if (type != FileSystemEntityType.notFound &&
        type != FileSystemEntityType.file) {
      throw const FileSystemException(
        'Transcript document must be a regular file',
      );
    }
  }

  Future<TranscriptLoadResult> load({
    required String activityId,
    required String segmentId,
  }) async {
    final file = _file(activityId, segmentId);
    try {
      await _checkPath(file);
      if (!await file.exists()) {
        return const TranscriptLoadResult(TranscriptLoadState.missing);
      }
      if (await file.length() > maxDocumentBytes) {
        return const TranscriptLoadResult(
          TranscriptLoadState.corrupt,
          message: 'Transcript exceeds the supported size.',
        );
      }
      final json = jsonDecode(utf8.decode(await file.readAsBytes()));
      if (json is! Map<String, dynamic>) {
        throw const FormatException('Expected transcript object');
      }
      final document = TranscriptDocument.fromJson(json);
      if (document.activityId != activityId ||
          document.segmentId != segmentId) {
        throw const FormatException(
          'Transcript identifiers do not match its file',
        );
      }
      return TranscriptLoadResult(
        TranscriptLoadState.ready,
        document: document,
      );
    } on FileSystemException {
      return const TranscriptLoadResult(
        TranscriptLoadState.unavailable,
        message: 'Transcript could not be read safely.',
      );
    } on FormatException {
      return const TranscriptLoadResult(
        TranscriptLoadState.corrupt,
        message: 'Saved transcript is not valid. Original audio is unchanged.',
      );
    } on ArgumentError {
      return const TranscriptLoadResult(
        TranscriptLoadState.corrupt,
        message: 'Saved transcript contains invalid values. Original audio is unchanged.',
      );
    }
  }

  /// Discovers completed local records after restart. For diagnostics, use
  /// [inspectDocuments], which retains corrupt/unavailable entries as states.
  ///
  /// [activityIds] limits the scan to those sessions: other sessions'
  /// folders are not opened (P3-03).
  Future<List<TranscriptDocument>> listDocuments({
    String? activityId,
    Set<String>? activityIds,
  }) async => [
    for (final result in (await inspectDocuments(
      activityId: activityId,
      activityIds: activityIds,
    )).values)
      if (result.state == TranscriptLoadState.ready) result.document!,
  ];

  /// Keys are safe activity/segment identifiers; temporary files are ignored.
  Future<Map<String, TranscriptLoadResult>> inspectDocuments({
    String? activityId,
    Set<String>? activityIds,
  }) async {
    if (activityId != null) validateTranscriptId(activityId);
    await _checkPath(_file(activityId ?? 'scan', 'scan'));
    if (!await _directory.exists()) return {};
    final results = <String, TranscriptLoadResult>{};
    final directories = await _directory.list(followLinks: false).toList();
    directories.sort((a, b) => a.path.compareTo(b.path));
    for (final directory in directories) {
      if (directory is! Directory) continue;
      final id = directory.uri.pathSegments.lastWhere(
        (part) => part.isNotEmpty,
      );
      try {
        validateTranscriptId(id);
      } on ArgumentError {
        continue;
      }
      if (activityId != null && activityId != id) continue;
      if (activityIds != null && !activityIds.contains(id)) continue;
      // A session deleted in this app run is skipped, and one deleted while
      // this scan runs is not an error for the others [P1-61].
      if (_deleted.contains(_folderKey(_file(id, 'scan')))) continue;
      final List<FileSystemEntity> entries;
      try {
        entries = await directory.list(followLinks: false).toList();
      } on FileSystemException {
        if (!await directory.exists()) continue;
        rethrow;
      }
      entries.sort((a, b) => a.path.compareTo(b.path));
      for (final entry in entries) {
        final name = entry.uri.pathSegments.lastWhere(
          (part) => part.isNotEmpty,
        );
        if (!name.endsWith('.json')) continue;
        final segment = name.substring(0, name.length - 5);
        try {
          validateTranscriptId(segment);
        } on ArgumentError {
          continue;
        }
        results['$id/$segment'] = await load(
          activityId: id,
          segmentId: segment,
        );
      }
    }
    return results;
  }

  /// Records the first machine result, never replacing it with a later run.
  /// Repeating the exact original result is idempotent and preserves edits.
  Future<TranscriptDocument> saveOriginal(TranscriptDocument document) {
    if (document.corrections.isNotEmpty) {
      throw ArgumentError('Save original output before applying corrections');
    }
    final file = _file(document.activityId, document.segmentId);
    return _serialized(file, () async {
      final loaded = await load(
        activityId: document.activityId,
        segmentId: document.segmentId,
      );
      if (loaded.state == TranscriptLoadState.ready) {
        final existing = loaded.document!;
        if (_originalKey(existing) != _originalKey(document)) {
          throw StateError('Original machine transcript already exists');
        }
        return existing;
      }
      if (loaded.state != TranscriptLoadState.missing) {
        throw StateError('Existing transcript cannot be safely replaced');
      }
      await _write(file, document);
      return document;
    });
  }

  /// Replaces the correction map only; omitted keys revert to machine text.
  Future<TranscriptDocument> saveCorrections({
    required String activityId,
    required String segmentId,
    required Map<int, String> corrections,
  }) {
    final values = Map<int, String>.of(corrections);
    final file = _file(activityId, segmentId);
    return _serialized(file, () async {
      final loaded = await load(activityId: activityId, segmentId: segmentId);
      if (loaded.state != TranscriptLoadState.ready) {
        throw StateError('No readable original transcript to correct');
      }
      final updated = loaded.document!.withCorrections(values);
      await _write(file, updated);
      return updated;
    });
  }

  /// Moves saved transcripts to the recordings a permanent trim or a split
  /// made (FR-TRN-08, ADR-081) [P2-09b].
  ///
  /// [documents] are written whole, machine text and corrections. [retire]
  /// names the transcripts they replace. Nothing is deleted: a retired
  /// transcript is renamed beside itself (`<segment>.json.superseded-<ms>`),
  /// which listings ignore, and one whose key a new document reuses is
  /// first copied there when its text changes. A document may only reuse a
  /// key that holds no transcript or one named in [retire].
  ///
  /// Order keeps the old text readable on any failure: every key is checked
  /// first, then new keys are written, then reused keys are replaced
  /// (atomic, each after its copy), and retired transcripts are renamed
  /// last. A failure throws; transcripts not yet replaced or renamed stay
  /// where they were.
  Future<void> carry({
    required List<TranscriptDocument> documents,
    required List<(String, String)> retire,
  }) async {
    final retired = {for (final (a, s) in retire) _key(a, s)};
    final written = {
      for (final d in documents) _key(d.activityId, d.segmentId),
    };
    if (written.length != documents.length) {
      throw ArgumentError('Each carried transcript needs its own recording');
    }
    final fresh = <TranscriptDocument>[];
    final reused = <TranscriptDocument>[];
    for (final document in documents) {
      if (retired.contains(_key(document.activityId, document.segmentId))) {
        reused.add(document);
        continue;
      }
      final existing = await load(
        activityId: document.activityId,
        segmentId: document.segmentId,
      );
      if (existing.state != TranscriptLoadState.missing) {
        throw StateError('Another transcript already uses this recording');
      }
      fresh.add(document);
    }
    for (final document in fresh) {
      final file = _file(document.activityId, document.segmentId);
      await _serialized(file, () async {
        final existing = await load(
          activityId: document.activityId,
          segmentId: document.segmentId,
        );
        if (existing.state != TranscriptLoadState.missing) {
          throw StateError('Another transcript already uses this recording');
        }
        await _write(file, document);
      });
    }
    for (final document in reused) {
      final file = _file(document.activityId, document.segmentId);
      await _serialized(file, () async {
        final existing = await load(
          activityId: document.activityId,
          segmentId: document.segmentId,
        );
        if (existing.state == TranscriptLoadState.ready &&
            _contentKey(existing.document!) != _contentKey(document)) {
          await _checkPath(file);
          await file.copy(await _supersededPath(file));
        } else if (existing.state != TranscriptLoadState.ready &&
            existing.state != TranscriptLoadState.missing) {
          throw StateError('Existing transcript cannot be safely replaced');
        }
        await _write(file, document);
      });
    }
    for (final (activityId, segmentId) in retire) {
      if (written.contains(_key(activityId, segmentId))) continue;
      final file = _file(activityId, segmentId);
      await _serialized(file, () async {
        await _checkPath(file);
        if (!await file.exists()) return;
        await file.rename(await _supersededPath(file));
      });
    }
  }

  String _key(String activityId, String segmentId) =>
      '${validateTranscriptId(activityId)}/${validateTranscriptId(segmentId)}';

  String _contentKey(TranscriptDocument document) => jsonEncode({
    'spans': document.machineSpans.map((span) => span.toJson()).toList(),
    'corrections': {
      for (final e in document.corrections.entries) '${e.key}': e.value,
    },
    'model': document.modelId,
  });

  Future<String> _supersededPath(File file) async {
    final stamp = DateTime.now().toUtc().millisecondsSinceEpoch;
    var path = '${file.path}.superseded-$stamp';
    for (
      var n = 2;
      await FileSystemEntity.type(path, followLinks: false) !=
          FileSystemEntityType.notFound;
      n++
    ) {
      path = '${file.path}.superseded-$stamp-$n';
    }
    return path;
  }

  /// Removes every saved transcript of [activityId] (its originals,
  /// corrections and superseded copies) when the session itself is deleted
  /// [P1-61]. Waits for a write in progress for the session. A missing folder
  /// is not an error; a link or file in its place is refused, never
  /// followed. Any later write for the session (a transcription still
  /// running, for example) is refused until [allowSaves], so the text cannot
  /// come back.
  Future<void> deleteActivity(String activityId) async {
    validateTranscriptId(activityId);
    final folder = Directory.fromUri(_directory.uri.resolve('$activityId/'));
    // Every write to a session's files holds the same lock as this, so a
    // write in progress (or queued first) finishes before the delete, and
    // none runs during it.
    await _serialized(_file(activityId, 'scan'), () async {
      _deleted.add(_folderKey(_file(activityId, 'scan')));
      await _checkPath(_file(activityId, 'scan'));
      final type = await FileSystemEntity.type(folder.path, followLinks: false);
      if (type == FileSystemEntityType.notFound) return;
      if (type != FileSystemEntityType.directory) {
        throw const FileSystemException(
          'Transcript directories must not be links or files',
        );
      }
      await folder.delete(recursive: true);
    });
  }

  /// Moves every saved transcript of [activityId] into `<into>/<activityId>/`
  /// while its conference is being deleted (ADR-087) [P1-64]. Takes the same
  /// lock and checks as [deleteActivity]; later saves for the session are
  /// refused until [restoreActivity] or [allowSaves]. A missing folder is
  /// not an error; a link or file in its place is refused, never followed.
  Future<void> stageActivity(String activityId, Directory into) async {
    validateTranscriptId(activityId);
    final folder = _withoutTrailingSeparator(
      Directory.fromUri(_directory.uri.resolve('$activityId/')).path,
    );
    await _serialized(_file(activityId, 'scan'), () async {
      _deleted.add(_folderKey(_file(activityId, 'scan')));
      await _checkPath(_file(activityId, 'scan'));
      final type = await FileSystemEntity.type(folder, followLinks: false);
      if (type == FileSystemEntityType.notFound) return;
      if (type != FileSystemEntityType.directory) {
        throw const FileSystemException(
          'Transcript directories must not be links or files',
        );
      }
      await into.create(recursive: true);
      await Directory(folder).rename(p.join(into.path, activityId));
    });
  }

  /// Puts back what [stageActivity] moved into [from], merging with anything
  /// saved there meanwhile and never overwriting it, then allows saves again
  /// (ADR-087) [P1-64]. Returns the number of entries whose place was taken;
  /// they stay in [from].
  Future<int> restoreActivity(String activityId, Directory from) async {
    validateTranscriptId(activityId);
    final folder = _withoutTrailingSeparator(
      Directory.fromUri(_directory.uri.resolve('$activityId/')).path,
    );
    return _serialized(_file(activityId, 'scan'), () async {
      try {
        final staged = p.join(from.path, activityId);
        if (await FileSystemEntity.type(staged, followLinks: false) ==
            FileSystemEntityType.notFound) {
          return 0;
        }
        await _checkPath(_file(activityId, 'scan'));
        return await moveMerging(staged, folder);
      } finally {
        allowSaves(activityId);
      }
    });
  }

  /// Saves for this session are allowed again: its deletion did not go
  /// ahead [P1-61].
  void allowSaves(String activityId) =>
      _deleted.remove(_folderKey(_file(activityId, 'scan')));

  String _originalKey(TranscriptDocument document) => jsonEncode({
    'spans': document.machineSpans.map((span) => span.toJson()).toList(),
    'offset': document.segmentOffset.inMilliseconds,
    'model': document.modelId,
  });

  /// Runs [action] under a lock for the session folder holding [file]: all
  /// writes of one session, and deleting it, take turns [P1-61].
  Future<T> _serialized<T>(File file, Future<T> Function() action) async {
    final key = _folderKey(file);
    final previous = _writers[key] ?? Future<void>.value();
    final complete = Completer<void>();
    _writers[key] = complete.future;
    await previous;
    try {
      return await action();
    } finally {
      complete.complete();
      if (identical(_writers[key], complete.future)) {
        _writers.remove(key)?.ignore();
      }
    }
  }

  static String _folderKey(File file) => Platform.isWindows
      ? file.parent.absolute.path.toLowerCase()
      : file.parent.absolute.path;

  /// Always called under [_serialized], so it cannot pass this check while
  /// [deleteActivity] runs.
  Future<void> _write(File file, TranscriptDocument document) async {
    if (_deleted.contains(_folderKey(file))) {
      throw StateError('This session was deleted; its text is not saved');
    }
    final bytes = utf8.encode(jsonEncode(document.toJson()));
    if (bytes.length > maxDocumentBytes) {
      throw ArgumentError('Transcript exceeds the supported size');
    }
    await _checkPath(file, create: true);
    // Unique sibling prevents an interrupted/stale write from being read as final.
    final temp = File('${file.path}.tmp-$pid-${_temporaryId++}');
    RandomAccessFile? handle;
    var owned = false;
    try {
      if (await FileSystemEntity.type(temp.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw const FileSystemException(
          'Temporary transcript path already exists',
        );
      }
      await temp.create(exclusive: true);
      owned = true;
      handle = await temp.open(mode: FileMode.writeOnly);
      await handle.writeFrom(bytes);
      await handle.flush();
      await handle.close();
      handle = null;
      await _checkPath(file);
      await temp.rename(file.path);
    } finally {
      if (handle != null) await handle.close();
      if (owned && await temp.exists()) await temp.delete();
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
