import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/ai/writing_store.dart';
import '../../data/repositories/repository_providers.dart';
import '../../domain/ai/conference_writing.dart';
import '../../domain/ai/session_material.dart';
import '../../domain/ai/session_summary.dart';
import '../../domain/models/enums.dart';
import '../../domain/services/session_material_source.dart';
import '../capture/recording_providers.dart';
import '../summaries/summary_providers.dart';

final writingStoreProvider = Provider<Future<WritingStore> Function()>((ref) {
  final mediaRoot = ref.watch(mediaRootProvider);
  return () async => WritingStore(await mediaRoot());
});

/// What a conference offers for writing (P3-03).
class WritingMaterial {
  const WritingMaterial({
    required this.context,
    required this.sources,
    required this.withoutSummary,
    required this.privateLeftOut,
    this.unreadable = 0,
    this.listedPublicIds,
    this.privateSources = const [],
    this.privateWithoutSummary = 0,
    this.privateUnreadable = 0,
    this.listedOrder,
    this.privateNoteIds = const {},
    this.unreadableIds = const {},
    this.outOfDateIds = const {},
    this.currentFingerprints,
    this.notesPrivateNowIds = const {},
  });

  final WritingContext context;

  /// Non-private sessions with a saved summary, in conference order.
  final List<WritingSource> sources;

  /// Non-private sessions with no summary yet.
  final int withoutSummary;

  /// Private sessions. Only the briefing uses them ([WritingKind.allowsPrivate]).
  final int privateLeftOut;

  /// Summaries of non-private sessions that could not be read.
  final int unreadable;

  /// The public sessions as listed by the loader; null uses the sources.
  final Set<String>? listedPublicIds;

  /// Private sessions with a saved summary, in conference order.
  final List<WritingSource> privateSources;

  /// Private sessions with no summary yet.
  final int privateWithoutSummary;

  /// Summaries of private sessions that could not be read.
  final int privateUnreadable;

  /// Every session as listed by the loader, in conference order; null
  /// puts public sources before private ones.
  final List<String>? listedOrder;

  /// Sessions not marked private whose summary holds, or may hold, private
  /// thoughts or reflections (FR-EXP-10). Their summaries are in
  /// [privateSources]: only the briefing uses them.
  final Set<String> privateNoteIds;

  /// Sessions not marked private whose summary could not be read, so its
  /// privacy cannot be checked: drafts using them are treated as private,
  /// as in exports (Codex review round 32).
  final Set<String> unreadableIds;

  /// Sessions whose saved summary no longer matches the session (speech
  /// cut, notes, bookmarks or the transcript changed since), or could not
  /// be checked. No kind uses them: an old summary could repeat speech the
  /// user has since cut (Codex review round 33).
  final Set<String> outOfDateIds;

  /// Each session's material fingerprint now, where it could be read; null
  /// when not checked. A saved draft whose recorded fingerprints differ was
  /// written from material that has changed since (Codex review round 35).
  final Map<String, String>? currentFingerprints;

  /// Sessions not marked private whose notes or bookmarks hold private
  /// thoughts now, whatever their saved summary says. Drafts using them
  /// count as private (Codex review round 37).
  final Set<String> notesPrivateNowIds;

  /// True when [draft] may hold material its sessions no longer have, for
  /// example speech cut since: a session it used has changed, or the draft
  /// did not record what it was written from. Exports leave it out.
  ///
  /// Decided as exports decide it: from the draft's recorded fingerprints
  /// against each session now. Whether the saved summary is up to date
  /// only counts when the sessions were not checked (Codex review round
  /// 39).
  bool draftMayBeOutdated(WritingDraft draft) {
    final now = currentFingerprints;
    if (now == null) return draft.sessionIds.any(outOfDateIds.contains);
    final recorded = draft.materialFingerprints;
    if (recorded == null) return true;
    return draft.sessionIds.any(
      (id) => now[id] == null || now[id] != recorded[id],
    );
  }

  /// Sessions that exist now and are not private, with or without a summary
  /// (defaults to the sources). A draft is shown only when every session it
  /// used is in here: one marked private since, or deleted after being
  /// marked private, keeps it hidden (P3-03).
  Set<String> get publicIds =>
      listedPublicIds ?? {for (final s in sources) s.activityId};

  /// Sessions that exist now and are private, or whose summary may hold
  /// private notes.
  Set<String> get privateIds {
    final listed = listedOrder;
    if (listed == null) return {for (final s in privateSources) s.activityId};
    final public = publicIds;
    return {
      for (final id in listed)
        if (!public.contains(id) ||
            privateNoteIds.contains(id) ||
            notesPrivateNowIds.contains(id) ||
            unreadableIds.contains(id))
          id,
    };
  }

  /// The sessions [kind] may use: public ones without private notes, and
  /// every session for the briefing. A draft of [kind] is shown only when
  /// every session it used is still in here.
  Set<String> allowedIdsFor(WritingKind kind) => kind.allowsPrivate
      ? {...publicIds, ...privateIds}
      : publicIds
            .difference(privateNoteIds)
            .difference(notesPrivateNowIds)
            .difference(unreadableIds);

  /// The summaries [kind] is written from, in conference order.
  List<WritingSource> sourcesFor(WritingKind kind) {
    if (!kind.allowsPrivate || privateSources.isEmpty) return sources;
    final all = [...sources, ...privateSources];
    final order = listedOrder;
    if (order == null) return all;
    final place = {for (final (i, id) in order.indexed) id: i};
    return all..sort(
      (a, b) => (place[a.activityId] ?? order.length).compareTo(
        place[b.activityId] ?? order.length,
      ),
    );
  }

  /// Sessions [kind] could use that have no summary yet.
  int withoutSummaryFor(WritingKind kind) =>
      withoutSummary + (kind.allowsPrivate ? privateWithoutSummary : 0);

  /// Summaries [kind] could use that could not be read.
  int unreadableFor(WritingKind kind) =>
      unreadable + (kind.allowsPrivate ? privateUnreadable : 0);
}

/// Loads a conference's goals, role and session summaries. Private sessions
/// are kept apart: only the internal briefing uses them (owner decision);
/// the public kinds never do (BUILD_GUIDE 15.1: private conversations are
/// never suggested for public use).
final writingMaterialProvider =
    Provider<Future<WritingMaterial?> Function(String conferenceId)>(
      (ref) => (conferenceId) async {
        final conference = await ref
            .read(conferenceRepositoryProvider)
            .get(conferenceId);
        if (conference == null) return null;
        final goals = await ref
            .read(conferenceRepositoryProvider)
            .goalsFor(conferenceId);
        final ordered = [...goals]
          ..sort((a, b) {
            final pa = a.priority ?? 99;
            final pb = b.priority ?? 99;
            return pa != pb ? pa - pb : a.sortOrder - b.sortOrder;
          });
        final role = conference.roleType == null
            ? null
            : conference.roleType == RoleType.custom
            ? conference.roleText
            : conference.roleType!.label;
        final activities = await ref
            .read(activityRepositoryProvider)
            .listForConference(conferenceId);
        final store = await ref.read(summaryStoreProvider)();
        final sources = <WritingSource>[];
        final privateSources = <WritingSource>[];
        final privateNoteIds = <String>{};
        final unreadableIds = <String>{};
        final outOfDateIds = <String>{};
        final currentFingerprints = <String, String>{};
        final notesPrivateNowIds = <String>{};
        final media = ref.read(mediaAssetRepositoryProvider);
        final cuts = ref.read(cutRangeRepositoryProvider);
        var without = 0;
        var privateWithout = 0;
        var private = 0;
        final publicIds = <String>{};
        var unreadable = 0;
        var privateUnreadable = 0;
        // Sessions a saved draft used: their material is checked even
        // without a summary, so an old draft can be judged (round 37).
        final referenced = <String>{};
        // A draft that could not be read now may read later, so its
        // sessions are unknown: check every session then (Codex review
        // round 48).
        var checkAll = false;
        try {
          final drafts = await ref.read(writingStoreProvider)();
          for (final kind in WritingKind.values) {
            try {
              final draft = await drafts.load(conferenceId, kind);
              if (draft != null) referenced.addAll(draft.sessionIds);
            } on Object {
              // An unreadable draft is reported by the screen.
              checkAll = true;
            }
          }
        } on Object {
          checkAll = true;
        }
        if (checkAll) referenced.addAll([for (final a in activities) a.id]);
        // Summaries first, so transcripts are read only for sessions with
        // a summary or used by a draft (Codex review round 55).
        final summaries = <String, SessionSummary?>{};
        final summaryFailed = <String>{};
        for (final a in activities) {
          try {
            summaries[a.id] = await store.load(a.id);
          } on Object {
            summaryFailed.add(a.id);
          }
        }
        // One scan of the transcript folders, for those sessions only.
        final transcripts = ref.read(summaryTranscriptIndexProvider)({
          for (final a in activities)
            if (summaries[a.id] != null || referenced.contains(a.id)) a.id,
        });
        for (final a in activities) {
          if (a.isPrivate) {
            private++;
          } else {
            publicIds.add(a.id);
          }
          final summary = summaries[a.id];
          final failed = summaryFailed.contains(a.id);
          // The session's material now, read only for sessions with a
          // summary or used by a saved draft, so a large conference with
          // none opens quickly (Codex review round 37).
          SessionMaterial? material;
          if (summary != null || referenced.contains(a.id)) {
            material = await _material(
              () => currentSessionMaterial(
                a,
                media: media,
                cuts: cuts,
                transcripts: transcripts,
              ),
            );
          }
          if (material == null) {
            // Read but failed: its privacy now is unknown, so drafts using
            // it count as private until it can be read (Codex review round
            // 38, as in exports).
            if (!a.isPrivate &&
                (summary != null || referenced.contains(a.id))) {
              notesPrivateNowIds.add(a.id);
            }
          } else {
            currentFingerprints[a.id] = material.fingerprint;
            // Notes made private since a draft was written keep that draft
            // hidden from the public kinds (Codex review round 37).
            if (!a.isPrivate && material.hasPrivateNotes) {
              notesPrivateNowIds.add(a.id);
            }
          }
          if (failed) {
            if (a.isPrivate) {
              privateUnreadable++;
            } else {
              unreadable++;
              unreadableIds.add(a.id);
            }
          } else if (summary == null) {
            if (a.isPrivate) {
              privateWithout++;
            } else {
              without++;
            }
          } else {
            // A summary of a public session may still repeat its private
            // thoughts or reflections; one saved before that was recorded
            // may too (Codex review round 29). This holds even when it is
            // out of date, so older drafts stay hidden (round 34).
            // One saved before that was recorded is cleared when its
            // material is unchanged and holds none now (round 60).
            final notes = summary.mayHavePrivateNotesNow(material);
            final private = a.isPrivate || notes;
            if (!a.isPrivate && private) privateNoteIds.add(a.id);
            if (material?.fingerprint != summary.materialFingerprint) {
              outOfDateIds.add(a.id);
              continue;
            }
            (private ? privateSources : sources).add(
              WritingSource(
                activityId: a.id,
                title: a.title,
                summary: summary.hasPrivateNotes == null
                    ? summary.withPrivateNotes(notes)
                    : summary,
                isPrivate: private,
              ),
            );
          }
        }
        return WritingMaterial(
          context: WritingContext(
            conferenceName: conference.name,
            role: (role?.trim().isEmpty ?? true) ? null : role!.trim(),
            goals: [
              for (final g in ordered)
                if (g.goalText.trim().isNotEmpty) g.goalText.trim(),
            ],
          ),
          sources: sources,
          withoutSummary: without,
          privateLeftOut: private,
          listedPublicIds: publicIds,
          unreadable: unreadable,
          privateSources: privateSources,
          privateWithoutSummary: privateWithout,
          privateUnreadable: privateUnreadable,
          listedOrder: [for (final a in activities) a.id],
          privateNoteIds: privateNoteIds,
          unreadableIds: unreadableIds,
          outOfDateIds: outOfDateIds,
          currentFingerprints: currentFingerprints,
          notesPrivateNowIds: notesPrivateNowIds,
        );
      },
    );

/// The session's material now, or null when it cannot be read (then no
/// summary counts as current).
Future<SessionMaterial?> _material(
  Future<SessionMaterial> Function() material,
) async {
  try {
    return await material();
  } on Object {
    return null;
  }
}
