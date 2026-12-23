import '../../data/repositories/cut_range_repository.dart';
import '../../data/repositories/media_asset_repository.dart';
import '../ai/session_material.dart';
import '../models/activity.dart';
import '../models/media.dart';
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
  List<CutRange> alsoRemoved = const [],
  Set<String> wholeSpansOnly = const {},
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
    segments: {
      for (final s in timeline.segments)
        s.segment.id: (startMs: s.startMs, durationMs: s.durationMs),
    },
    transcripts: await transcripts(id),
    bookmarks: [
      for (final b in bookmarks)
        if (offsets[b.id] case final offset?)
          (offsetMs: offset, label: b.label, note: b.note),
    ],
    notesMd: activity.notesMd,
    // Audio an export leaves out besides the cuts, so speech it drops
    // makes the material differ (Codex review round 53).
    cuts: [...await cuts.activeFor(id), ...alsoRemoved],
    wholeSpansOnly: wholeSpansOnly,
  );
}

/// A lookup by activity over [listAll], which is called at most once, so
/// many sessions' transcripts come from one scan (Codex review rounds 42
/// and 44). If that scan fails, each session is read on its own with
/// [listOne], so one unreadable session fails only itself (Codex review
/// round 56).
Future<List<TranscriptDocument>> Function(String activityId) transcriptIndex(
  Future<List<TranscriptDocument>> Function() listAll, {
  Future<List<TranscriptDocument>> Function(String activityId)? listOne,
}) {
  Future<Map<String, List<TranscriptDocument>>?>? byActivity;
  return (activityId) async {
    final index = await (byActivity ??= () async {
      final List<TranscriptDocument> all;
      try {
        all = await listAll();
      } on Object {
        if (listOne == null) rethrow;
        return null;
      }
      final grouped = <String, List<TranscriptDocument>>{};
      for (final document in all) {
        (grouped[document.activityId] ??= []).add(document);
      }
      return grouped;
    }());
    if (index == null) return listOne!(activityId);
    return index[activityId] ?? const [];
  };
}
