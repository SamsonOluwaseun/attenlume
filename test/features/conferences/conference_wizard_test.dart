import 'dart:async';

import 'package:attenlume/app/theme/app_theme.dart';
import 'package:attenlume/data/local_database/app_database.dart';
import 'package:attenlume/data/local_database/database_provider.dart';
import 'package:attenlume/data/repositories/activity_repository.dart';
import 'package:attenlume/data/repositories/conference_repository.dart';
import 'package:attenlume/data/repositories/repository_providers.dart';
import 'package:attenlume/domain/models/conference.dart';
import 'package:attenlume/domain/models/enums.dart';
import 'package:attenlume/domain/services/device_timezone.dart';
import 'package:attenlume/domain/services/recording_service.dart';
import 'package:attenlume/domain/services/recording_state.dart';
import 'package:attenlume/features/capture/recording_providers.dart';
import 'package:attenlume/features/conferences/conference_delete_dialog.dart';
import 'package:attenlume/features/conferences/conference_home_screen.dart';
import 'package:attenlume/features/conferences/conference_wizard_screen.dart';
import 'package:attenlume/features/storage_manager/storage_manager_providers.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';

class _FakeDeviceTimezoneService extends DeviceTimezoneService {
  const _FakeDeviceTimezoneService();

  @override
  Future<String> detectTimezone() async => 'Europe/London';

  @override
  List<String> getAvailableTimezones() => const [
    'America/New_York',
    'Europe/London',
    'UTC',
  ];
}

class _FailingDeleteRepository extends ConferenceRepository {
  _FailingDeleteRepository(super.db);

  bool fail = true;

  @override
  Future<void> delete(String id) async {
    if (fail) throw StateError('disk full');
    return super.delete(id);
  }
}

class _FakeCleanup extends ActivityTextCleanup {
  _FakeCleanup({this.onRemove})
    : super(() async => throw StateError('No real folder in tests'));

  final Future<Set<String>> Function(List<String> ids)? onRemove;
  final removed = <String>[];
  final allowed = <String>[];

  @override
  Future<Set<String>> remove(List<String> activityIds) async {
    removed.addAll(activityIds);
    return onRemove == null ? <String>{} : onRemove!(activityIds);
  }

  @override
  Future<void> allowSaves(List<String> activityIds) async =>
      allowed.addAll(activityIds);
}

class _UnreadableRepository extends ConferenceRepository {
  _UnreadableRepository(super.db);

  @override
  Future<ConferenceDeletionSummary> deletionSummary(String id) async =>
      throw StateError('database locked');
}

class _BusyRecorder implements RecordingService {
  _BusyRecorder(this.activityId, {this.busy = true});

  final String activityId;
  bool busy;

  @override
  RecordingStatus get status => busy
      ? RecordingStatus(state: RecordingState.recording, activityId: activityId)
      : RecordingStatus.idle;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late AppDatabase db;
  late ConferenceRepository repo;

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    repo = ConferenceRepository(db);
  });

  tearDown(() async {
    await db.close();
  });

  Widget createSubject({String? conferenceId}) {
    return ProviderScope(
      overrides: [
        appDatabaseProvider.overrideWithValue(db),
        deviceTimezoneServiceProvider.overrideWithValue(
          const _FakeDeviceTimezoneService(),
        ),
      ],
      child: MaterialApp(
        theme: AppTheme.light(),
        home: ConferenceWizardScreen(conferenceId: conferenceId),
      ),
    );
  }

  testWidgets(
    'FR-CONF-02 to 07 full wizard sets up conference with details, role, goals, outputs and profile',
    (tester) async {
      await tester.pumpWidget(createSubject());
      await tester.pumpAndSettle();

      // FR-CONF-02 details
      await tester.enterText(
        find.byKey(const Key('conference-name-input')),
        'Samlytics Conference 2026',
      );
      await tester.enterText(
        find.byKey(const Key('conference-venue-input')),
        'ExCeL London',
      );
      await tester.enterText(
        find.byKey(const Key('conference-description-input')),
        'Annual Samlytics data and AI conference',
      );

      // FR-CONF-03 role
      final speakerChip = find.byKey(const Key('role-chip-speaker'));
      await tester.ensureVisible(speakerChip);
      await tester.pumpAndSettle();
      await tester.tap(speakerChip);

      final roleInput = find.byKey(const Key('role-text-input'));
      await tester.ensureVisible(roleInput);
      await tester.pumpAndSettle();
      await tester.enterText(roleInput, 'Senior enterprise data architect');

      // FR-CONF-04 goals: tap example chip to populate priority goal 1
      final exampleChip = find.widgetWithText(
        ActionChip,
        'Where could enterprise data architecture improve reproducibility?',
      );
      expect(exampleChip, findsOneWidget);
      await tester.ensureVisible(exampleChip);
      await tester.pumpAndSettle();
      await tester.tap(exampleChip);

      // Enter priority goal 2
      final goal2Input = find.byKey(const Key('priority-goal-input-1'));
      await tester.ensureVisible(goal2Input);
      await tester.pumpAndSettle();
      await tester.enterText(
        goal2Input,
        'How is AI applied in public health response?',
      );

      // Add optional goal
      final addGoalBtn = find.byKey(const Key('add-goal-button'));
      await tester.ensureVisible(addGoalBtn);
      await tester.pumpAndSettle();
      await tester.tap(addGoalBtn);
      await tester.pumpAndSettle();

      final optGoalInput = find.byKey(const Key('optional-goal-input-0'));
      await tester.ensureVisible(optGoalInput);
      await tester.pumpAndSettle();
      await tester.enterText(
        optGoalInput,
        'Connect with reproducible data colleagues',
      );

      // FR-CONF-05 outputs
      final briefingChip = find.byKey(const Key('output-chip-briefing'));
      await tester.ensureVisible(briefingChip);
      await tester.pumpAndSettle();
      await tester.tap(briefingChip);

      final presentationChip = find.byKey(
        const Key('output-chip-presentation'),
      );
      await tester.ensureVisible(presentationChip);
      await tester.pumpAndSettle();
      await tester.tap(presentationChip);

      final blogChip = find.byKey(const Key('output-chip-blog'));
      await tester.ensureVisible(blogChip);
      await tester.pumpAndSettle();
      await tester.tap(blogChip);

      // FR-CONF-07 recording profile: pick Enhanced
      final enhancedTile = find.byKey(const Key('profile-tile-enhanced'));
      await tester.ensureVisible(enhancedTile);
      await tester.pumpAndSettle();
      await tester.tap(enhancedTile);

      // FR-CONF-06 policy notice & acknowledgement
      expect(
        find.text(
          'Some events and speakers do not allow recording. Record only when permitted.',
        ),
        findsOneWidget,
      );
      final policyCheckbox = find.byKey(
        const Key('policy-acknowledge-checkbox'),
      );
      await tester.ensureVisible(policyCheckbox);
      await tester.pumpAndSettle();
      await tester.tap(policyCheckbox);

      // Save
      await tester.drag(
        find.byType(SingleChildScrollView),
        const Offset(0, -1000),
      );
      await tester.pumpAndSettle();

      final saveBtn = find.byKey(const Key('save-conference-button'));
      await tester.tap(saveBtn);

      // Advance frames
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }

      // Land on ConferenceHomeScreen
      expect(find.byType(ConferenceHomeScreen), findsOneWidget);
      expect(find.text('Samlytics Conference 2026'), findsWidgets);

      // Verify database
      final conferences = await repo.getRecent();
      expect(conferences.length, equals(1));
      final conf = conferences.first;

      expect(conf.name, 'Samlytics Conference 2026');
      expect(conf.venue, 'ExCeL London');
      expect(conf.description, 'Annual Samlytics data and AI conference');
      expect(conf.roleType, RoleType.speaker);
      expect(conf.roleText, 'Senior enterprise data architect');
      expect(conf.defaultRecordingProfile, RecordingProfile.enhanced);
      expect(conf.policyAcknowledgedAt, isNotNull);
      expect(
        conf.requestedOutputs,
        unorderedEquals([
          RequestedOutput.briefing,
          RequestedOutput.presentation,
          RequestedOutput.blog,
        ]),
      );

      // Verify goals in DB
      final goals = await repo.goalsFor(conf.id);
      expect(goals.length, equals(3));
      expect(goals[0].priority, equals(1));
      expect(
        goals[0].goalText,
        'Where could enterprise data architecture improve reproducibility?',
      );
      expect(goals[1].priority, equals(2));
      expect(goals[1].goalText, 'How is AI applied in public health response?');
      expect(goals[2].priority, isNull);
      expect(goals[2].goalText, 'Connect with reproducible data colleagues');
    },
  );

  testWidgets(
    'FR-CONF-08 edit existing conference updates fields and syncs goals',
    (tester) async {
      tester.view.physicalSize = const Size(800, 1800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      // Create initial conference in DB
      final initial = await repo.create(
        name: 'Initial Conference',
        timezone: 'Europe/London',
        defaultRecordingProfile: RecordingProfile.balanced,
      );
      await repo.addGoal(initial.id, 'Initial goal', priority: 1);

      await tester.pumpWidget(createSubject(conferenceId: initial.id));
      await tester.pumpAndSettle();

      // Verify prefilled
      expect(find.text('Edit conference'), findsOneWidget);
      expect(find.text('Initial Conference'), findsOneWidget);
      expect(find.text('Initial goal'), findsOneWidget);

      // Edit name
      await tester.enterText(
        find.byKey(const Key('conference-name-input')),
        'Updated Conference Name',
      );

      // Update goal
      await tester.enterText(
        find.byKey(const Key('priority-goal-input-0')),
        'Updated goal text',
      );

      // Save
      await tester.drag(
        find.byType(SingleChildScrollView),
        const Offset(0, -1000),
      );
      await tester.pumpAndSettle();

      final saveBtn = find.byKey(const Key('save-conference-button'));
      await tester.tap(saveBtn);

      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }

      // Verify DB update
      final updated = await repo.get(initial.id);
      expect(updated!.name, 'Updated Conference Name');

      final updatedGoals = await repo.goalsFor(initial.id);
      expect(updatedGoals.single.goalText, 'Updated goal text');
    },
  );

  testWidgets('FR-CONF-08 archive and unarchive conference from wizard', (
    tester,
  ) async {
    final initial = await repo.create(
      name: 'Conference To Archive',
      timezone: 'Europe/London',
    );

    await tester.pumpWidget(createSubject(conferenceId: initial.id));
    await tester.pumpAndSettle();

    // Tap archive icon in AppBar
    final archiveButton = find.byTooltip('Archive conference');
    expect(archiveButton, findsOneWidget);
    await tester.tap(archiveButton);
    await tester.pumpAndSettle();

    // Confirmation dialog
    expect(find.text('Archive Conference To Archive?'), findsOneWidget);
    await tester.tap(find.text('Archive conference'));

    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    final conf = await repo.get(initial.id);
    expect(conf!.isArchived, isTrue);
  });

  testWidgets(
    'FR-CONF-08 delete conference shows confirmation dialog with deletion summary',
    (tester) async {
      final initial = await repo.create(
        name: 'Conference To Delete',
        timezone: 'Europe/London',
      );
      final acts = ActivityRepository(db);
      final session = await acts.create(
        conferenceId: initial.id,
        typeId: (await acts.types()).first.id,
      );
      final cleanup = _FakeCleanup();

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appDatabaseProvider.overrideWithValue(db),
            activityTextCleanupProvider.overrideWithValue(cleanup),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: Builder(
              builder: (context) => ElevatedButton(
                onPressed: () =>
                    ConferenceDeleteDialog.show(context, conference: initial),
                child: const Text('Open Delete Dialog'),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Open Delete Dialog'));
      await tester.pumpAndSettle();

      // Verify deletion summary contents
      expect(find.text('Delete Conference To Delete?'), findsOneWidget);
      expect(find.text('Activities'), findsOneWidget);
      expect(find.text('Recording segments'), findsOneWidget);
      expect(find.text('Photos'), findsOneWidget);
      expect(find.text('Bookmarks'), findsOneWidget);

      // Confirm deletion
      await tester.tap(find.text('Delete conference'));
      await tester.pumpAndSettle();

      final conf = await repo.get(initial.id);
      expect(conf, isNull);
      // P1-61: its sessions' transcripts and summaries are removed too.
      expect(cleanup.removed, [session.id]);
    },
  );

  testWidgets('P1-61 FR-CONF-08 the delete dialog says text goes too and '
      'cannot be cancelled while deleting (Codex round 3)', (tester) async {
    final initial = await repo.create(
      name: 'Samlytics Conference 2026',
      timezone: 'Europe/London',
    );
    final acts = ActivityRepository(db);
    await acts.create(
      conferenceId: initial.id,
      typeId: (await acts.types()).first.id,
    );
    final gate = Completer<void>();
    bool? result;

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appDatabaseProvider.overrideWithValue(db),
          activityTextCleanupProvider.overrideWithValue(
            _FakeCleanup(onRemove: (_) => gate.future.then((_) => {})),
          ),
        ],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: Builder(
            builder: (context) => ElevatedButton(
              onPressed: () async => result = await ConferenceDeleteDialog.show(
                context,
                conference: initial,
              ),
              child: const Text('Open Delete Dialog'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open Delete Dialog'));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('conference-delete-text-note')),
      findsOneWidget,
    );

    await tester.tap(find.text('Delete conference'));
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    // Deleting: Cancel is off and Back does not close the dialog.
    final cancel = tester.widget<TextButton>(
      find.widgetWithText(TextButton, 'Cancel'),
    );
    expect(cancel.onPressed, isNull);
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(find.text('Delete conference'), findsOneWidget);

    gate.complete();
    await tester.pumpAndSettle();
    expect(find.text('Delete conference'), findsNothing);
    expect(result, isTrue);
  });

  Future<void> openDialog(
    WidgetTester tester,
    List<Override> overrides,
    Future<void> Function(BuildContext) open,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [appDatabaseProvider.overrideWithValue(db), ...overrides],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: Builder(
            builder: (context) => ElevatedButton(
              onPressed: () => open(context),
              child: const Text('Open Delete Dialog'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open Delete Dialog'));
    await tester.pumpAndSettle();
  }

  testWidgets('P1-61 FR-CONF-08 a failed delete gives the controls back and '
      'can be retried (Codex round 4)', (tester) async {
    final initial = await repo.create(
      name: 'Samlytics Conference 2026',
      timezone: 'Europe/London',
    );
    final acts = ActivityRepository(db);
    final session = await acts.create(
      conferenceId: initial.id,
      typeId: (await acts.types()).first.id,
    );
    final failing = _FailingDeleteRepository(db);
    final cleanup = _FakeCleanup();
    bool? result;
    await openDialog(
      tester,
      [
        conferenceRepositoryProvider.overrideWithValue(failing),
        activityTextCleanupProvider.overrideWithValue(cleanup),
      ],
      (context) async {
        result = await ConferenceDeleteDialog.show(
          context,
          conference: initial,
        );
      },
    );

    await tester.tap(find.text('Delete conference'));
    await tester.pumpAndSettle();
    // ADR-086: the text went first, and the message says so.
    expect(
      tester
          .widget<Text>(find.byKey(const Key('conference-delete-error')))
          .data,
      contains(
        'transcripts and AI summaries of 1 activity were already removed',
      ),
    );
    expect(
      tester
          .widget<TextButton>(find.widgetWithText(TextButton, 'Cancel'))
          .onPressed,
      isNotNull,
    );
    expect(await repo.get(initial.id), isNotNull);
    // Its sessions may save text again.
    expect(cleanup.removed, [session.id]);
    expect(cleanup.allowed, [session.id]);

    failing.fail = false;
    await tester.tap(find.text('Delete conference'));
    await tester.pumpAndSettle();
    expect(find.text('Delete conference'), findsNothing);
    expect(result, isTrue);
    expect(await repo.get(initial.id), isNull);
  });

  testWidgets('P1-61 FR-CONF-08 text is removed before the records; if it '
      'cannot be, the conference is kept and can be deleted again '
      '(Codex rounds 4, 9 and 11)', (tester) async {
    final initial = await repo.create(
      name: 'Samlytics Conference 2026',
      timezone: 'Europe/London',
    );
    final acts = ActivityRepository(db);
    final typeId = (await acts.types()).first.id;
    final a = await acts.create(conferenceId: initial.id, typeId: typeId);
    final b = await acts.create(conferenceId: initial.id, typeId: typeId);
    var failing = true;
    final recordsWhenRemoving = <bool>[];
    final cleanup = _FakeCleanup(
      onRemove: (ids) async {
        recordsWhenRemoving.add(await repo.get(initial.id) != null);
        return failing ? ids.toSet() : <String>{};
      },
    );
    bool? result;
    await openDialog(
      tester,
      [activityTextCleanupProvider.overrideWithValue(cleanup)],
      (context) async {
        result = await ConferenceDeleteDialog.show(
          context,
          conference: initial,
        );
      },
    );

    await tester.tap(find.text('Delete conference'));
    await tester.pumpAndSettle();
    expect(await repo.get(initial.id), isNotNull);
    final error = find.byKey(const Key('conference-delete-error'));
    expect(tester.widget<Text>(error).data, contains('2 activities'));
    expect(cleanup.allowed, unorderedEquals([a.id, b.id]));
    expect(
      tester
          .widget<TextButton>(find.widgetWithText(TextButton, 'Cancel'))
          .onPressed,
      isNotNull,
    );

    failing = false;
    await tester.tap(find.text('Delete conference'));
    await tester.pumpAndSettle();
    expect(await repo.get(initial.id), isNull);
    expect(result, isTrue);
    // Both times the records were still there while the text was removed.
    expect(recordsWhenRemoving, [true, true]);
  });

  testWidgets('P1-61 FR-CONF-08 a screen opened during the delete stays open '
      'and the dialog still reports the deletion (Codex round 7)', (
    tester,
  ) async {
    final initial = await repo.create(
      name: 'Samlytics Conference 2026',
      timezone: 'Europe/London',
    );
    final acts = ActivityRepository(db);
    await acts.create(
      conferenceId: initial.id,
      typeId: (await acts.types()).first.id,
    );
    final gate = Completer<void>();
    bool? result;
    await openDialog(
      tester,
      [
        activityTextCleanupProvider.overrideWithValue(
          _FakeCleanup(onRemove: (_) => gate.future.then((_) => {})),
        ),
      ],
      (context) async {
        result = await ConferenceDeleteDialog.show(
          context,
          conference: initial,
        );
      },
    );

    await tester.tap(find.text('Delete conference'));
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    // A shortcut opens the recorder while the text is being removed.
    tester
        .state<NavigatorState>(find.byType(Navigator))
        .push(
          MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('Recorder')),
          ),
        );
    await tester.pumpAndSettle();

    gate.complete();
    await tester.pumpAndSettle();
    expect(find.text('Recorder'), findsOneWidget);
    expect(find.text('Delete conference', skipOffstage: false), findsNothing);
    expect(result, isTrue);
  });

  testWidgets('P1-61 FR-CONF-08 deleting from the edit screen leaves a screen '
      'opened meanwhile open (Codex round 8)', (tester) async {
    final initial = await repo.create(
      name: 'Samlytics Conference 2026',
      timezone: 'Europe/London',
    );
    final acts = ActivityRepository(db);
    await acts.create(
      conferenceId: initial.id,
      typeId: (await acts.types()).first.id,
    );
    final gate = Completer<void>();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appDatabaseProvider.overrideWithValue(db),
          deviceTimezoneServiceProvider.overrideWithValue(
            const _FakeDeviceTimezoneService(),
          ),
          activityTextCleanupProvider.overrideWithValue(
            _FakeCleanup(onRemove: (_) => gate.future.then((_) => {})),
          ),
        ],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: Builder(
            builder: (context) => ElevatedButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) =>
                      ConferenceHomeScreen(conferenceId: initial.id),
                ),
              ),
              child: const Text('Open conference'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open conference'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Edit conference'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Delete conference'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete conference'));
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    // A shortcut opens the recorder while the text is being removed.
    tester
        .state<NavigatorState>(find.byType(Navigator))
        .push(
          MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('Recorder')),
          ),
        );
    await tester.pumpAndSettle();

    gate.complete();
    await tester.pumpAndSettle();
    expect(find.text('Recorder'), findsOneWidget);
    expect(
      find.byType(ConferenceWizardScreen, skipOffstage: false),
      findsNothing,
    );
    expect(
      find.byType(ConferenceHomeScreen, skipOffstage: false),
      findsNothing,
    );
    expect(find.text('Open conference', skipOffstage: false), findsOneWidget);
  });

  testWidgets('P1-61 FR-CONF-08 an activity added during the delete is not '
      'deleted unseen: the counts refresh and Delete is pressed again '
      '(Codex rounds 13 and 17)', (tester) async {
    final initial = await repo.create(
      name: 'Samlytics Conference 2026',
      timezone: 'Europe/London',
    );
    final acts = ActivityRepository(db);
    final typeId = (await acts.types()).first.id;
    final first = await acts.create(conferenceId: initial.id, typeId: typeId);
    String? added;
    final cleanup = _FakeCleanup(
      onRemove: (ids) async {
        // A shortcut starts a recording in this conference meanwhile.
        added ??= (await acts.create(
          conferenceId: initial.id,
          typeId: typeId,
        )).id;
        return <String>{};
      },
    );
    bool? result;
    await openDialog(
      tester,
      [activityTextCleanupProvider.overrideWithValue(cleanup)],
      (context) async {
        result = await ConferenceDeleteDialog.show(
          context,
          conference: initial,
        );
      },
    );
    expect(find.text('1'), findsOneWidget); // Activities count

    await tester.tap(find.text('Delete conference'));
    await tester.pumpAndSettle();
    expect(await repo.get(initial.id), isNotNull);
    expect(
      tester
          .widget<Text>(find.byKey(const Key('conference-delete-error')))
          .data,
      contains('press Delete again'),
    );
    expect(find.text('2'), findsOneWidget); // refreshed count
    expect(result, isNull);

    await tester.tap(find.text('Delete conference'));
    await tester.pumpAndSettle();
    expect(result, isTrue);
    expect(cleanup.removed, [first.id, first.id, added]);
    expect(await repo.get(initial.id), isNull);
  });

  testWidgets('P1-61 FR-CONF-08 an activity added while the dialog is open is '
      'not deleted unseen (Codex round 17)', (tester) async {
    final initial = await repo.create(
      name: 'Samlytics Conference 2026',
      timezone: 'Europe/London',
    );
    final acts = ActivityRepository(db);
    final typeId = (await acts.types()).first.id;
    await acts.create(conferenceId: initial.id, typeId: typeId);
    final cleanup = _FakeCleanup();
    await openDialog(tester, [
      activityTextCleanupProvider.overrideWithValue(cleanup),
    ], (context) => ConferenceDeleteDialog.show(context, conference: initial));
    await acts.create(conferenceId: initial.id, typeId: typeId);

    await tester.tap(find.text('Delete conference'));
    await tester.pumpAndSettle();
    expect(cleanup.removed, isEmpty);
    expect(await repo.get(initial.id), isNotNull);
    expect(find.text('2'), findsOneWidget);
  });

  testWidgets('P1-61 FR-CONF-08 a conference with a recording running is not '
      'deleted (Codex round 13)', (tester) async {
    final initial = await repo.create(
      name: 'Samlytics Conference 2026',
      timezone: 'Europe/London',
    );
    final acts = ActivityRepository(db);
    final session = await acts.create(
      conferenceId: initial.id,
      typeId: (await acts.types()).first.id,
    );
    final cleanup = _FakeCleanup();
    await openDialog(tester, [
      activityTextCleanupProvider.overrideWithValue(cleanup),
      recordingServiceProvider.overrideWithValue(_BusyRecorder(session.id)),
    ], (context) => ConferenceDeleteDialog.show(context, conference: initial));

    await tester.tap(find.text('Delete conference'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<Text>(find.byKey(const Key('conference-delete-error')))
          .data,
      contains('still running'),
    );
    expect(cleanup.removed, isEmpty);
    expect(await repo.get(initial.id), isNotNull);
  });

  testWidgets('P1-61 FR-CONF-08 a recording started while the text is removed '
      'stops the delete (Codex round 14)', (tester) async {
    final initial = await repo.create(
      name: 'Samlytics Conference 2026',
      timezone: 'Europe/London',
    );
    final acts = ActivityRepository(db);
    final session = await acts.create(
      conferenceId: initial.id,
      typeId: (await acts.types()).first.id,
    );
    final recorder = _BusyRecorder(session.id, busy: false);
    final cleanup = _FakeCleanup(
      onRemove: (ids) async {
        recorder.busy = true; // a shortcut starts this session meanwhile
        return <String>{};
      },
    );
    await openDialog(tester, [
      activityTextCleanupProvider.overrideWithValue(cleanup),
      recordingServiceProvider.overrideWithValue(recorder),
    ], (context) => ConferenceDeleteDialog.show(context, conference: initial));

    await tester.tap(find.text('Delete conference'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<Text>(find.byKey(const Key('conference-delete-error')))
          .data,
      contains('still running'),
    );
    expect(await repo.get(initial.id), isNotNull);
    expect(cleanup.allowed, [session.id]);
  });

  testWidgets('P1-61 FR-CONF-08 if the counts cannot be read, Delete stays '
      'off and nothing is thrown (Codex round 18)', (tester) async {
    final initial = await repo.create(
      name: 'Samlytics Conference 2026',
      timezone: 'Europe/London',
    );
    final cleanup = _FakeCleanup();
    await openDialog(tester, [
      conferenceRepositoryProvider.overrideWithValue(_UnreadableRepository(db)),
      activityTextCleanupProvider.overrideWithValue(cleanup),
    ], (context) => ConferenceDeleteDialog.show(context, conference: initial));
    expect(
      find.byKey(const Key('conference-delete-load-error')),
      findsOneWidget,
    );
    expect(
      tester
          .widget<FilledButton>(
            find.widgetWithText(FilledButton, 'Delete conference'),
          )
          .onPressed,
      isNull,
    );
    expect(tester.takeException(), isNull);
    expect(await repo.get(initial.id), isNotNull);
  });

  group('FR-QUAL-03 bulk change confirmation [P1-09]', () {
    Future<(String, String, String)> seed() async {
      final conf = await repo.create(
        name: 'Profile Conference',
        timezone: 'Europe/London',
        defaultRecordingProfile: RecordingProfile.balanced,
      );
      final acts = ActivityRepository(db);
      final types = await acts.types();
      final typeId = types.first.id;
      final unrecorded = await acts.create(
        conferenceId: conf.id,
        typeId: typeId,
        title: 'Not yet recorded',
      );
      final later = await acts.create(
        conferenceId: conf.id,
        typeId: typeId,
        title: 'Also not recorded',
      );
      return (conf.id, unrecorded.id, later.id);
    }

    Future<void> changeToEnhancedAndSave(
      WidgetTester tester,
      String confId,
    ) async {
      tester.view.physicalSize = const Size(800, 1800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(createSubject(conferenceId: confId));
      await tester.pumpAndSettle();
      final tile = find.byKey(const Key('profile-tile-enhanced'));
      await tester.ensureVisible(tile);
      await tester.tap(tile);
      await tester.pumpAndSettle();
      final save = find.byKey(const Key('save-conference-button'));
      await tester.ensureVisible(save);
      await tester.tap(save);
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    testWidgets('FR-QUAL-03 asks before moving unrecorded activities, and '
        '"New activities only" keeps them', (tester) async {
      final (confId, a, b) = (await tester.runAsync(seed))!;
      await changeToEnhancedAndSave(tester, confId);

      expect(
        find.byKey(const Key('profile-bulk-change-dialog')),
        findsOneWidget,
      );
      expect(
        find.textContaining('2 activities that have not been recorded yet'),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('profile-bulk-new-only')));
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }

      final acts = ActivityRepository(db);
      final conf = (await tester.runAsync(() => repo.get(confId)))!;
      expect(conf.defaultRecordingProfile, RecordingProfile.enhanced);
      for (final id in [a, b]) {
        expect(
          await tester.runAsync(() => acts.effectiveProfile(id)),
          RecordingProfile.balanced,
        );
      }
    });

    testWidgets('FR-QUAL-03 "Change them too" moves unrecorded activities', (
      tester,
    ) async {
      final (confId, a, _) = (await tester.runAsync(seed))!;
      await changeToEnhancedAndSave(tester, confId);
      await tester.tap(find.byKey(const Key('profile-bulk-include')));
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(
        await tester.runAsync(() => ActivityRepository(db).effectiveProfile(a)),
        RecordingProfile.enhanced,
      );
    });

    testWidgets('FR-QUAL-03 Cancel saves nothing', (tester) async {
      final (confId, a, _) = (await tester.runAsync(seed))!;
      await changeToEnhancedAndSave(tester, confId);
      await tester.tap(find.byKey(const Key('profile-bulk-cancel')));
      await tester.pumpAndSettle();
      final conf = (await tester.runAsync(() => repo.get(confId)))!;
      expect(conf.defaultRecordingProfile, RecordingProfile.balanced);
      expect(
        await tester.runAsync(() => ActivityRepository(db).effectiveProfile(a)),
        RecordingProfile.balanced,
      );
    });
  });
}
