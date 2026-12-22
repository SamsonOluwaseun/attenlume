import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/ai/writing_store.dart';
import '../../data/repositories/repository_providers.dart';
import '../../domain/ai/conference_writing.dart';
import '../../domain/models/enums.dart';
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
  });

  final WritingContext context;

  /// Non-private sessions with a saved summary, in conference order.
  final List<WritingSource> sources;

  /// Non-private sessions with no summary yet.
  final int withoutSummary;

  /// Private sessions, never given to the model for writing.
  final int privateLeftOut;

  /// Summaries that could not be read.
  final int unreadable;

  /// The public sessions as listed by the loader; null uses the sources.
  final Set<String>? listedPublicIds;

  /// Sessions that exist now and are not private, with or without a summary
  /// (defaults to the sources). A draft is shown only when every session it
  /// used is in here: one marked private since, or deleted after being
  /// marked private, keeps it hidden (P3-03).
  Set<String> get publicIds =>
      listedPublicIds ?? {for (final s in sources) s.activityId};
}

/// Loads a conference's goals, role and session summaries. Private sessions
/// are left out of every kind (FR-ACT, BUILD_GUIDE 15.1: private
/// conversations are never suggested for public use).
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
        var without = 0;
        var private = 0;
        final publicIds = <String>{};
        var unreadable = 0;
        for (final a in activities) {
          if (a.isPrivate) {
            private++;
            continue;
          }
          publicIds.add(a.id);
          try {
            final summary = await store.load(a.id);
            if (summary == null) {
              without++;
            } else {
              sources.add(
                WritingSource(
                  activityId: a.id,
                  title: a.title,
                  summary: summary,
                ),
              );
            }
          } on Object {
            unreadable++;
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
        );
      },
    );
