// Moves run while the user waits on a dialog; keep them asynchronous.
// ignore_for_file: avoid_slow_async_io
import 'dart:io';

import 'package:path/path.dart' as p;

import '../../domain/transcription/transcript.dart' show validateTranscriptId;
import '../ai/summary_store.dart';
import '../transcription/transcript_store.dart';
import 'media_paths.dart';
import 'move_merging.dart';

/// What [DeletingArea.settle] did at start-up [P1-64].
class SettledDeletes {
  const SettledDeletes({
    this.restored = 0,
    this.removed = 0,
    this.leftBehind = 0,
  });

  /// Conferences that still exist, whose staged files were put back.
  final int restored;

  /// Conferences that are gone, whose staged files were removed.
  final int removed;

  /// Staged entries kept because their place was taken or they could not
  /// be moved or removed; the next start tries again.
  final int leftBehind;
}

/// A conference delete in stages (ADR-087) [P1-64].
///
/// Everything lives under the app data folder [root]: `media/`,
/// `transcripts-v1/` and `summaries-v1/`. [stage] moves a conference's
/// files into `deleting-v1/<conferenceId>/` (a rename on the same volume),
/// the caller deletes the database records, then [remove] deletes the
/// staged folder, or [restore] puts it all back when the records were not
/// deleted. The database is the commit point: at start-up [settle] puts
/// back the staged files of a conference that still exists and removes
/// those of one that is gone.
class DeletingArea {
  DeletingArea(this._root);

  final Future<Directory> Function() _root;

  static const folderName = 'deleting-v1';

  /// Conferences this area is deleting now; [settle] leaves them alone.
  /// The app uses one area (`deletingAreaProvider`).
  final Set<String> _busy = {};

  Future<Directory> _staging(String conferenceId) async => Directory(
    p.join(
      (await _root()).path,
      folderName,
      validateTranscriptId(conferenceId),
    ),
  );

  /// Moves the media folder of [conferenceId] and the transcripts and
  /// summaries of [activityIds] aside. Later text saves for these sessions
  /// are refused. If anything fails, whatever moved is put back (saves are
  /// allowed again) and the error is rethrown: nothing is lost and the
  /// conference is unchanged. Call [restore] or [remove] when done.
  ///
  /// Files an earlier attempt could not put back stay in the staging folder
  /// as their own set (`media-1`, `transcripts-1`, ...), so they never block
  /// this one, and go with it when the records are deleted. Throws
  /// [StateError] while start-up is settling this conference.
  Future<void> stage(String conferenceId, List<String> activityIds) async {
    final root = await _root();
    final staging = await _staging(conferenceId);
    if (!_busy.add(conferenceId)) {
      throw StateError('This conference is already being settled or deleted');
    }
    try {
      final set = await _nextSet(staging);
      // The media folder first: a file in use (being played, say) is the
      // likeliest failure, and nothing else has moved yet.
      final media = _mediaFolder(root, conferenceId);
      final type = await FileSystemEntity.type(media, followLinks: false);
      if (type == FileSystemEntityType.link ||
          type == FileSystemEntityType.file) {
        throw const FileSystemException(
          'The conference media folder must not be a link or file',
        );
      }
      if (type == FileSystemEntityType.directory) {
        await staging.create(recursive: true);
        await Directory(media).rename(p.join(staging.path, 'media$set'));
      }
      final transcripts = TranscriptStore(root);
      for (final id in activityIds) {
        await transcripts.stageActivity(
          id,
          Directory(p.join(staging.path, 'transcripts$set')),
        );
      }
      final failed = await SummaryStore(
        root,
      ).stageAll(activityIds, Directory(p.join(staging.path, 'summaries$set')));
      if (failed.isNotEmpty) throw failed.values.first;
    } on Object {
      try {
        await restore(conferenceId, activityIds);
      } on Object {
        // Left staged: the conference still exists, so the next start puts
        // it back.
      }
      rethrow;
    }
    // On success the caller's restore() or remove() frees the conference.
  }

  /// Puts back what [stage] moved for [conferenceId], merging and never
  /// overwriting, and allows saves for [activityIds] and every staged
  /// session again, even when a step fails. Returns the entries left staged
  /// because their place was taken; rethrows the first failure after every
  /// step has been tried.
  Future<int> restore(
    String conferenceId, [
    Iterable<String> activityIds = const [],
  ]) async {
    try {
      return await _restore(await _root(), await _staging(conferenceId), {
        ...activityIds,
      });
    } finally {
      _busy.remove(conferenceId);
    }
  }

  Future<int> _restore(
    Directory root,
    Directory staging,
    Set<String> activityIds,
  ) async {
    final conferenceId = p.basename(staging.path);
    final transcriptStore = TranscriptStore(root);
    final summaryStore = SummaryStore(root);
    final staged = {...activityIds};
    Object? error;
    StackTrace? trace;
    Future<int> attempt(Future<int> Function() step) async {
      try {
        return await step();
      } on Object catch (e, s) {
        error ??= e;
        trace ??= s;
        return 0;
      }
    }

    var left = 0;
    try {
      // Newest set first: it holds the files this conference had last.
      final sets = (await _sets(staging)).toList()
        ..sort((a, b) => b.compareTo(a));
      for (final n in sets) {
        final set = n == 0 ? '' : '-$n';
        left += await attempt(
          () => moveMerging(
            p.join(staging.path, 'media$set'),
            _mediaFolder(root, conferenceId),
          ),
        );
        final transcripts = Directory(p.join(staging.path, 'transcripts$set'));
        final summaries = Directory(p.join(staging.path, 'summaries$set'));
        final ids = {
          ...activityIds,
          ...await _names(transcripts, (name) => name),
          ...await _names(
            summaries,
            (name) => name.endsWith('.json')
                ? name.substring(0, name.length - 5)
                : null,
          ),
        };
        staged.addAll(ids);
        for (final id in ids) {
          left += await attempt(
            () => transcriptStore.restoreActivity(id, transcripts),
          );
        }
        left += await attempt(() => summaryStore.restoreAll(ids, summaries));
      }
    } on Object catch (e, s) {
      error ??= e;
      trace ??= s;
    } finally {
      // Whatever failed, the conference still exists: its sessions take
      // saves again.
      for (final id in staged) {
        transcriptStore.allowSaves(id);
      }
      summaryStore.allowSaves(staged);
    }
    if (error != null) Error.throwWithStackTrace(error!, trace!);
    if (left == 0) await _deleteIfPresent(staging);
    return left;
  }

  /// Deletes the staged files of [conferenceId] once its records are gone,
  /// and any media folder recreated meanwhile (an import or photo that
  /// finished while the files were aside), which nothing points to now.
  /// Returns false if some remain; the next start removes them.
  Future<bool> remove(String conferenceId) async {
    try {
      final root = await _root();
      await _deleteIfPresent(await _staging(conferenceId));
      await _deleteIfPresent(Directory(_mediaFolder(root, conferenceId)));
      return true;
    } on Object {
      return false;
    } finally {
      _busy.remove(conferenceId);
    }
  }

  /// At start-up, finishes or undoes deletes cut short: the staged files of
  /// a conference [exists] still reports are put back; those of a deleted
  /// conference are removed, with any media folder left for it. A
  /// conference whose check fails is left for the next start. A conference
  /// being deleted now is skipped, and none can start while it is settled.
  Future<SettledDeletes> settle(
    Future<bool> Function(String conferenceId) exists,
  ) async {
    final root = await _root();
    final area = Directory(p.join(root.path, folderName));
    if (await FileSystemEntity.type(area.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      return const SettledDeletes();
    }
    var restored = 0, removed = 0, left = 0;
    for (final entry in await area.list(followLinks: false).toList()) {
      final id = p.basename(entry.path);
      if (!_busy.add(id)) continue;
      try {
        validateTranscriptId(id);
        if (entry is! Directory) throw const FormatException('Not a folder');
        if (await exists(id)) {
          final kept = await _restore(root, entry, const {});
          left += kept;
          if (kept == 0) restored++;
        } else {
          await entry.delete(recursive: true);
          await _deleteIfPresent(Directory(_mediaFolder(root, id)));
          removed++;
        }
      } on Object {
        left++;
      } finally {
        _busy.remove(id);
      }
    }
    return SettledDeletes(
      restored: restored,
      removed: removed,
      leftBehind: left,
    );
  }

  static String _mediaFolder(Directory root, String conferenceId) => p.join(
    root.path,
    MediaPaths.rootFolderName,
    p.joinAll(p.posix.split(MediaPaths.conferenceFolder(conferenceId))),
  );

  static final _setName = RegExp(
    r'^(?:media|transcripts|summaries)(?:-(\d+))?$',
  );

  /// The staged sets in [staging]: 0 for `media`, `transcripts` and
  /// `summaries`, n for `media-n` and the rest.
  static Future<Set<int>> _sets(Directory staging) async {
    if (await FileSystemEntity.type(staging.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      return const {};
    }
    final sets = <int>{};
    for (final entry in await staging.list(followLinks: false).toList()) {
      final match = _setName.firstMatch(p.basename(entry.path));
      if (match == null) continue;
      sets.add(int.parse(match.group(1) ?? '0'));
    }
    return sets;
  }

  /// The suffix for a new set: '' when the staging folder holds none,
  /// otherwise one past the highest.
  static Future<String> _nextSet(Directory staging) async {
    final sets = await _sets(staging);
    if (sets.isEmpty) return '';
    return '-${sets.reduce((a, b) => a > b ? a : b) + 1}';
  }

  static Future<Set<String>> _names(
    Directory folder,
    String? Function(String name) id,
  ) async {
    if (await FileSystemEntity.type(folder.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      return const {};
    }
    final ids = <String>{};
    for (final entry in await folder.list(followLinks: false).toList()) {
      final name = id(p.basename(entry.path));
      if (name == null) continue;
      try {
        ids.add(validateTranscriptId(name));
      } on ArgumentError {
        continue;
      }
    }
    return ids;
  }

  static Future<void> _deleteIfPresent(Directory folder) async {
    if (await FileSystemEntity.type(folder.path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      await folder.delete(recursive: true);
    }
  }
}
