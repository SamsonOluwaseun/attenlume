import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../../data/ai/summary_store.dart';
import '../../data/filesystem/app_data_directory.dart';
import '../../data/repositories/repository_providers.dart';
import '../../data/transcription/transcript_store.dart';
import '../../domain/models/storage_breakdown.dart';
import '../../domain/services/storage_manager_service.dart';
import '../capture/recording_providers.dart';
import '../export/export_providers.dart';
import '../playback_review/review_screen.dart'
    show permanentTrimServiceProvider;

/// The app cache folder, where exports stage (ADR-040). Tests override it.
final storageTempRootProvider = Provider<Future<Directory> Function()>(
  (ref) => getTemporaryDirectory,
);

/// Removes the transcripts and summaries of sessions whose conference is
/// being deleted [P1-61]. The conference delete runs this first and deletes
/// the database records only when it fully succeeds, so text is never left
/// on the device with nothing pointing to it.
class ActivityTextCleanup {
  ActivityTextCleanup(this._root);

  final Future<Directory> Function() _root;

  /// Returns the sessions whose text could not all be removed. Later saves
  /// for every listed session are refused until [allowSaves].
  Future<Set<String>> remove(List<String> activityIds) async {
    final root = await _root();
    final failed = <String>{};
    final transcripts = TranscriptStore(root);
    for (final id in activityIds) {
      try {
        await transcripts.deleteActivity(id);
      } on Object {
        failed.add(id);
      }
    }
    failed.addAll((await SummaryStore(root).deleteAll(activityIds)).keys);
    return failed;
  }

  /// The deletion did not go ahead: these sessions may save text again.
  Future<void> allowSaves(List<String> activityIds) async {
    final root = await _root();
    for (final id in activityIds) {
      TranscriptStore(root).allowSaves(id);
    }
    SummaryStore(root).allowSaves(activityIds);
  }
}

/// [ActivityTextCleanup] on the app data folder. Not used by Delete local
/// copies: summaries and later corrections are not in the verified export it
/// relies on, so that text is kept. Tests override it.
final activityTextCleanupProvider = Provider<ActivityTextCleanup>(
  (ref) => ActivityTextCleanup(appDataDirectory),
);

/// [StorageManagerService] (FR-STO-05, FR-STO-06) [P1-20].
final storageManagerServiceProvider = Provider<StorageManagerService>((ref) {
  return StorageManagerService(
    conferences: ref.watch(conferenceRepositoryProvider),
    activities: ref.watch(activityRepositoryProvider),
    media: ref.watch(mediaAssetRepositoryProvider),
    exports: ref.watch(exportJobRepositoryProvider),
    cuts: ref.watch(cutRangeRepositoryProvider),
    mediaRoot: ref.watch(mediaRootProvider),
    tempRoot: ref.watch(storageTempRootProvider),
    freeSpaceProbe: ref.watch(freeSpaceProbeProvider),
    removeOriginals: ref.watch(permanentTrimServiceProvider).removeOriginals,
    exportRunning: () => ref.read(exportServiceProvider).isRunning,
    heldActivityId: () {
      final status = ref.read(recordingServiceProvider).status;
      return status.state.holdsActivity ? status.activityId : null;
    },
  );
});

/// Current storage breakdown (FR-STO-05) [P1-20]. Invalidate to refresh.
final storageBreakdownProvider =
    FutureProvider.autoDispose<AppStorageBreakdown>(
      (ref) => ref.watch(storageManagerServiceProvider).analyse(),
    );
