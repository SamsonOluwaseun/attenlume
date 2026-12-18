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

/// Removes a deleted session's transcripts and summary when its conference
/// is deleted [P1-61]. Both are tried; the first failure is rethrown after.
/// Not used by Delete local copies: summaries and later corrections are not
/// in the verified export it relies on, so that text is kept. Tests
/// override it.
final activityTextCleanupProvider =
    Provider<Future<void> Function(String activityId)>(
      (ref) => (activityId) async {
        final root = await appDataDirectory();
        Object? failure;
        StackTrace? trace;
        for (final remove in [
          () => TranscriptStore(root).deleteActivity(activityId),
          () => SummaryStore(root).delete(activityId),
        ]) {
          try {
            await remove();
          } on Object catch (error, stack) {
            failure ??= error;
            trace ??= stack;
          }
        }
        if (failure != null) Error.throwWithStackTrace(failure, trace!);
      },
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
