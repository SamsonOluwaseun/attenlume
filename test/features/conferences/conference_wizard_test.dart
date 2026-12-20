import 'dart:async';
import 'dart:io';

import 'package:attenlume/app/theme/app_theme.dart';
import 'package:attenlume/data/filesystem/deleting_area.dart';
import 'package:attenlume/data/local_database/app_database.dart';
import 'package:attenlume/data/local_database/database_provider.dart';
import 'package:attenlume/data/repositories/activity_repository.dart';
import 'package:attenlume/data/repositories/conference_repository.dart';
import 'package:attenlume/data/repositories/media_asset_repository.dart';
import 'package:attenlume/data/repositories/repository_providers.dart';
import 'package:attenlume/domain/models/conference.dart';
import 'package:attenlume/domain/models/enums.dart';
import 'package:attenlume/domain/services/device_timezone.dart';
import 'package:attenlume/domain/services/export_service.dart';
import 'package:attenlume/domain/services/recording_service.dart';
import 'package:attenlume/domain/services/recording_state.dart';
import 'package:attenlume/features/capture/recording_providers.dart';
import 'package:attenlume/features/conferences/conference_delete_dialog.dart';
import 'package:attenlume/features/conferences/conference_home_screen.dart';
import 'package:attenlume/features/conferences/conference_wizard_screen.dart';
import 'package:attenlume/features/export/export_providers.dart';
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

class _FakeArea extends DeletingArea {
  _FakeArea({this.onStage})
    : super(() async => throw StateError('No real folder in tests'));

  final Future<void> Function(List<String> ids)? onStage;
  final staged = <String>[];
  final restored = <String>[];
  final removed = <String>[];
  int leftOnRestore = 0;
  bool throwOnRestore = false;

  @override
  Future<void> stage(String conferenceId, List<String> activityIds) async {
    staged.addAll(activityIds);
    if (onStage != null) await onStage!(activityIds);
  }

  @override
  Future<int> restore(
    String conferenceId, [
    Iterable<String> activityIds = const [],
  ]) async {
    restored.addAll(activityIds);
    if (throwOnRestore) throw const FileSystemException('in use');
    return leftOnRestore;
  }

  @override
  Future<bool> remove(String conferenceId) async {
    removed.add(conferenceId);
    return true;
  }
}

class _BusyExports implements ExportService {
  @override
  bool get isRunning => true;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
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

  /// Runs [action] once [lockFree] completes, as the real recorder runs it
  /// when no start holds its lock.
  Future<void> lockFree = Future<void>.value();
  final locked = <String>[];

  @override
  Future<T> runWithCommitLock<T>(Future<T> Function() action) async {
    locked.add('wait');
    await lockFree;
    locked.add('run');
    return action();
  }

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

  final confirm = find.byKey(const Key('conference-delete-confirm'));
  final everything = find.byKey(
    const Key('conference-delete-choice-everything'),
  );
  final archive = find.byKey(const Key('conference-delete-choice-archive'));
  String? errorText(WidgetTester tester) => tester
      .widget<Text>(find.byKey(const Key('conference-delete-error')))
      .data;

  /// Picks Delete everything and confirms.
  Future<void> deleteEverything(
    WidgetTester tester, {
    bool settle = true,
  }) async {
    await tester.tap(everything);
    await tester.pump();
    await tester.tap(confirm);
    if (settle) await tester.pumpAndSettle();
  }

  Future<(Conference, String)> seed() async {
    final initial = await repo.create(
      name: 'Samlytics Conference 2026',
      timezone: 'Europe/London',
    );
    final acts = ActivityRepository(db);
    final session = await acts.create(
      conferenceId: initial.id,
      typeId: (await acts.types()).first.id,
    );
    return (initial, session.id);
  }

  testWidgets('FR-CONF-08 P1-64 the delete dialog shows the summary and asks '
      'what to do; nothing is chosen for the user', (tester) async {
    final (initial, session) = await seed();
    final area = _FakeArea();
    ConferenceDeleteOutcome? result;
    await openDialog(tester, [deletingAreaProvider.overrideWithValue(area)], (
      context,
    ) async {
      result = await ConferenceDeleteDialog.show(context, conference: initial);
    });

    expect(find.text('Delete Samlytics Conference 2026?'), findsOneWidget);
    expect(find.text('Activities'), findsOneWidget);
    expect(find.text('Recording segments'), findsOneWidget);
    expect(find.text('Photos'), findsOneWidget);
    expect(find.text('Bookmarks'), findsOneWidget);
    expect(archive, findsOneWidget);
    expect(everything, findsOneWidget);
    expect(find.text('Choose an option'), findsOneWidget);
    expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
    expect(find.byKey(const Key('conference-delete-warning')), findsNothing);

    await tester.tap(everything);
    await tester.pump();
    expect(find.text('Delete everything'), findsWidgets);
    expect(find.byKey(const Key('conference-delete-warning')), findsOneWidget);
    await tester.tap(confirm);
    await tester.pumpAndSettle();

    expect(await repo.get(initial.id), isNull);
    expect(result, ConferenceDeleteOutcome.deleted);
    // ADR-087: files moved aside first, removed after the records went.
    expect(area.staged, [session]);
    expect(area.removed, [initial.id]);
    expect(area.restored, isEmpty);
  });

  testWidgets('FR-CONF-08 P1-64 archive on this device keeps everything and '
      'the conference screen says so', (tester) async {
    final (initial, _) = await seed();
    final area = _FakeArea();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appDatabaseProvider.overrideWithValue(db),
          deviceTimezoneServiceProvider.overrideWithValue(
            const _FakeDeviceTimezoneService(),
          ),
          deletingAreaProvider.overrideWithValue(area),
        ],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: ConferenceHomeScreen(conferenceId: initial.id),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('conference-menu-button')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete conference'));
    await tester.pumpAndSettle();
    await tester.tap(archive);
    await tester.pump();
    expect(find.text('Archive conference'), findsOneWidget);
    expect(find.byKey(const Key('conference-delete-warning')), findsNothing);
    await tester.tap(confirm);
    await tester.pumpAndSettle();

    final conf = await repo.get(initial.id);
    expect(conf, isNotNull);
    expect(conf!.isArchived, isTrue);
    expect(area.staged, isEmpty);
    expect(find.text('Conference archived'), findsOneWidget);
    expect(find.byType(ConferenceHomeScreen), findsOneWidget);
  });

  testWidgets('FR-CONF-08 P1-64 an archived conference can only be deleted '
      'everything; that choice is made already', (tester) async {
    final (initial, _) = await seed();
    await repo.archive(initial.id);
    final archived = (await repo.get(initial.id))!;
    await openDialog(tester, [
      deletingAreaProvider.overrideWithValue(_FakeArea()),
    ], (context) => ConferenceDeleteDialog.show(context, conference: archived));
    expect(archive, findsNothing);
    expect(find.byKey(const Key('conference-delete-warning')), findsOneWidget);
    expect(tester.widget<FilledButton>(confirm).onPressed, isNotNull);
  });

  testWidgets('P1-61 P1-64 FR-CONF-08 the dialog cannot be cancelled while '
      'deleting (Codex round 3)', (tester) async {
    final (initial, _) = await seed();
    final gate = Completer<void>();
    ConferenceDeleteOutcome? result;
    await openDialog(
      tester,
      [
        deletingAreaProvider.overrideWithValue(
          _FakeArea(onStage: (_) => gate.future),
        ),
      ],
      (context) async {
        result = await ConferenceDeleteDialog.show(
          context,
          conference: initial,
        );
      },
    );
    expect(
      find.byKey(const Key('conference-delete-text-note')),
      findsOneWidget,
    );

    await deleteEverything(tester, settle: false);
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
    expect(confirm, findsOneWidget);

    gate.complete();
    await tester.pumpAndSettle();
    expect(confirm, findsNothing);
    expect(result, ConferenceDeleteOutcome.deleted);
  });

  testWidgets('P1-64 FR-CONF-08 a failed database delete puts the files back, '
      'says nothing was removed, and can be retried (ADR-087)', (tester) async {
    final (initial, session) = await seed();
    final failing = _FailingDeleteRepository(db);
    final area = _FakeArea();
    ConferenceDeleteOutcome? result;
    await openDialog(
      tester,
      [
        conferenceRepositoryProvider.overrideWithValue(failing),
        deletingAreaProvider.overrideWithValue(area),
      ],
      (context) async {
        result = await ConferenceDeleteDialog.show(
          context,
          conference: initial,
        );
      },
    );

    await deleteEverything(tester);
    expect(errorText(tester), contains('nothing was removed'));
    expect(errorText(tester), isNot(contains('put back yet')));
    expect(
      tester
          .widget<TextButton>(find.widgetWithText(TextButton, 'Cancel'))
          .onPressed,
      isNotNull,
    );
    expect(await repo.get(initial.id), isNotNull);
    expect(area.staged, [session]);
    expect(area.restored, [session]);
    expect(area.removed, isEmpty);

    failing.fail = false;
    await tester.tap(confirm);
    await tester.pumpAndSettle();
    expect(confirm, findsNothing);
    expect(result, ConferenceDeleteOutcome.deleted);
    expect(await repo.get(initial.id), isNull);
    expect(area.removed, [initial.id]);
  });

  testWidgets('P1-64 FR-CONF-08 files whose places are taken are reported '
      'as kept aside, not promised for the next start', (tester) async {
    final (initial, _) = await seed();
    final area = _FakeArea()..leftOnRestore = 2;
    await openDialog(tester, [
      conferenceRepositoryProvider.overrideWithValue(
        _FailingDeleteRepository(db),
      ),
      deletingAreaProvider.overrideWithValue(area),
    ], (context) => ConferenceDeleteDialog.show(context, conference: initial));
    await deleteEverything(tester);
    expect(errorText(tester), contains('newer files have the same names'));
    expect(errorText(tester), isNot(contains('next starts')));
  });

  testWidgets('P1-64 FR-CONF-08 files that could not be moved back are '
      'reported for the next start', (tester) async {
    final (initial, _) = await seed();
    final area = _FakeArea()..throwOnRestore = true;
    await openDialog(tester, [
      conferenceRepositoryProvider.overrideWithValue(
        _FailingDeleteRepository(db),
      ),
      deletingAreaProvider.overrideWithValue(area),
    ], (context) => ConferenceDeleteDialog.show(context, conference: initial));
    await deleteEverything(tester);
    expect(errorText(tester), contains('tries again when it next starts'));
  });

  testWidgets('P1-64 FR-CONF-08 if the files cannot be moved aside nothing is '
      'deleted and Delete can be pressed again', (tester) async {
    final (initial, _) = await seed();
    var failing = true;
    final area = _FakeArea(
      onStage: (_) async {
        if (failing) throw const FileSystemException('in use');
      },
    );
    await openDialog(tester, [
      deletingAreaProvider.overrideWithValue(area),
    ], (context) => ConferenceDeleteDialog.show(context, conference: initial));

    await deleteEverything(tester);
    expect(errorText(tester), contains('could not be moved'));
    expect(errorText(tester), contains('nothing was deleted'));
    expect(await repo.get(initial.id), isNotNull);
    // The area put back what it moved itself; the dialog removes nothing.
    expect(area.removed, isEmpty);

    failing = false;
    await tester.tap(confirm);
    await tester.pumpAndSettle();
    expect(await repo.get(initial.id), isNull);
  });

  testWidgets('P1-61 FR-CONF-08 a screen opened during the delete stays open '
      'and the dialog still reports the deletion (Codex round 7)', (
    tester,
  ) async {
    final (initial, _) = await seed();
    final gate = Completer<void>();
    ConferenceDeleteOutcome? result;
    await openDialog(
      tester,
      [
        deletingAreaProvider.overrideWithValue(
          _FakeArea(onStage: (_) => gate.future),
        ),
      ],
      (context) async {
        result = await ConferenceDeleteDialog.show(
          context,
          conference: initial,
        );
      },
    );

    await deleteEverything(tester, settle: false);
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    // A shortcut opens the recorder while the files are moved.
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
      find.byKey(const Key('conference-delete-confirm'), skipOffstage: false),
      findsNothing,
    );
    expect(result, ConferenceDeleteOutcome.deleted);
  });

  testWidgets('P1-61 FR-CONF-08 deleting from the edit screen leaves a screen '
      'opened meanwhile open (Codex round 8)', (tester) async {
    final (initial, _) = await seed();
    final gate = Completer<void>();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appDatabaseProvider.overrideWithValue(db),
          deviceTimezoneServiceProvider.overrideWithValue(
            const _FakeDeviceTimezoneService(),
          ),
          deletingAreaProvider.overrideWithValue(
            _FakeArea(onStage: (_) => gate.future),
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
    await deleteEverything(tester, settle: false);
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    // A shortcut opens the recorder while the files are moved.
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

  testWidgets('P1-64 FR-CONF-08 archiving from the edit screen returns to the '
      'conference', (tester) async {
    final (initial, _) = await seed();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appDatabaseProvider.overrideWithValue(db),
          deviceTimezoneServiceProvider.overrideWithValue(
            const _FakeDeviceTimezoneService(),
          ),
          deletingAreaProvider.overrideWithValue(_FakeArea()),
        ],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: ConferenceHomeScreen(conferenceId: initial.id),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Edit conference'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Delete conference'));
    await tester.pumpAndSettle();
    await tester.tap(archive);
    await tester.pump();
    await tester.tap(confirm);
    await tester.pumpAndSettle();
    expect((await repo.get(initial.id))!.isArchived, isTrue);
    expect(find.byType(ConferenceWizardScreen), findsNothing);
    expect(find.byType(ConferenceHomeScreen), findsOneWidget);
  });

  testWidgets('P1-61 P1-64 FR-CONF-08 an activity added during the delete is '
      'not deleted unseen: the files go back, the counts refresh and Delete '
      'is pressed again (Codex rounds 13 and 17)', (tester) async {
    final (initial, first) = await seed();
    final acts = ActivityRepository(db);
    final typeId = (await acts.types()).first.id;
    String? added;
    final area = _FakeArea(
      onStage: (ids) async {
        // A shortcut starts a recording in this conference meanwhile.
        added ??= (await acts.create(
          conferenceId: initial.id,
          typeId: typeId,
        )).id;
      },
    );
    ConferenceDeleteOutcome? result;
    await openDialog(tester, [deletingAreaProvider.overrideWithValue(area)], (
      context,
    ) async {
      result = await ConferenceDeleteDialog.show(context, conference: initial);
    });
    expect(find.text('1'), findsOneWidget); // Activities count

    await deleteEverything(tester);
    expect(await repo.get(initial.id), isNotNull);
    expect(errorText(tester), contains('press Delete again'));
    expect(find.text('2'), findsOneWidget); // refreshed count
    expect(area.restored, [first]);
    expect(result, isNull);

    await tester.tap(confirm);
    await tester.pumpAndSettle();
    expect(result, ConferenceDeleteOutcome.deleted);
    expect(area.staged, [first, first, added]);
    expect(await repo.get(initial.id), isNull);
  });

  testWidgets('P1-61 FR-CONF-08 an activity added while the dialog is open is '
      'not deleted unseen (Codex round 17)', (tester) async {
    final (initial, _) = await seed();
    final acts = ActivityRepository(db);
    final area = _FakeArea();
    await openDialog(tester, [
      deletingAreaProvider.overrideWithValue(area),
    ], (context) => ConferenceDeleteDialog.show(context, conference: initial));
    await acts.create(
      conferenceId: initial.id,
      typeId: (await acts.types()).first.id,
    );

    await deleteEverything(tester);
    expect(area.staged, isEmpty);
    expect(await repo.get(initial.id), isNotNull);
    expect(find.text('2'), findsOneWidget);
  });

  testWidgets('P1-61 FR-CONF-08 a conference with a recording running is not '
      'deleted (Codex round 13)', (tester) async {
    final (initial, session) = await seed();
    final area = _FakeArea();
    await openDialog(tester, [
      deletingAreaProvider.overrideWithValue(area),
      recordingServiceProvider.overrideWithValue(_BusyRecorder(session)),
    ], (context) => ConferenceDeleteDialog.show(context, conference: initial));

    await deleteEverything(tester);
    expect(errorText(tester), contains('still running'));
    expect(area.staged, isEmpty);
    expect(await repo.get(initial.id), isNotNull);
  });

  testWidgets('P1-61 P1-64 FR-CONF-08 a recording started while the files are '
      'moved stops the delete and puts them back (Codex round 14)', (
    tester,
  ) async {
    final (initial, session) = await seed();
    final recorder = _BusyRecorder(session, busy: false);
    final area = _FakeArea(
      onStage: (ids) async {
        recorder.busy = true; // a shortcut starts this session meanwhile
      },
    );
    await openDialog(tester, [
      deletingAreaProvider.overrideWithValue(area),
      recordingServiceProvider.overrideWithValue(recorder),
    ], (context) => ConferenceDeleteDialog.show(context, conference: initial));

    await deleteEverything(tester);
    expect(errorText(tester), contains('still running'));
    expect(await repo.get(initial.id), isNotNull);
    expect(area.restored, [session]);
  });

  testWidgets('P1-63 FR-CONF-08 FR-REC-08 the last check waits for a start '
      'under way and sees its recording, so nothing is deleted', (
    tester,
  ) async {
    final (initial, session) = await seed();
    final recorder = _BusyRecorder(session, busy: false);
    final start = Completer<void>();
    recorder.lockFree = start.future;
    final area = _FakeArea();
    await openDialog(tester, [
      deletingAreaProvider.overrideWithValue(area),
      recordingServiceProvider.overrideWithValue(recorder),
    ], (context) => ConferenceDeleteDialog.show(context, conference: initial));

    await deleteEverything(tester, settle: false);
    for (var i = 0; i < 20 && recorder.locked.isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }
    expect(recorder.locked, ['wait']);
    expect(await repo.get(initial.id), isNotNull);

    // The start that held the lock finishes: the session is now recording.
    recorder.busy = true;
    start.complete();
    await tester.pumpAndSettle();
    expect(recorder.locked, ['wait', 'run']);
    expect(errorText(tester), contains('still running'));
    expect(await repo.get(initial.id), isNotNull);
    expect(area.restored, [session]);
  });

  testWidgets('P1-64 FR-CONF-08 no delete while an export is being written', (
    tester,
  ) async {
    final (initial, _) = await seed();
    final area = _FakeArea();
    await openDialog(tester, [
      deletingAreaProvider.overrideWithValue(area),
      exportServiceProvider.overrideWithValue(_BusyExports()),
    ], (context) => ConferenceDeleteDialog.show(context, conference: initial));

    await deleteEverything(tester);
    expect(errorText(tester), contains('export is being written'));
    expect(area.staged, isEmpty);
    expect(await repo.get(initial.id), isNotNull);
  });

  testWidgets('P1-64 FR-CONF-08 no delete when another conference uses a file '
      'in this conference folder', (tester) async {
    final (initial, _) = await seed();
    final other = await repo.create(
      name: 'Samlytics Data Services day',
      timezone: 'Europe/London',
    );
    final acts = ActivityRepository(db);
    final elsewhere = await acts.create(
      conferenceId: other.id,
      typeId: (await acts.types()).first.id,
    );
    await MediaAssetRepository(db).addPhoto(
      activityId: elsewhere.id,
      filePath: 'conferences/${initial.id}/activities/x/photos/p.jpg',
      takenUtc: DateTime.utc(2026, 12, 18),
      source: PhotoSource.inApp,
    );
    final area = _FakeArea();
    await openDialog(tester, [
      deletingAreaProvider.overrideWithValue(area),
    ], (context) => ConferenceDeleteDialog.show(context, conference: initial));

    await deleteEverything(tester);
    expect(errorText(tester), contains('also used by another conference'));
    expect(area.staged, isEmpty);
    expect(await repo.get(initial.id), isNotNull);
  });

  testWidgets('P1-61 FR-CONF-08 if the counts cannot be read, the action stays '
      'off and nothing is thrown (Codex round 18)', (tester) async {
    final (initial, _) = await seed();
    await openDialog(tester, [
      conferenceRepositoryProvider.overrideWithValue(_UnreadableRepository(db)),
      deletingAreaProvider.overrideWithValue(_FakeArea()),
    ], (context) => ConferenceDeleteDialog.show(context, conference: initial));
    expect(
      find.byKey(const Key('conference-delete-load-error')),
      findsOneWidget,
    );
    expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
    expect(tester.takeException(), isNull);
    expect(await repo.get(initial.id), isNotNull);
  });

  testWidgets('P1-64 FR-CONF-08 if the counts cannot be read, archiving '
      'still works', (tester) async {
    final (initial, _) = await seed();
    await openDialog(tester, [
      conferenceRepositoryProvider.overrideWithValue(_UnreadableRepository(db)),
      deletingAreaProvider.overrideWithValue(_FakeArea()),
    ], (context) => ConferenceDeleteDialog.show(context, conference: initial));
    expect(
      find.byKey(const Key('conference-delete-choice-everything')),
      findsNothing,
    );
    await tester.tap(find.byKey(const Key('conference-delete-choice-archive')));
    await tester.pumpAndSettle();
    expect(tester.widget<FilledButton>(confirm).onPressed, isNotNull);
    await tester.tap(confirm);
    await tester.pumpAndSettle();
    expect((await repo.get(initial.id))!.isArchived, isTrue);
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
