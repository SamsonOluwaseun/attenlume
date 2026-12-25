// File-system checks here guard paths before reads and writes, as in
// SummaryStore.
// ignore_for_file: avoid_slow_async_io
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../../domain/ai/conference_writing.dart';
import '../../domain/transcription/transcript.dart' show validateTranscriptId;
import '../filesystem/media_paths.dart';

/// Saved writing drafts (P3-03): `conferences/<conferenceId>/writing/<kind>.json`
/// under the media root, inside the conference's own folder.
/// Archiving keeps them; a staged conference delete (ADR-087) moves, puts
/// back or removes them with the rest of the folder. One draft per kind; a
/// new one replaces the old. Writes go to a sibling temporary file first,
/// so a failed write keeps the previous draft.
class WritingStore {
  WritingStore(Directory mediaRoot) : _mediaRoot = mediaRoot.absolute;

  final Directory _mediaRoot;
  static int _temporaryId = 0;
  static const maxBytes = 1024 * 1024;

  /// One lock per draft file, shared by every store instance.
  static final Map<String, Future<void>> _locks = {};

  Directory _directory(String conferenceId) => Directory(
    p.join(
      _mediaRoot.path,
      p.joinAll(
        p.posix.split(
          MediaPaths.conferenceFolder(validateTranscriptId(conferenceId)),
        ),
      ),
      'writing',
    ),
  );

  File _file(String conferenceId, WritingKind kind) =>
      File(p.join(_directory(conferenceId).path, '${kind.key}.json'));

  /// Null when there is none. Throws [FormatException] when the file cannot
  /// be read as a draft; saving a new one replaces it.
  Future<WritingDraft?> load(String conferenceId, WritingKind kind) async {
    final file = _file(conferenceId, kind);
    // Folders on the way are checked as when saving: a link or file in a
    // folder's place is refused, never followed out of the conference.
    final writing = _directory(conferenceId);
    for (final directory in [
      _mediaRoot,
      writing.parent.parent,
      writing.parent,
      writing,
    ]) {
      final type = await FileSystemEntity.type(
        directory.path,
        followLinks: false,
      );
      if (type == FileSystemEntityType.notFound) return null;
      if (type != FileSystemEntityType.directory) {
        throw const FileSystemException(
          'Writing folders must not be links or files',
        );
      }
    }
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
        FileSystemEntityType.file) {
      return null;
    }
    if (await file.length() > maxBytes) {
      throw const FormatException('Saved draft is too large');
    }
    final draft = WritingDraft.fromJson(jsonDecode(await file.readAsString()));
    if (draft.conferenceId != conferenceId || draft.kind != kind) {
      throw const FormatException('Saved draft belongs elsewhere');
    }
    return draft;
  }

  Future<void> save(WritingDraft draft) async {
    final bytes = utf8.encode(jsonEncode(draft.toJson()));
    if (bytes.length > maxBytes) throw ArgumentError('Draft is too large');
    final file = _file(draft.conferenceId, draft.kind);
    await _locked(file, () async {
      await _checkDirectories(draft.conferenceId);
      // The temporary file is created exclusively, so a link or file already
      // at that name is never followed or truncated; a collision moves on to
      // the next name, and only a file this save created is cleaned up.
      File? temp;
      for (var attempt = 0; temp == null; attempt++) {
        final candidate = File('${file.path}.tmp-$pid-${_temporaryId++}');
        try {
          await candidate.create(exclusive: true);
          temp = candidate;
        } on FileSystemException {
          if (attempt >= 9) rethrow;
        }
      }
      try {
        await temp.writeAsBytes(bytes, flush: true);
        await temp.rename(file.path);
      } finally {
        if (await FileSystemEntity.type(temp.path, followLinks: false) ==
            FileSystemEntityType.file) {
          await temp.delete();
        }
      }
    });
  }

  /// Folders on the way that are links or files are refused, never
  /// followed; missing ones are created.
  Future<void> _checkDirectories(String conferenceId) async {
    final writing = _directory(conferenceId);
    for (final directory in [
      _mediaRoot,
      writing.parent.parent,
      writing.parent,
      writing,
    ]) {
      final type = await FileSystemEntity.type(
        directory.path,
        followLinks: false,
      );
      if (type != FileSystemEntityType.notFound &&
          type != FileSystemEntityType.directory) {
        throw const FileSystemException(
          'Writing folders must not be links or files',
        );
      }
      if (type == FileSystemEntityType.notFound) await directory.create();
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
}
