import '../../data/repositories/cut_range_repository.dart';
import '../../data/repositories/media_asset_repository.dart';
import '../ai/session_material.dart';
import '../models/activity.dart';
import '../transcription/transcript.dart';
import 'review_timeline.dart';

/// A session's summary material as it is now, built exactly as the review
/// screen's Summary tab builds it: the saved transcripts, the bookmarks
/// placed on the review timeline, the notes and the active cuts (P3-02).
/// Writing and exports compare a saved summary's
/// [SessionSummary.materialFingerprint] with this, so a summary made before
/// speech was cut, or before notes or a transcript changed, is known to be
/// out of date (Codex review round 33).
Future<SessionMaterial> currentSessionMaterial(
  Activity activity, {
  required MediaAssetRepository media,
  required CutRangeRepository cuts,
  required Future<List<TranscriptDocument>> Function(String activityId)
  transcripts,
}) async {
  final id = activity.id;
  final bookmarks = await media.bookmarksFor(id);
  final timeline = ReviewTimeline.build(
    segments: await media.segmentsFor(id),
    interruptions: await media.interruptionsFor(id),
    photos: await media.photosFor(id),
    bookmarks: bookmarks,
  );
  final offsets = {
    for (final m in timeline.markers)
      if (m.kind == TimelineMarkerKind.bookmark) m.id: m.offsetMs,
  };
  return SessionMaterial.build(
    title: activity.title,
    transcripts: await transcripts(id),
    bookmarks: [
      for (final b in bookmarks)
        if (offsets[b.id] case final offset?)
          (offsetMs: offset, label: b.label, note: b.note),
    ],
    notesMd: activity.notesMd,
    cuts: await cuts.activeFor(id),
  );
}
