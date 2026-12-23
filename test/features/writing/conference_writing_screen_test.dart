import 'dart:async';
import 'dart:io';

import 'package:attenlume/app/theme/app_theme.dart';
import 'package:attenlume/data/ai/summary_store.dart';
import 'package:attenlume/data/ai/writing_store.dart';
import 'package:attenlume/data/local_database/app_database.dart';
import 'package:attenlume/data/repositories/activity_repository.dart';
import 'package:attenlume/data/repositories/conference_repository.dart';
import 'package:attenlume/data/repositories/cut_range_repository.dart';
import 'package:attenlume/data/repositories/media_asset_repository.dart';
import 'package:attenlume/data/repositories/repository_providers.dart';
import 'package:attenlume/domain/ai/conference_writing.dart';
import 'package:attenlume/domain/ai/session_summary.dart';
import 'package:attenlume/domain/ai/text_generation_engine.dart';
import 'package:attenlume/domain/models/activity.dart';
import 'package:attenlume/domain/models/enums.dart';
import 'package:attenlume/domain/services/private_notes.dart';
import 'package:attenlume/domain/services/session_material_source.dart';
import 'package:attenlume/features/summaries/summary_providers.dart';
import 'package:attenlume/features/writing/conference_writing_screen.dart';
import 'package:attenlume/features/writing/writing_providers.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../domain/ai/conference_writing_test.dart' show source, summaryOf;
import '../../fixtures/fake_text_generation_engine.dart';

class _Model implements SummaryModelAccess {
  _Model(this.engine, {this.checkFails = false});

  final FakeTextGenerationEngine? engine;
  final bool checkFails;

  /// When true, [open] throws as it is called rather than failing later.
  bool openThrows = false;

  /// How many times the model was opened, and a gate [open] waits for.
  int opens = 0;
  Completer<void>? openGate;

  @override
  Future<String?> unavailableReason() async {
    if (checkFails) throw const FileSystemException('Model store unreadable');
    return engine == null
        ? 'Download the AI model in Settings > Optional AI'
        : null;
  }

  @override
  Future<TextGenerationEngine> open() {
    opens++;
    if (openThrows) throw StateError('Model file missing');
    return _open();
  }

  Future<TextGenerationEngine> _open() async {
    await openGate?.future;
    return engine!;
  }
}

/// Keeps drafts in memory, so widget tests need no real file work.
class _MemoryStore extends WritingStore {
  _MemoryStore() : super(Directory('unused'));

  final drafts = <WritingKind, WritingDraft>{};

  /// When set, [save] waits for it.
  Completer<void>? saveGate;

  /// When set, [load] waits for it.
  Completer<void>? loadGate;

  /// Kinds whose saved draft cannot be read for now.
  final failLoad = <WritingKind>{};

  @override
  Future<WritingDraft?> load(String conferenceId, WritingKind kind) async {
    await loadGate?.future;
    if (failLoad.contains(kind)) {
      throw const FormatException('Saved draft is unreadable');
    }
    return drafts[kind];
  }

  @override
  Future<void> save(WritingDraft draft) async {
    await saveGate?.future;
    drafts[draft.kind] = draft;
  }
}

void main() {
  late AppDatabase db;
  late ConferenceRepository conferences;
  late String conferenceId;
  late _MemoryStore store;

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    conferences = ConferenceRepository(db);
    conferenceId = (await conferences.create(
      name: 'Samlytics Conference 2026',
      timezone: 'Europe/London',
    )).id;
    store = _MemoryStore();
  });

  tearDown(() async => db.close());

  WritingMaterial material({
    int sources = 2,
    int without = 1,
    int private = 1,
  }) => WritingMaterial(
    context: const WritingContext(conferenceName: 'Samlytics Conference 2026'),
    sources: [for (var i = 0; i < sources; i++) source('s$i')],
    withoutSummary: without,
    privateLeftOut: private,
  );

  Future<void> pump(
    WidgetTester tester, {
    FakeTextGenerationEngine? engine,
    WritingMaterial? given,
    bool recording = false,
    Future<WritingMaterial?> Function(String)? loadMaterial,
    Future<WritingStore> Function()? openStore,
    bool pushed = false,
    bool modelCheckFails = false,
    _Model? model,
  }) async {
    final m = given ?? material();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          conferenceRepositoryProvider.overrideWithValue(conferences),
          writingMaterialProvider.overrideWithValue(
            loadMaterial ?? (_) async => m,
          ),
          writingStoreProvider.overrideWithValue(
            openStore ?? () async => store,
          ),
          summaryModelAccessProvider.overrideWithValue(
            model ?? _Model(engine, checkFails: modelCheckFails),
          ),
          summaryBlockedByRecordingProvider.overrideWithValue(() => recording),
        ],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: pushed
              ? Builder(
                  builder: (context) => TextButton(
                    key: const Key('open-writing'),
                    onPressed: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) =>
                            ConferenceWritingScreen(conferenceId: conferenceId),
                      ),
                    ),
                    child: const Text('Open'),
                  ),
                )
              : ConferenceWritingScreen(conferenceId: conferenceId),
        ),
      ),
    );
    if (pushed) {
      await tester.tap(find.byKey(const Key('open-writing')));
    }
    if (loadMaterial == null) await tester.pumpAndSettle();
  }

  /// A summary of [a] that matches the session now.
  Future<SessionSummary> freshSummary(
    Activity a, {
    bool? hasPrivateNotes = false,
  }) async => summaryOf(
    a.id,
    hasPrivateNotes: hasPrivateNotes,
    fingerprint: (await currentSessionMaterial(
      a,
      media: MediaAssetRepository(db),
      cuts: CutRangeRepository(db),
      transcripts: (_) async => const [],
    )).fingerprint,
  );

  WritingDraft saved(WritingKind kind, String text) => WritingDraft(
    conferenceId: conferenceId,
    kind: kind,
    modelId: 'gemma',
    createdAt: DateTime.utc(2026, 12, 22),
    text: text,
    sourcesFingerprint: writingSourcesFingerprint(
      material().sources,
      context: material().context,
    ),
    sessionIds: const ['s0', 's1'],
    privateSessionIds: const [],
  );

  bool enabled(WidgetTester tester, String key) =>
      tester.widget<ButtonStyleButton>(find.byKey(Key(key))).onPressed != null;

  String text(WidgetTester tester, String key) =>
      tester.widget<Text>(find.byKey(Key(key))).data!;

  testWidgets('P3-03 shows what the write-up uses and what is left out', (
    tester,
  ) async {
    await pump(tester, engine: FakeTextGenerationEngine(respond: (_) => 'x'));
    expect(
      text(tester, 'writing-sources'),
      'Uses the summaries of 2 sessions.',
    );
    expect(find.textContaining('1 session has no summary yet'), findsOneWidget);
    // The briefing may use private sessions, so it reports none left out;
    // the public kinds do.
    expect(find.textContaining('private session is left out'), findsNothing);
    expect(find.text('Write briefing note'), findsOneWidget);
    await tester.tap(find.byKey(const Key('writing-kind-linkedin')));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('1 private session is left out'),
      findsOneWidget,
    );
  });

  WritingMaterial withPrivate() => WritingMaterial(
    context: const WritingContext(conferenceName: 'Samlytics'),
    sources: [source('s0'), source('s2')],
    withoutSummary: 0,
    privateLeftOut: 1,
    listedPublicIds: const {'s0', 's2'},
    privateSources: [
      WritingSource(
        activityId: 's1',
        title: 'Private chat',
        summary: summaryOf('s1', text: 'A confidential plan was shared.'),
        isPrivate: true,
      ),
    ],
    listedOrder: const ['s0', 's1', 's2'],
  );

  testWidgets('P3-03 the briefing uses private sessions, in conference '
      'order, and says to keep it internal (owner decision)', (tester) async {
    final engine = FakeTextGenerationEngine(respond: (_) => 'Internal brief.');
    await pump(tester, engine: engine, given: withPrivate());
    expect(
      text(tester, 'writing-sources'),
      'Uses the summaries of 3 sessions.',
    );
    expect(
      text(tester, 'writing-private-included'),
      'Includes 1 private session. Keep this briefing internal.',
    );
    await tester.tap(find.byKey(const Key('writing-create')));
    await tester.pumpAndSettle();
    final prompt = engine.requests.single.prompt;
    expect(prompt, contains('A confidential plan was shared.'));
    expect(
      prompt.indexOf('Session s0'),
      lessThan(prompt.indexOf('Private chat')),
    );
    expect(
      prompt.indexOf('Private chat'),
      lessThan(prompt.indexOf('Session s2')),
    );
    expect(store.drafts[WritingKind.briefing]!.sessionIds, ['s0', 's1', 's2']);
    expect(find.byKey(const Key('writing-draft-private')), findsOneWidget);
    expect(find.byKey(const Key('writing-private')), findsNothing);
    expect(find.byKey(const Key('writing-copy')), findsOneWidget);
    // Not stale: the briefing's fingerprint covers the private session.
    expect(find.byKey(const Key('writing-stale')), findsNothing);
  });

  testWidgets('P3-03 a briefing from a summary with private thoughts records '
      'it; the public kinds leave that session out (Codex review round 29)', (
    tester,
  ) async {
    final engine = FakeTextGenerationEngine(respond: (_) => 'Text.');
    await pump(
      tester,
      engine: engine,
      given: WritingMaterial(
        context: const WritingContext(conferenceName: 'Samlytics'),
        sources: [source('s0')],
        withoutSummary: 0,
        privateLeftOut: 0,
        listedPublicIds: const {'s0', 's1'},
        privateSources: [
          WritingSource(
            activityId: 's1',
            title: 'Workshop',
            summary: summaryOf('s1', text: 'My private view on pricing.'),
            isPrivate: true,
          ),
        ],
        listedOrder: const ['s0', 's1'],
        privateNoteIds: const {'s1'},
      ),
    );
    expect(
      text(tester, 'writing-private-included'),
      'Includes private thoughts from 1 session. Keep this briefing internal.',
    );
    await tester.tap(find.byKey(const Key('writing-create')));
    await tester.pumpAndSettle();
    expect(engine.requests.single.prompt, contains('My private view'));
    expect(store.drafts[WritingKind.briefing]!.privateSessionIds, ['s1']);
    expect(find.byKey(const Key('writing-draft-private')), findsOneWidget);

    await tester.tap(find.byKey(const Key('writing-kind-linkedin')));
    await tester.pumpAndSettle();
    expect(
      find.textContaining(
        '1 session is left out because its summary may '
        'include private thoughts',
      ),
      findsOneWidget,
    );
    // The fake stays cancelled after the first run closes it.
    engine.cancelled = false;
    await tester.ensureVisible(find.byKey(const Key('writing-create')));
    await tester.tap(find.byKey(const Key('writing-create')));
    await tester.pumpAndSettle();
    expect(engine.requests, hasLength(2));
    expect(engine.requests.last.prompt, isNot(contains('My private view')));
    expect(store.drafts[WritingKind.linkedin]!.sessionIds, ['s0']);
    expect(store.drafts[WritingKind.linkedin]!.privateSessionIds, isEmpty);
  });

  testWidgets('P3-03 undo cannot bring back the draft that Write again '
      'replaced (Codex review round 61)', (tester) async {
    store.drafts[WritingKind.briefing] = saved(
      WritingKind.briefing,
      'Old draft',
    );
    await pump(
      tester,
      engine: FakeTextGenerationEngine(respond: (_) => 'New draft'),
    );
    final field = find.byKey(const Key('writing-text'));
    await tester.tap(field);
    await tester.pump(const Duration(seconds: 1));
    await tester.ensureVisible(find.byKey(const Key('writing-create')));
    await tester.tap(find.byKey(const Key('writing-create')));
    await tester.pumpAndSettle();
    String shown() => tester.widget<TextField>(field).controller!.text;
    expect(shown(), 'New draft');
    await tester.ensureVisible(field);
    await tester.tap(field);
    await tester.pump(const Duration(seconds: 1));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(shown(), 'New draft');
  });

  testWidgets('P3-03 a model that fails as it is opened resets the screen '
      'with an error (Codex review round 51)', (tester) async {
    final engine = FakeTextGenerationEngine(respond: (_) => 'Brief.');
    final model = _Model(engine)..openThrows = true;
    await pump(tester, engine: engine, model: model);
    await tester.tap(find.byKey(const Key('writing-create')));
    await tester.pumpAndSettle();
    expect(text(tester, 'writing-error'), contains('could not be written'));
    expect(find.byKey(const Key('writing-stop')), findsNothing);
    expect(find.byKey(const Key('writing-create')), findsOneWidget);
    model.openThrows = false;
    await tester.tap(find.byKey(const Key('writing-create')));
    await tester.pumpAndSettle();
    expect(store.drafts[WritingKind.briefing]!.text, 'Brief.');
  });

  testWidgets('P3-03 Stop then Write while the model is checked waits for '
      'the same check (Codex review round 45)', (tester) async {
    final engine = FakeTextGenerationEngine(respond: (_) => 'Brief.');
    final model = _Model(engine)..openGate = Completer<void>();
    await pump(tester, engine: engine, model: model);
    await tester.tap(find.byKey(const Key('writing-create')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('writing-stop')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('writing-create')));
    await tester.pump();
    model.openGate!.complete();
    await tester.pumpAndSettle();
    expect(model.opens, 1);
    expect(engine.requests, hasLength(1));
    expect(store.drafts[WritingKind.briefing]!.text, 'Brief.');
    expect(engine.disposed, isTrue);
  });

  testWidgets('P3-03 a draft keeps its recorded privacy after the session '
      'is cleaned, and an unrecorded one counts as private (Codex review '
      'round 30)', (tester) async {
    WritingDraft recorded(WritingKind kind, String text, List<String>? ids) =>
        WritingDraft(
          conferenceId: conferenceId,
          kind: kind,
          modelId: 'gemma',
          createdAt: DateTime.utc(2026, 12, 22),
          text: text,
          sourcesFingerprint: 'fp',
          sessionIds: const ['s0', 's1'],
          privateSessionIds: ids,
        );
    // s1 is public and clean now; the drafts recorded private material.
    store.drafts[WritingKind.briefing] = recorded(
      WritingKind.briefing,
      'Brief',
      const ['s1'],
    );
    store.drafts[WritingKind.linkedin] = recorded(
      WritingKind.linkedin,
      'Post',
      null,
    );
    await pump(tester, engine: FakeTextGenerationEngine(respond: (_) => 'x'));
    expect(find.text('Brief'), findsOneWidget);
    expect(find.byKey(const Key('writing-draft-private')), findsOneWidget);
    await tester.tap(find.byKey(const Key('writing-kind-linkedin')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('writing-private')), findsOneWidget);
    expect(find.text('Post'), findsNothing);
  });

  testWidgets('P3-03 a public draft stays hidden while a session it used has '
      'an unreadable summary (Codex review round 32)', (tester) async {
    store.drafts[WritingKind.blog] = saved(WritingKind.blog, 'Blog');
    await pump(
      tester,
      engine: FakeTextGenerationEngine(respond: (_) => 'x'),
      given: WritingMaterial(
        context: const WritingContext(conferenceName: 'Samlytics'),
        sources: [source('s0')],
        withoutSummary: 0,
        privateLeftOut: 0,
        unreadable: 1,
        listedPublicIds: const {'s0', 's1'},
        listedOrder: const ['s0', 's1'],
        unreadableIds: const {'s1'},
      ),
    );
    await tester.tap(find.byKey(const Key('writing-kind-blog')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('writing-private')), findsOneWidget);
    expect(find.text('Blog'), findsNothing);
  });

  testWidgets('P3-03 a draft that used a session changed since says so '
      '(Codex review round 33)', (tester) async {
    store.drafts[WritingKind.briefing] = saved(WritingKind.briefing, 'Brief');
    await pump(
      tester,
      engine: FakeTextGenerationEngine(respond: (_) => 'x'),
      given: WritingMaterial(
        context: const WritingContext(conferenceName: 'Samlytics'),
        sources: [source('s0')],
        withoutSummary: 0,
        privateLeftOut: 0,
        listedPublicIds: const {'s0', 's1'},
        listedOrder: const ['s0', 's1'],
        outOfDateIds: const {'s1'},
      ),
    );
    expect(find.byKey(const Key('writing-out-of-date')), findsOneWidget);
    expect(
      find.textContaining(
        '1 summary is out of date because the session '
        'changed',
      ),
      findsOneWidget,
    );
  });

  test('P3-03 a draft matching its sessions now is not called out of date, '
      'even if a summary is, as in exports (Codex review round 39)', () {
    const m = WritingMaterial(
      context: WritingContext(conferenceName: 'Samlytics'),
      sources: [],
      withoutSummary: 0,
      privateLeftOut: 0,
      outOfDateIds: {'s0'},
      currentFingerprints: {'s0': 'a'},
    );
    WritingDraft draft(Map<String, String> prints) => WritingDraft(
      conferenceId: conferenceId,
      kind: WritingKind.briefing,
      modelId: 'gemma',
      createdAt: DateTime.utc(2026, 12, 22),
      text: 'Text',
      sourcesFingerprint: 'fp',
      sessionIds: const ['s0'],
      privateSessionIds: const [],
      materialFingerprints: prints,
    );
    expect(m.draftMayBeOutdated(draft(const {'s0': 'a'})), isFalse);
    expect(m.draftMayBeOutdated(draft(const {'s0': 'old'})), isTrue);
  });

  testWidgets('P3-03 a draft keeps its changed-session warning after the '
      'summary is made again (Codex review round 35)', (tester) async {
    WritingDraft withPrints(WritingKind kind, Map<String, String>? prints) =>
        WritingDraft(
          conferenceId: conferenceId,
          kind: kind,
          modelId: 'gemma',
          createdAt: DateTime.utc(2026, 12, 22),
          text: 'Text',
          sourcesFingerprint: 'fp',
          sessionIds: const ['s0', 's1'],
          privateSessionIds: const [],
          materialFingerprints: prints,
        );
    WritingMaterial now() => WritingMaterial(
      context: const WritingContext(conferenceName: 'Samlytics'),
      sources: [source('s0'), source('s1')],
      withoutSummary: 0,
      privateLeftOut: 0,
      currentFingerprints: const {'s0': 'a', 's1': 'b-after-cut'},
    );
    // s1 changed since the briefing was written; the outline matches; the
    // blog recorded nothing.
    store.drafts[WritingKind.briefing] = withPrints(WritingKind.briefing, {
      's0': 'a',
      's1': 'b',
    });
    store.drafts[WritingKind.outline] = withPrints(WritingKind.outline, {
      's0': 'a',
      's1': 'b-after-cut',
    });
    store.drafts[WritingKind.blog] = withPrints(WritingKind.blog, null);
    await pump(
      tester,
      engine: FakeTextGenerationEngine(respond: (_) => 'x'),
      given: now(),
    );
    expect(find.byKey(const Key('writing-out-of-date')), findsOneWidget);
    await tester.tap(find.byKey(const Key('writing-kind-outline')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('writing-out-of-date')), findsNothing);
    await tester.tap(find.byKey(const Key('writing-kind-blog')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('writing-out-of-date')), findsOneWidget);
  });

  test('P3-03 material: a summary made before the session changed is not '
      'used by any kind (Codex review round 33)', () async {
    final activities = ActivityRepository(db);
    final typeId = (await activities.types())
        .firstWhere((t) => t.key == 'session')
        .id;
    final kept = await activities.create(
      conferenceId: conferenceId,
      typeId: typeId,
    );
    final changed = await activities.create(
      conferenceId: conferenceId,
      typeId: typeId,
    );
    final temp = await Directory.systemTemp.createTemp('attenlume_wm_');
    addTearDown(() => temp.delete(recursive: true));
    final summaries = SummaryStore(temp);
    await summaries.save(await freshSummary(kept));
    await summaries.save(await freshSummary(changed));
    await activities.update(
      changed.id,
      const ActivitiesCompanion(notesMd: Value('Added after the summary.')),
    );

    final container = ProviderContainer(
      overrides: [
        conferenceRepositoryProvider.overrideWithValue(conferences),
        activityRepositoryProvider.overrideWithValue(activities),
        summaryStoreProvider.overrideWithValue(() async => summaries),
        mediaAssetRepositoryProvider.overrideWithValue(
          MediaAssetRepository(db),
        ),
        cutRangeRepositoryProvider.overrideWithValue(CutRangeRepository(db)),
        summaryTranscriptIndexProvider.overrideWithValue(
          (_) =>
              (_) async => const [],
        ),
      ],
    );
    addTearDown(container.dispose);
    final m = (await container.read(writingMaterialProvider)(conferenceId))!;
    expect(m.outOfDateIds, {changed.id});
    for (final kind in WritingKind.values) {
      expect(m.sourcesFor(kind).map((s) => s.activityId), [kept.id]);
    }
  });

  Future<WritingMaterial> loadMaterial(
    ActivityRepository activities,
    SummaryStore summaries, {
    void Function(String id)? onTranscripts,
    void Function(Set<String> ids)? onIndex,
    Set<String> failing = const {},
  }) async {
    final container = ProviderContainer(
      overrides: [
        conferenceRepositoryProvider.overrideWithValue(conferences),
        activityRepositoryProvider.overrideWithValue(activities),
        summaryStoreProvider.overrideWithValue(() async => summaries),
        writingStoreProvider.overrideWithValue(() async => store),
        mediaAssetRepositoryProvider.overrideWithValue(
          MediaAssetRepository(db),
        ),
        cutRangeRepositoryProvider.overrideWithValue(CutRangeRepository(db)),
        summaryTranscriptIndexProvider.overrideWithValue((ids) {
          onIndex?.call(ids);
          return (id) async {
            onTranscripts?.call(id);
            if (failing.contains(id)) {
              throw const FileSystemException('Transcripts unreadable');
            }
            return const [];
          };
        }),
      ],
    );
    addTearDown(container.dispose);
    return (await container.read(writingMaterialProvider)(conferenceId))!;
  }

  test('P3-03 material: notes made private after a clean summary keep '
      'public drafts hidden (Codex review round 37)', () async {
    final activities = ActivityRepository(db);
    final typeId = (await activities.types())
        .firstWhere((t) => t.key == 'session')
        .id;
    final session = await activities.create(
      conferenceId: conferenceId,
      typeId: typeId,
    );
    final temp = await Directory.systemTemp.createTemp('attenlume_wm_');
    addTearDown(() => temp.delete(recursive: true));
    final summaries = SummaryStore(temp);
    await summaries.save(await freshSummary(session));
    await activities.update(
      session.id,
      ActivitiesCompanion(
        notesMd: Value(formatQuickThought('My view.', isPrivate: true)),
      ),
    );
    final m = await loadMaterial(activities, summaries);
    expect(m.privateNoteIds, isEmpty);
    expect(m.notesPrivateNowIds, {session.id});
    expect(m.allowedIdsFor(WritingKind.linkedin), isEmpty);
    expect(m.privateIds, contains(session.id));
  });

  test(
    'P3-03 material: a session used by a draft that cannot be read counts as '
    'private (Codex review round 38)',
    () async {
      final activities = ActivityRepository(db);
      final typeId = (await activities.types())
          .firstWhere((t) => t.key == 'session')
          .id;
      final session = await activities.create(
        conferenceId: conferenceId,
        typeId: typeId,
      );
      final temp = await Directory.systemTemp.createTemp('attenlume_wm_');
      addTearDown(() => temp.delete(recursive: true));
      store.drafts[WritingKind.linkedin] = WritingDraft(
        conferenceId: conferenceId,
        kind: WritingKind.linkedin,
        modelId: 'gemma',
        createdAt: DateTime.utc(2026, 12, 22),
        text: 'Post',
        sourcesFingerprint: 'fp',
        sessionIds: [session.id],
        privateSessionIds: const [],
      );
      final m = await loadMaterial(
        activities,
        SummaryStore(temp),
        failing: {session.id},
      );
      expect(m.notesPrivateNowIds, {session.id});
      expect(m.allowedIdsFor(WritingKind.linkedin), isEmpty);
    },
  );

  test('P3-03 transcripts for many sessions come from one scan (Codex '
      'review round 42)', () async {
    var scans = 0;
    final lookup = transcriptIndex(() async {
      scans++;
      return const [];
    });
    for (final id in ['a', 'b', 'c', 'a']) {
      expect(await lookup(id), isEmpty);
    }
    expect(scans, 1);
  });

  test('P3-03 a failed transcript scan fails only the unreadable session '
      '(Codex review round 56)', () async {
    final one = <String>[];
    final lookup = transcriptIndex(
      () async => throw const FileSystemException('One folder unreadable'),
      listOne: (id) async {
        one.add(id);
        if (id == 'bad') {
          throw const FileSystemException('Unreadable');
        }
        return const [];
      },
    );
    expect(await lookup('good'), isEmpty);
    await expectLater(lookup('bad'), throwsA(isA<FileSystemException>()));
    expect(one, ['good', 'bad']);
  });

  test('P3-03 material: sessions are only read when they have a summary or '
      'a saved draft used them (Codex review round 37)', () async {
    final activities = ActivityRepository(db);
    final typeId = (await activities.types())
        .firstWhere((t) => t.key == 'session')
        .id;
    final summarised = await activities.create(
      conferenceId: conferenceId,
      typeId: typeId,
    );
    final inDraft = await activities.create(
      conferenceId: conferenceId,
      typeId: typeId,
    );
    final untouched = await activities.create(
      conferenceId: conferenceId,
      typeId: typeId,
    );
    final temp = await Directory.systemTemp.createTemp('attenlume_wm_');
    addTearDown(() => temp.delete(recursive: true));
    final summaries = SummaryStore(temp);
    await summaries.save(await freshSummary(summarised));
    store.drafts[WritingKind.blog] = WritingDraft(
      conferenceId: conferenceId,
      kind: WritingKind.blog,
      modelId: 'gemma',
      createdAt: DateTime.utc(2026, 12, 22),
      text: 'Blog',
      sourcesFingerprint: 'fp',
      sessionIds: [inDraft.id],
      privateSessionIds: const [],
    );
    final read = <String>[];
    Set<String>? indexed;
    final m = await loadMaterial(
      activities,
      summaries,
      onTranscripts: read.add,
      onIndex: (ids) => indexed = ids,
    );
    expect(read, unorderedEquals([summarised.id, inDraft.id]));
    // The one transcript scan covers only those sessions, so an unrelated
    // session's transcripts are never opened (Codex review round 55).
    expect(indexed, {summarised.id, inDraft.id});
    expect(read, isNot(contains(untouched.id)));
    expect(m.currentFingerprints!.keys, unorderedEquals(read));
  });

  test(
    'P3-03 material: an unchanged summary saved before privacy was '
    'recorded can be used for public writing (Codex review round 60)',
    () async {
      final activities = ActivityRepository(db);
      final typeId = (await activities.types())
          .firstWhere((t) => t.key == 'session')
          .id;
      final session = await activities.create(
        conferenceId: conferenceId,
        typeId: typeId,
      );
      final temp = await Directory.systemTemp.createTemp('attenlume_wm_');
      addTearDown(() => temp.delete(recursive: true));
      final summaries = SummaryStore(temp);
      await summaries.save(await freshSummary(session, hasPrivateNotes: null));
      final m = await loadMaterial(activities, summaries);
      expect(m.privateNoteIds, isEmpty);
      expect(m.allowedIdsFor(WritingKind.linkedin), {session.id});
      expect(
        m.sourcesFor(WritingKind.linkedin).single.summary.hasPrivateNotes,
        isFalse,
      );

      // Private notes added since: the summary is out of date and private.
      await activities.update(
        session.id,
        ActivitiesCompanion(
          notesMd: Value(formatQuickThought('My view.', isPrivate: true)),
        ),
      );
      final later = await loadMaterial(activities, summaries);
      expect(later.privateNoteIds, {session.id});
      expect(later.allowedIdsFor(WritingKind.linkedin), isEmpty);
    },
  );

  test('P3-03 material: when a saved draft cannot be read, every session '
      'is checked (Codex review round 48)', () async {
    final activities = ActivityRepository(db);
    final typeId = (await activities.types())
        .firstWhere((t) => t.key == 'session')
        .id;
    final session = await activities.create(
      conferenceId: conferenceId,
      typeId: typeId,
    );
    await activities.update(
      session.id,
      ActivitiesCompanion(
        notesMd: Value(formatQuickThought('My view.', isPrivate: true)),
      ),
    );
    final temp = await Directory.systemTemp.createTemp('attenlume_wm_');
    addTearDown(() => temp.delete(recursive: true));
    store.failLoad.add(WritingKind.linkedin);
    final read = <String>[];
    final m = await loadMaterial(
      activities,
      SummaryStore(temp),
      onTranscripts: read.add,
    );
    expect(read, [session.id]);
    expect(m.notesPrivateNowIds, {session.id});
    expect(m.allowedIdsFor(WritingKind.linkedin), isEmpty);
    store.failLoad.clear();
  });

  test('P3-03 material: a summary with private thoughts keeps the session '
      'private after it goes out of date (Codex review round 34)', () async {
    final activities = ActivityRepository(db);
    final typeId = (await activities.types())
        .firstWhere((t) => t.key == 'session')
        .id;
    final session = await activities.create(
      conferenceId: conferenceId,
      typeId: typeId,
    );
    final temp = await Directory.systemTemp.createTemp('attenlume_wm_');
    addTearDown(() => temp.delete(recursive: true));
    final summaries = SummaryStore(temp);
    await summaries.save(await freshSummary(session, hasPrivateNotes: true));
    await activities.update(
      session.id,
      const ActivitiesCompanion(notesMd: Value('Changed later.')),
    );
    final container = ProviderContainer(
      overrides: [
        conferenceRepositoryProvider.overrideWithValue(conferences),
        activityRepositoryProvider.overrideWithValue(activities),
        summaryStoreProvider.overrideWithValue(() async => summaries),
        mediaAssetRepositoryProvider.overrideWithValue(
          MediaAssetRepository(db),
        ),
        cutRangeRepositoryProvider.overrideWithValue(CutRangeRepository(db)),
        summaryTranscriptIndexProvider.overrideWithValue(
          (_) =>
              (_) async => const [],
        ),
      ],
    );
    addTearDown(container.dispose);
    final m = (await container.read(writingMaterialProvider)(conferenceId))!;
    expect(m.outOfDateIds, {session.id});
    expect(m.privateNoteIds, {session.id});
    expect(m.allowedIdsFor(WritingKind.linkedin), isEmpty);
  });

  testWidgets('P3-03 with summaries that cannot be used for a kind, it does '
      'not say there are none (Codex review round 30)', (tester) async {
    await pump(
      tester,
      engine: FakeTextGenerationEngine(respond: (_) => 'x'),
      given: WritingMaterial(
        context: const WritingContext(conferenceName: 'Samlytics'),
        sources: const [],
        withoutSummary: 0,
        privateLeftOut: 0,
        listedPublicIds: const {'s1'},
        privateSources: [
          WritingSource(
            activityId: 's1',
            title: 'Workshop',
            summary: summaryOf('s1'),
            isPrivate: true,
          ),
        ],
        listedOrder: const ['s1'],
        privateNoteIds: const {'s1'},
      ),
    );
    await tester.tap(find.byKey(const Key('writing-kind-outline')));
    await tester.pumpAndSettle();
    expect(
      text(tester, 'writing-sources'),
      'No session summary can be used for a presentation outline.',
    );
    expect(find.byKey(const Key('writing-create')), findsNothing);
  });

  testWidgets('P3-03 the public kinds still never use private sessions '
      '(owner decision)', (tester) async {
    final engine = FakeTextGenerationEngine(respond: (_) => 'Post.');
    await pump(tester, engine: engine, given: withPrivate());
    await tester.tap(find.byKey(const Key('writing-kind-linkedin')));
    await tester.pumpAndSettle();
    expect(
      text(tester, 'writing-sources'),
      'Uses the summaries of 2 sessions.',
    );
    expect(find.byKey(const Key('writing-private-included')), findsNothing);
    await tester.tap(find.byKey(const Key('writing-create')));
    await tester.pumpAndSettle();
    expect(
      engine.requests.single.prompt,
      isNot(contains('A confidential plan was shared.')),
    );
    expect(store.drafts[WritingKind.linkedin]!.sessionIds, ['s0', 's2']);
    expect(find.byKey(const Key('writing-draft-private')), findsNothing);
  });

  testWidgets('P3-03 a briefing stays shown when a session it used is made '
      'private, but a public kind is hidden (owner decision)', (tester) async {
    // Both drafts used s0 and s1; s1 is private now.
    store.drafts[WritingKind.briefing] = saved(WritingKind.briefing, 'Brief');
    store.drafts[WritingKind.blog] = saved(WritingKind.blog, 'Blog');
    await pump(
      tester,
      engine: FakeTextGenerationEngine(respond: (_) => 'x'),
      given: withPrivate(),
    );
    expect(find.text('Brief'), findsOneWidget);
    expect(find.byKey(const Key('writing-draft-private')), findsOneWidget);
    await tester.tap(find.byKey(const Key('writing-kind-blog')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('writing-private')), findsOneWidget);
    expect(find.text('Blog'), findsNothing);
  });

  testWidgets('P3-03 writing makes an editable draft, labelled as '
      'machine-generated, and saves it', (tester) async {
    final engine = FakeTextGenerationEngine(
      respond: (_) => '# Briefing\nSmaller teams win.',
    );
    await pump(tester, engine: engine);
    await tester.tap(find.byKey(const Key('writing-kind-linkedin')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('writing-create')));
    await tester.pumpAndSettle();

    expect(engine.requests, hasLength(1));
    expect(engine.requests.single.system, contains('LinkedIn'));
    expect(engine.disposed, isTrue);
    expect(store.drafts[WritingKind.linkedin]!.text, contains('Smaller teams'));
    expect(text(tester, 'writing-label'), contains('Machine-generated by'));
    expect(find.text('Write again'), findsOneWidget);

    await tester.enterText(
      find.byKey(const Key('writing-text')),
      'My own post.',
    );
    await tester.pump();
    await tester.ensureVisible(find.byKey(const Key('writing-save')));
    await tester.tap(find.byKey(const Key('writing-save')));
    await tester.pumpAndSettle();
    expect(store.drafts[WritingKind.linkedin]!.text, 'My own post.');
    expect(store.drafts[WritingKind.linkedin]!.edited, isTrue);
    expect(text(tester, 'writing-label'), contains('edited by you'));
  });

  testWidgets('P3-03 each kind keeps its own draft', (tester) async {
    store.drafts[WritingKind.outline] = WritingDraft(
      conferenceId: conferenceId,
      kind: WritingKind.outline,
      modelId: 'gemma',
      createdAt: DateTime.utc(2026, 12, 22),
      text: 'Slide 1: Why it matters',
      sourcesFingerprint: writingSourcesFingerprint(
        material().sources,
        context: material().context,
      ),
      sessionIds: const ['s0', 's1'],
      privateSessionIds: const [],
    );
    await pump(tester, engine: FakeTextGenerationEngine(respond: (_) => 'x'));
    expect(find.byKey(const Key('writing-text')), findsNothing);

    await tester.tap(find.byKey(const Key('writing-kind-outline')));
    await tester.pumpAndSettle();
    expect(find.text('Slide 1: Why it matters'), findsOneWidget);
    expect(find.byKey(const Key('writing-stale')), findsNothing);
  });

  testWidgets('P3-03 a draft written before summaries changed says so', (
    tester,
  ) async {
    store.drafts[WritingKind.briefing] = WritingDraft(
      conferenceId: conferenceId,
      kind: WritingKind.briefing,
      modelId: 'gemma',
      createdAt: DateTime.utc(2026, 12, 22),
      text: 'Old briefing',
      sourcesFingerprint: 'older',
      sessionIds: const ['s0'],
      sessionsLeftOut: 1,
    );
    await pump(tester, engine: FakeTextGenerationEngine(respond: (_) => 'x'));
    expect(find.byKey(const Key('writing-stale')), findsOneWidget);
    expect(text(tester, 'writing-left-out'), contains('1 session did not fit'));
  });

  testWidgets('P3-03 a small-model draft carries a stronger warning', (
    tester,
  ) async {
    WritingDraft byModel(String modelId) => WritingDraft(
      conferenceId: conferenceId,
      kind: WritingKind.briefing,
      modelId: modelId,
      createdAt: DateTime.utc(2026, 12, 22),
      text: 'Briefing',
      sourcesFingerprint: writingSourcesFingerprint(
        material().sources,
        context: material().context,
      ),
      sessionIds: const ['s0', 's1'],
    );
    store.drafts[WritingKind.briefing] = byModel('gemma-3-1b-it-q4');
    await pump(tester, engine: FakeTextGenerationEngine(respond: (_) => 'x'));
    expect(find.byKey(const Key('writing-small-model')), findsOneWidget);
    expect(isSmallWritingModel('gemma-4-e2b-q4'), isFalse);
    expect(isSmallWritingModel('gemma-3-1b-it-q4'), isTrue);
  });

  testWidgets('P3-03 a save in progress cannot be overtaken by switching '
      'kind, and text typed meanwhile stays unsaved (Codex review)', (
    tester,
  ) async {
    store.drafts[WritingKind.briefing] = saved(WritingKind.briefing, 'Old');
    store.drafts[WritingKind.outline] = saved(WritingKind.outline, 'Outline');
    await pump(tester, engine: FakeTextGenerationEngine(respond: (_) => 'x'));
    await tester.enterText(find.byKey(const Key('writing-text')), 'Edited');
    await tester.pump();
    store.saveGate = Completer<void>();
    await tester.ensureVisible(find.byKey(const Key('writing-save')));
    await tester.tap(find.byKey(const Key('writing-save')));
    await tester.pump();

    final outline = tester.widget<ChoiceChip>(
      find.byKey(const Key('writing-kind-outline')),
    );
    expect(outline.onSelected, isNull);
    await tester.enterText(
      find.byKey(const Key('writing-text')),
      'Edited more',
    );
    await tester.pump();

    store.saveGate!.complete();
    await tester.pumpAndSettle();
    expect(store.drafts[WritingKind.briefing]!.text, 'Edited');
    expect(store.drafts[WritingKind.outline]!.text, 'Outline');
    expect(find.text('Edited more'), findsOneWidget);
    expect(enabled(tester, 'writing-save'), isTrue);
  });

  testWidgets('P3-03 Save and Copy come back when cleared text is typed '
      'again (Codex review)', (tester) async {
    store.drafts[WritingKind.briefing] = saved(WritingKind.briefing, 'Old');
    await pump(tester, engine: FakeTextGenerationEngine(respond: (_) => 'x'));
    await tester.enterText(find.byKey(const Key('writing-text')), '');
    await tester.pump();
    expect(enabled(tester, 'writing-save'), isFalse);
    expect(enabled(tester, 'writing-copy'), isFalse);
    await tester.enterText(find.byKey(const Key('writing-text')), 'New');
    await tester.pump();
    expect(enabled(tester, 'writing-save'), isTrue);
    expect(enabled(tester, 'writing-copy'), isTrue);
  });

  testWidgets('P3-03 Stop after the model answered still saves nothing '
      '(Codex review)', (tester) async {
    final opening = Completer<void>();
    var opens = 0;
    await pump(
      tester,
      engine: FakeTextGenerationEngine(respond: (_) => 'New draft'),
      openStore: () async {
        // The first open loads the draft; the next is the save.
        if (opens++ > 0) await opening.future;
        return store;
      },
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('writing-create')));
    for (var i = 0; i < 10 && opens < 2; i++) {
      await tester.pump();
    }
    expect(opens, 2);
    await tester.pump();
    await tester.tap(find.byKey(const Key('writing-stop')));
    await tester.pump();
    opening.complete();
    await tester.pumpAndSettle();
    expect(store.drafts, isEmpty);
    expect(find.byKey(const Key('writing-progress')), findsNothing);
  });

  testWidgets('P3-03 leaving while the summaries load causes no error '
      '(Codex review)', (tester) async {
    final loading = Completer<WritingMaterial?>();
    await pump(
      tester,
      engine: FakeTextGenerationEngine(respond: (_) => 'x'),
      loadMaterial: (_) => loading.future,
    );
    await tester.pumpWidget(const SizedBox());
    loading.complete(material());
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('P3-03 a draft from a session made private since cannot be '
      'copied (Codex review round 2)', (tester) async {
    store.drafts[WritingKind.linkedin] = saved(WritingKind.linkedin, 'Post');
    final m = WritingMaterial(
      context: const WritingContext(conferenceName: 'Samlytics'),
      sources: [source('s0')],
      withoutSummary: 0,
      privateLeftOut: 1,
      listedPublicIds: const {'s0'},
    );
    await pump(
      tester,
      engine: FakeTextGenerationEngine(respond: (_) => 'x'),
      given: m,
    );
    await tester.tap(find.byKey(const Key('writing-kind-linkedin')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('writing-private')), findsOneWidget);
    // Withheld entirely: no editor to select from, no Copy (round 3).
    expect(find.byKey(const Key('writing-text')), findsNothing);
    expect(find.byKey(const Key('writing-copy')), findsNothing);
    expect(find.text('Post'), findsNothing);
  });

  testWidgets('P3-03 a draft stays hidden when a session it used is gone, '
      'for example deleted after being made private (Codex review round 4)', (
    tester,
  ) async {
    store.drafts[WritingKind.briefing] = saved(WritingKind.briefing, 'Brief');
    // The draft used s0 and s1; s1 no longer exists at all.
    final m = WritingMaterial(
      context: const WritingContext(conferenceName: 'Samlytics'),
      sources: [source('s0')],
      withoutSummary: 0,
      privateLeftOut: 0,
      listedPublicIds: const {'s0'},
    );
    await pump(
      tester,
      engine: FakeTextGenerationEngine(respond: (_) => 'x'),
      given: m,
    );
    expect(find.byKey(const Key('writing-private')), findsOneWidget);
    expect(find.text('Brief'), findsNothing);
  });

  testWidgets('P3-03 unsaved edits survive switching kind and back (Codex '
      'review round 2)', (tester) async {
    store.drafts[WritingKind.briefing] = saved(WritingKind.briefing, 'Old');
    store.drafts[WritingKind.outline] = saved(WritingKind.outline, 'Outline');
    await pump(tester, engine: FakeTextGenerationEngine(respond: (_) => 'x'));
    await tester.enterText(find.byKey(const Key('writing-text')), 'Mine');
    await tester.pump();
    await tester.tap(find.byKey(const Key('writing-kind-outline')));
    await tester.pumpAndSettle();
    expect(find.text('Outline'), findsWidgets);
    await tester.tap(find.byKey(const Key('writing-kind-briefing')));
    await tester.pumpAndSettle();
    expect(find.text('Mine'), findsOneWidget);
    expect(enabled(tester, 'writing-save'), isTrue);
    expect(store.drafts[WritingKind.briefing]!.text, 'Old');
  });

  testWidgets('P3-03 unsaved edits are kept when the saved draft briefly '
      'cannot be read, and come back once it can (Codex review round 7)', (
    tester,
  ) async {
    store.drafts[WritingKind.briefing] = saved(WritingKind.briefing, 'Old');
    store.drafts[WritingKind.outline] = saved(WritingKind.outline, 'Outline');
    await pump(tester, engine: FakeTextGenerationEngine(respond: (_) => 'x'));
    await tester.enterText(find.byKey(const Key('writing-text')), 'Mine');
    await tester.pump();
    await tester.tap(find.byKey(const Key('writing-kind-outline')));
    await tester.pumpAndSettle();
    store.failLoad.add(WritingKind.briefing);
    await tester.tap(find.byKey(const Key('writing-kind-briefing')));
    await tester.pumpAndSettle();
    expect(find.textContaining('unsaved changes are kept'), findsOneWidget);
    await tester.tap(find.byKey(const Key('writing-kind-outline')));
    await tester.pumpAndSettle();
    store.failLoad.clear();
    await tester.tap(find.byKey(const Key('writing-kind-briefing')));
    await tester.pumpAndSettle();
    expect(find.text('Mine'), findsOneWidget);
    expect(enabled(tester, 'writing-save'), isTrue);
  });

  testWidgets('P3-03 leaving with unsaved edits asks first, including '
      'edits cached for another kind (Codex review round 8)', (tester) async {
    store.drafts[WritingKind.briefing] = saved(WritingKind.briefing, 'Old');
    store.drafts[WritingKind.outline] = saved(WritingKind.outline, 'Outline');
    await pump(
      tester,
      engine: FakeTextGenerationEngine(respond: (_) => 'x'),
      pushed: true,
    );
    await tester.enterText(find.byKey(const Key('writing-text')), 'Mine');
    await tester.pump();
    // The edit is now out of sight, cached for the briefing.
    await tester.tap(find.byKey(const Key('writing-kind-outline')));
    await tester.pumpAndSettle();
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('Leave without saving?'), findsOneWidget);
    await tester.tap(find.byKey(const Key('writing-leave-stay')));
    await tester.pumpAndSettle();
    expect(find.byType(ConferenceWritingScreen), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('writing-leave-discard')));
    await tester.pumpAndSettle();
    expect(find.byType(ConferenceWritingScreen), findsNothing);
    expect(store.drafts[WritingKind.briefing]!.text, 'Old');
  });

  testWidgets('P3-03 Back waits while a save runs, so saved edits are '
      'never offered as discardable (Codex review round 10)', (tester) async {
    store.drafts[WritingKind.briefing] = saved(WritingKind.briefing, 'Old');
    await pump(
      tester,
      engine: FakeTextGenerationEngine(respond: (_) => 'x'),
      pushed: true,
    );
    await tester.enterText(find.byKey(const Key('writing-text')), 'Mine');
    await tester.pump();
    store.saveGate = Completer<void>();
    await tester.ensureVisible(find.byKey(const Key('writing-save')));
    await tester.tap(find.byKey(const Key('writing-save')));
    await tester.pump();
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('Leave without saving?'), findsNothing);
    expect(find.byType(ConferenceWritingScreen), findsOneWidget);
    store.saveGate!.complete();
    await tester.pumpAndSettle();
    expect(store.drafts[WritingKind.briefing]!.text, 'Mine');
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('Leave without saving?'), findsNothing);
    expect(find.byType(ConferenceWritingScreen), findsNothing);
  });

  testWidgets('P3-03 Back waits while a new draft replaces the old file '
      '(Codex review round 13)', (tester) async {
    await pump(
      tester,
      engine: FakeTextGenerationEngine(respond: (_) => 'New'),
      pushed: true,
    );
    store.saveGate = Completer<void>();
    await tester.tap(find.byKey(const Key('writing-create')));
    // Let the model answer and the save start; it then waits on the gate.
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
    }
    expect(find.byKey(const Key('writing-stop')), findsNothing);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('Leave without saving?'), findsNothing);
    expect(find.byType(ConferenceWritingScreen), findsOneWidget);
    store.saveGate!.complete();
    await tester.pumpAndSettle();
    expect(store.drafts[WritingKind.briefing]!.text, 'New');
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.byType(ConferenceWritingScreen), findsNothing);
  });

  testWidgets('P3-03 Back stops writing before asking, so Stay keeps the '
      'edits (Codex review round 14)', (tester) async {
    store.drafts[WritingKind.briefing] = saved(WritingKind.briefing, 'Old');
    final engine = FakeTextGenerationEngine(respond: (_) => 'New');
    await pump(tester, engine: engine, pushed: true);
    await tester.enterText(find.byKey(const Key('writing-text')), 'Mine');
    await tester.pump();
    final gate = Completer<void>();
    engine.gate = gate;
    await tester.ensureVisible(find.byKey(const Key('writing-create')));
    await tester.tap(find.byKey(const Key('writing-create')));
    await tester.pump();
    await tester.pump();
    expect(find.byKey(const Key('writing-progress')), findsOneWidget);
    await tester.pageBack();
    await tester.pump();
    expect(find.text('Leave without saving?'), findsOneWidget);
    // The model would answer now; the run was already stopped.
    if (!gate.isCompleted) gate.complete();
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('writing-leave-stay')));
    await tester.pumpAndSettle();
    expect(store.drafts[WritingKind.briefing]!.text, 'Old');
    expect(find.text('Mine'), findsOneWidget);
  });

  testWidgets('P3-03 leaving with nothing unsaved does not ask', (
    tester,
  ) async {
    store.drafts[WritingKind.briefing] = saved(WritingKind.briefing, 'Old');
    await pump(
      tester,
      engine: FakeTextGenerationEngine(respond: (_) => 'x'),
      pushed: true,
    );
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('Leave without saving?'), findsNothing);
    expect(find.byType(ConferenceWritingScreen), findsNothing);
  });

  testWidgets('P3-03 unsaved edits are kept when the saved draft has gone, '
      'and leaving still asks (Codex review round 17)', (tester) async {
    store.drafts[WritingKind.briefing] = saved(WritingKind.briefing, 'Old');
    store.drafts[WritingKind.outline] = saved(WritingKind.outline, 'Outline');
    await pump(
      tester,
      engine: FakeTextGenerationEngine(respond: (_) => 'x'),
      pushed: true,
    );
    await tester.enterText(find.byKey(const Key('writing-text')), 'Mine');
    await tester.pump();
    await tester.tap(find.byKey(const Key('writing-kind-outline')));
    await tester.pumpAndSettle();
    store.drafts.remove(WritingKind.briefing);
    await tester.tap(find.byKey(const Key('writing-kind-briefing')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('writing-draft-gone')), findsOneWidget);
    // Writing a new draft would discard them: the screen says so (round 18).
    expect(
      find.text('Writing replaces your unsaved changes to the old draft.'),
      findsOneWidget,
    );
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('Leave without saving?'), findsOneWidget);
    await tester.tap(find.byKey(const Key('writing-leave-stay')));
    await tester.pumpAndSettle();
    // The draft comes back: so do the edits.
    store.drafts[WritingKind.briefing] = saved(WritingKind.briefing, 'Old');
    await tester.tap(find.byKey(const Key('writing-kind-outline')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('writing-kind-briefing')));
    await tester.pumpAndSettle();
    expect(find.text('Mine'), findsOneWidget);
  });

  testWidgets('P3-03 a cleared draft stays unsaved across switching, and '
      'leaving still asks (Codex review round 22)', (tester) async {
    store.drafts[WritingKind.briefing] = saved(WritingKind.briefing, 'Old');
    store.drafts[WritingKind.outline] = saved(WritingKind.outline, 'Outline');
    await pump(
      tester,
      engine: FakeTextGenerationEngine(respond: (_) => 'x'),
      pushed: true,
    );
    await tester.enterText(find.byKey(const Key('writing-text')), '');
    await tester.pump();
    await tester.tap(find.byKey(const Key('writing-kind-outline')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('writing-kind-briefing')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('writing-kind-outline')));
    await tester.pumpAndSettle();
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('Leave without saving?'), findsOneWidget);
  });

  testWidgets('P3-03 quick switching keeps unsaved edits: only the newest '
      'draft lookup fills the editor (Codex review round 3)', (tester) async {
    store.drafts[WritingKind.briefing] = saved(WritingKind.briefing, 'Old');
    store.drafts[WritingKind.outline] = saved(WritingKind.outline, 'Outline');
    await pump(tester, engine: FakeTextGenerationEngine(respond: (_) => 'x'));
    await tester.enterText(find.byKey(const Key('writing-text')), 'Mine');
    await tester.pump();
    store.loadGate = Completer<void>();
    for (final key in ['outline', 'briefing', 'outline', 'briefing']) {
      await tester.tap(find.byKey(Key('writing-kind-$key')));
      await tester.pump();
    }
    store.loadGate!.complete();
    await tester.pumpAndSettle();
    expect(find.text('Mine'), findsOneWidget);
  });

  testWidgets('P3-03 Write waits until the saved draft has been looked up '
      '(Codex review round 3)', (tester) async {
    store.drafts[WritingKind.briefing] = saved(WritingKind.briefing, 'Old');
    store.loadGate = Completer<void>();
    await pump(tester, engine: FakeTextGenerationEngine(respond: (_) => 'x'));
    expect(
      tester
          .widget<ButtonStyleButton>(find.byKey(const Key('writing-create')))
          .onPressed,
      isNull,
    );
    store.loadGate!.complete();
    await tester.pumpAndSettle();
    expect(find.text('Write again'), findsOneWidget);
    expect(
      tester
          .widget<ButtonStyleButton>(find.byKey(const Key('writing-create')))
          .onPressed,
      isNotNull,
    );
  });

  testWidgets('P3-03 the old draft cannot be edited or saved while a new '
      'one is written, and Stop is hidden while it is saved (Codex review '
      'round 2)', (tester) async {
    store.drafts[WritingKind.briefing] = saved(WritingKind.briefing, 'Old');
    final engine = FakeTextGenerationEngine(respond: (_) => 'New')
      ..gate = Completer<void>();
    await pump(tester, engine: engine);
    await tester.tap(find.byKey(const Key('writing-create')));
    await tester.pump();
    await tester.pump();
    expect(
      tester.widget<TextField>(find.byKey(const Key('writing-text'))).enabled,
      isFalse,
    );
    expect(enabled(tester, 'writing-save'), isFalse);
    expect(enabled(tester, 'writing-copy'), isFalse);

    store.saveGate = Completer<void>();
    engine.gate!.complete();
    await tester.pump();
    await tester.pump();
    expect(find.byKey(const Key('writing-progress')), findsOneWidget);
    expect(find.byKey(const Key('writing-stop')), findsNothing);
    store.saveGate!.complete();
    await tester.pumpAndSettle();
    expect(store.drafts[WritingKind.briefing]!.text, 'New');
    expect(find.text('New'), findsOneWidget);
  });

  testWidgets('P3-03 a loading failure offers Try again instead of a '
      'spinner forever (Codex review round 2)', (tester) async {
    var calls = 0;
    await pump(
      tester,
      engine: FakeTextGenerationEngine(respond: (_) => 'x'),
      loadMaterial: (_) async {
        if (calls++ == 0) throw const FileSystemException('busy');
        return material();
      },
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('writing-load-failed')), findsOneWidget);
    await tester.tap(find.byKey(const Key('writing-retry')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('writing-sources')), findsOneWidget);
  });

  testWidgets('P3-03 FR-TRN-03 no writing while a recording runs', (
    tester,
  ) async {
    final engine = FakeTextGenerationEngine(respond: (_) => 'x');
    await pump(tester, engine: engine, recording: true);
    await tester.tap(find.byKey(const Key('writing-create')));
    await tester.pumpAndSettle();
    expect(text(tester, 'writing-error'), contains('A recording is running'));
    expect(engine.requests, isEmpty);
  });

  testWidgets('P3-03 without the AI model it says where to get it', (
    tester,
  ) async {
    await pump(tester);
    expect(
      text(tester, 'writing-unavailable'),
      'Download the AI model in Settings > Optional AI',
    );
    expect(find.byKey(const Key('writing-create')), findsNothing);
  });

  testWidgets('P3-03 with no summaries there is nothing to write from', (
    tester,
  ) async {
    await pump(
      tester,
      engine: FakeTextGenerationEngine(respond: (_) => 'x'),
      given: material(sources: 0, without: 3, private: 0),
    );
    expect(
      text(tester, 'writing-sources'),
      'No session in this conference has a summary yet.',
    );
    expect(find.byKey(const Key('writing-create')), findsNothing);
  });

  testWidgets('P3-03 an answer arriving while the screen closes is not '
      'saved (Codex review round 9)', (tester) async {
    final engine = FakeTextGenerationEngine(respond: (_) => 'New');
    final gate = Completer<void>();
    engine.gate = gate;
    await pump(tester, engine: engine, pushed: true);
    await tester.tap(find.byKey(const Key('writing-create')));
    await tester.pump();
    await tester.pump();
    expect(find.byKey(const Key('writing-progress')), findsOneWidget);
    await tester.pageBack();
    await tester.pump();
    // The route is still animating out when the model answers.
    if (!gate.isCompleted) gate.complete();
    await tester.pumpAndSettle();
    expect(find.byType(ConferenceWritingScreen), findsNothing);
    expect(store.drafts, isEmpty);
  });

  testWidgets('P3-03 a failed model check keeps saved drafts open and only '
      'turns writing off (Codex review round 9)', (tester) async {
    store.drafts[WritingKind.briefing] = saved(WritingKind.briefing, 'Old');
    await pump(
      tester,
      engine: FakeTextGenerationEngine(respond: (_) => 'x'),
      modelCheckFails: true,
    );
    expect(find.byKey(const Key('writing-load-failed')), findsNothing);
    expect(find.text('Old'), findsWidgets);
    expect(find.byKey(const Key('writing-create')), findsNothing);
    expect(find.textContaining('could not be checked'), findsOneWidget);
  });

  testWidgets('P3-03 an unreadable draft is reported even when writing is '
      'off (Codex review round 11)', (tester) async {
    store.failLoad.add(WritingKind.briefing);
    await pump(tester);
    expect(find.byKey(const Key('writing-unavailable')), findsOneWidget);
    expect(find.byKey(const Key('writing-unreadable')), findsOneWidget);
    expect(find.textContaining('Writing a new one'), findsNothing);
  });

  testWidgets('P3-03 Stop keeps the old draft and saves nothing', (
    tester,
  ) async {
    final engine = FakeTextGenerationEngine(respond: (_) => 'New')
      ..gate = Completer<void>();
    await pump(tester, engine: engine);
    await tester.tap(find.byKey(const Key('writing-create')));
    await tester.pump();
    await tester.pump();
    expect(find.byKey(const Key('writing-progress')), findsOneWidget);
    await tester.tap(find.byKey(const Key('writing-stop')));
    await tester.pumpAndSettle();
    expect(store.drafts, isEmpty);
    expect(find.byKey(const Key('writing-progress')), findsNothing);
  });

  test('P3-03 material: private sessions only go to the briefing, sessions '
      'without a summary are counted, priority goals come first', () async {
    final activities = ActivityRepository(db);
    final typeId = (await activities.types())
        .firstWhere((t) => t.key == 'session')
        .id;
    final speaker = await conferences.create(
      name: 'Samlytics Conference 2026',
      timezone: 'Europe/London',
      roleType: RoleType.speaker,
    );
    conferenceId = speaker.id;
    final open = await activities.create(
      conferenceId: conferenceId,
      typeId: typeId,
    );
    final private = await activities.create(
      conferenceId: conferenceId,
      typeId: typeId,
      isPrivate: true,
    );
    await activities.create(conferenceId: conferenceId, typeId: typeId);
    await conferences.addGoal(conferenceId, 'Extra goal');
    await conferences.addGoal(conferenceId, 'Top goal', priority: 1);
    final temp = await Directory.systemTemp.createTemp('attenlume_wm_');
    addTearDown(() => temp.delete(recursive: true));
    final summaries = SummaryStore(temp);
    await summaries.save(await freshSummary(open));
    await summaries.save(await freshSummary(private));

    final container = ProviderContainer(
      overrides: [
        conferenceRepositoryProvider.overrideWithValue(conferences),
        activityRepositoryProvider.overrideWithValue(activities),
        summaryStoreProvider.overrideWithValue(() async => summaries),
        mediaAssetRepositoryProvider.overrideWithValue(
          MediaAssetRepository(db),
        ),
        cutRangeRepositoryProvider.overrideWithValue(CutRangeRepository(db)),
        summaryTranscriptIndexProvider.overrideWithValue(
          (_) =>
              (_) async => const [],
        ),
      ],
    );
    addTearDown(container.dispose);
    final m = (await container.read(writingMaterialProvider)(conferenceId))!;
    expect(m.sources.map((s) => s.activityId), [open.id]);
    expect(m.privateLeftOut, 1);
    // Only the briefing uses the private session, in conference order.
    expect(m.sourcesFor(WritingKind.linkedin).map((s) => s.activityId), [
      open.id,
    ]);
    expect(m.sourcesFor(WritingKind.briefing).map((s) => s.activityId), [
      open.id,
      private.id,
    ]);
    expect(m.sourcesFor(WritingKind.briefing).last.isPrivate, isTrue);
    expect(m.privateIds, {private.id});
    expect(m.allowedIdsFor(WritingKind.briefing), contains(private.id));
    expect(m.allowedIdsFor(WritingKind.blog), isNot(contains(private.id)));
    expect(m.privateNoteIds, isEmpty);
    // Public sessions with or without a summary; never the private one.
    expect(m.publicIds, hasLength(2));
    expect(m.publicIds, contains(open.id));
    expect(m.publicIds, isNot(contains(private.id)));
    expect(m.withoutSummary, 1);
    expect(m.context.goals, ['Top goal', 'Extra goal']);
    expect(m.context.role, 'Speaker');
    expect(m.context.conferenceName, 'Samlytics Conference 2026');
  });

  test('P3-03 material: a public session whose summary held private '
      'thoughts, or may have, goes to the briefing only (Codex review round '
      '29)', () async {
    final activities = ActivityRepository(db);
    final typeId = (await activities.types())
        .firstWhere((t) => t.key == 'session')
        .id;
    final clean = await activities.create(
      conferenceId: conferenceId,
      typeId: typeId,
    );
    final thoughts = await activities.create(
      conferenceId: conferenceId,
      typeId: typeId,
    );
    final old = await activities.create(
      conferenceId: conferenceId,
      typeId: typeId,
    );
    final temp = await Directory.systemTemp.createTemp('attenlume_wm_');
    addTearDown(() => temp.delete(recursive: true));
    final summaries = SummaryStore(temp);
    await summaries.save(await freshSummary(clean));
    await summaries.save(await freshSummary(thoughts, hasPrivateNotes: true));
    // An older summary of a session holding private notes stays private;
    // one whose session holds none is cleared (round 60, tested apart).
    await activities.update(
      old.id,
      ActivitiesCompanion(
        notesMd: Value(formatQuickThought('My view.', isPrivate: true)),
      ),
    );
    await summaries.save(
      await freshSummary(
        (await activities.get(old.id))!,
        hasPrivateNotes: null,
      ),
    );

    final container = ProviderContainer(
      overrides: [
        conferenceRepositoryProvider.overrideWithValue(conferences),
        activityRepositoryProvider.overrideWithValue(activities),
        summaryStoreProvider.overrideWithValue(() async => summaries),
        mediaAssetRepositoryProvider.overrideWithValue(
          MediaAssetRepository(db),
        ),
        cutRangeRepositoryProvider.overrideWithValue(CutRangeRepository(db)),
        summaryTranscriptIndexProvider.overrideWithValue(
          (_) =>
              (_) async => const [],
        ),
      ],
    );
    addTearDown(container.dispose);
    final m = (await container.read(writingMaterialProvider)(conferenceId))!;
    expect(m.sourcesFor(WritingKind.linkedin).map((s) => s.activityId), [
      clean.id,
    ]);
    expect(m.sourcesFor(WritingKind.briefing).map((s) => s.activityId), [
      clean.id,
      thoughts.id,
      old.id,
    ]);
    expect(m.privateNoteIds, {thoughts.id, old.id});
    expect(m.allowedIdsFor(WritingKind.outline), {clean.id});
    expect(m.privateLeftOut, 0);
  });
}
