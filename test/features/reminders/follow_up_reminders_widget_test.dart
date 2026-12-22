import 'dart:async';

import 'package:attenlume/app/theme/app_theme.dart';
import 'package:attenlume/data/local_database/database_provider.dart';
import 'package:attenlume/data/repositories/repository_providers.dart';
import 'package:attenlume/domain/models/activity.dart';
import 'package:attenlume/domain/models/enums.dart';
import 'package:attenlume/domain/services/capture_settings.dart';
import 'package:attenlume/domain/services/follow_up_reminder.dart';
import 'package:attenlume/domain/services/follow_up_reminder_scheduler.dart';
import 'package:attenlume/features/activities/activity_editor_screen.dart';
import 'package:attenlume/features/capture/recording_providers.dart';
import 'package:attenlume/features/conferences/activity_detail_sheet.dart';
import 'package:attenlume/features/conferences/conference_home_screen.dart';
import 'package:attenlume/features/reminders/follow_up_reminder_picker.dart';
import 'package:attenlume/features/reminders/follow_up_reminder_providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../fixtures/fixtures.dart';

class _WidgetFakeScheduler implements FollowUpReminderScheduler {
  ReminderScheduleStatus status = ReminderScheduleStatus.scheduled;
  bool? permission = true;
  final scheduled = <Activity>[];
  final cancelled = <String>[];
  final _taps = StreamController<FollowUpNotificationTap>.broadcast();

  @override
  Future<void> initialize() async {}

  @override
  Stream<FollowUpNotificationTap> get taps => _taps.stream;

  @override
  Future<FollowUpNotificationTap?> takeInitialTap() async => null;

  @override
  Future<bool?> hasPermission() async => permission;

  @override
  Future<ReminderScheduleStatus> schedule(
    Activity activity, {
    bool requestPermission = false,
  }) async {
    scheduled.add(activity);
    return status;
  }

  @override
  Future<void> cancel(String activityId) async {
    cancelled.add(activityId);
  }

  Future<void> dispose() => _taps.close();
}

void main() {
  late TestData t;
  late _WidgetFakeScheduler scheduler;
  final fixedNow = DateTime.utc(2026, 11, 4, 10, 0);

  setUp(() {
    t = TestData(start: fixedNow);
    scheduler = _WidgetFakeScheduler();
  });

  tearDown(() async {
    await scheduler.dispose();
    await t.close();
  });

  Widget wrap({
    required WidgetTester tester,
    required Widget child,
    double textScale = 1.0,
  }) {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    return ProviderScope(
      overrides: [
        appDatabaseProvider.overrideWithValue(t.db),
        conferenceRepositoryProvider.overrideWithValue(t.conferences),
        activityRepositoryProvider.overrideWithValue(t.activities),
        mediaAssetRepositoryProvider.overrideWithValue(t.media),
        plannedSessionRepositoryProvider.overrideWithValue(t.plannedSessions),
        capturePlatformProvider.overrideWithValue(CapturePlatform.android),
        mediaFreeBytesProvider.overrideWith((ref) async => null),
        followUpClockProvider.overrideWithValue(() => fixedNow),
        followUpTimezoneProvider.overrideWith((ref) async => 'Europe/London'),
        followUpReminderSchedulerProvider.overrideWithValue(scheduler),
      ],
      child: MaterialApp(
        theme: AppTheme.light(),
        home: MediaQuery(
          data: MediaQueryData(textScaler: TextScaler.linear(textScale)),
          child: child,
        ),
      ),
    );
  }

  testWidgets(
    'P3-05 FR-ACT-08 ActivityDetailSheet sets reminder, shows Change/Remove/Mark done, cancels on done',
    (tester) async {
      final conf = await t.conference();
      final act = await t.activities.create(
        conferenceId: conf.id,
        typeId: builtinTypeId('business_conversation'),
        title: 'Coffee chat',
        contactName: 'Sam Sample',
        followUpText: 'Email slides tomorrow',
        recordingPermissionStatus: RecordingPermissionStatus.participantAware,
      );
      final summary = (await t.activities.getSummary(act.id))!;

      await tester.pumpWidget(
        wrap(
          tester: tester,
          child: Scaffold(
            body: ActivityDetailSheet(
              summary: summary,
              timezone: 'Europe/London',
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final remindButton = find.byKey(const Key('follow-up-remind-me-button'));
      expect(remindButton, findsOneWidget);
      expect(tester.getSize(remindButton).height, greaterThanOrEqualTo(48));

      await tester.tap(remindButton);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('reminder-preset-tomorrow')));
      await tester.pumpAndSettle();

      expect(scheduler.scheduled, hasLength(1));
      expect(
        find.byKey(const Key('follow-up-reminder-display')),
        findsOneWidget,
      );
      expect(find.textContaining('Tomorrow, 09:00'), findsOneWidget);
      expect(
        find.byKey(const Key('follow-up-change-reminder-button')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('follow-up-remove-reminder-button')),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const Key('follow-up-mark-done-button')));
      await tester.pumpAndSettle();

      expect(scheduler.cancelled, [act.id]);
      expect(find.byKey(const Key('follow-up-done-label')), findsOneWidget);
    },
  );

  testWidgets(
    'P3-05 FR-ACT-08 denied permission shows plain notice and still saves reminder',
    (tester) async {
      scheduler.status = ReminderScheduleStatus.permissionDenied;
      scheduler.permission = false;
      final conf = await t.conference();
      final act = await t.activities.create(
        conferenceId: conf.id,
        typeId: builtinTypeId('business_conversation'),
        title: 'Stand chat',
        followUpText: 'Send link',
      );
      final summary = (await t.activities.getSummary(act.id))!;

      await tester.pumpWidget(
        wrap(
          tester: tester,
          child: Scaffold(
            body: ActivityDetailSheet(
              summary: summary,
              timezone: 'Europe/London',
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('follow-up-remind-me-button')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('reminder-preset-tomorrow')));
      await tester.pumpAndSettle();

      expect(
        (await t.activities.get(act.id))!.followUpReminderUtc,
        DateTime.utc(2026, 11, 5, 9, 0),
      );
      expect(
        find.byKey(const Key('follow-up-notifications-off-notice')),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'P3-05 FR-ACT-08 ActivityEditorScreen offers Remind me once follow-up text is entered',
    (tester) async {
      final conf = await t.conference();
      await tester.pumpWidget(
        wrap(
          tester: tester,
          child: ActivityEditorScreen(conferenceId: conf.id),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('follow-up-remind-me-button')), findsNothing);

      await tester.enterText(
        find.byKey(const Key('activity-follow-up-field')),
        'Share report',
      );
      await tester.pumpAndSettle();

      final remindButton = find.byKey(const Key('follow-up-remind-me-button'));
      expect(remindButton, findsOneWidget);
      await tester.ensureVisible(remindButton);
      await tester.tap(remindButton);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('reminder-preset-three-days')));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('follow-up-reminder-display')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('save-activity-appbar-button')));
      await tester.pumpAndSettle();

      expect(scheduler.scheduled, hasLength(1));
      expect(
        scheduler.scheduled.single.followUpReminderUtc,
        DateTime.utc(2026, 11, 7, 9, 0),
      );
    },
  );

  testWidgets(
    'P3-05 FR-ACT-08 ConferenceHomeScreen Follow-ups list orders due, upcoming, no reminder and marks done at 200% text',
    (tester) async {
      final conf = await t.conference();
      final due = await t.activities.create(
        conferenceId: conf.id,
        typeId: builtinTypeId('business_conversation'),
        title: 'Due chat',
        contactName: 'Alex Due',
        followUpText: 'Due task',
        followUpReminderUtc: DateTime.utc(2026, 11, 4, 8, 0),
      );
      final upcoming = await t.activities.create(
        conferenceId: conf.id,
        typeId: builtinTypeId('business_conversation'),
        title: 'Upcoming chat',
        contactName: 'Blake Soon',
        followUpText: 'Upcoming task',
        followUpReminderUtc: DateTime.utc(2026, 11, 6, 9, 0),
      );
      final noRem = await t.activities.create(
        conferenceId: conf.id,
        typeId: builtinTypeId('business_conversation'),
        title: 'Unscheduled chat',
        contactName: 'Casey Later',
        followUpText: 'Unscheduled task',
      );
      await t.activities.create(
        conferenceId: conf.id,
        typeId: builtinTypeId('business_conversation'),
        title: 'Done chat',
        contactName: 'Dana Done',
        followUpText: 'Done task',
        followUpDone: true,
      );

      await tester.pumpWidget(
        wrap(
          tester: tester,
          textScale: 2.0,
          child: ConferenceHomeScreen(conferenceId: conf.id),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('follow-ups-section')), findsOneWidget);
      expect(find.text('Dana Done'), findsNothing);

      final dueY = tester
          .getTopLeft(find.byKey(Key('follow-up-item-${due.id}')))
          .dy;
      final upcomingY = tester
          .getTopLeft(find.byKey(Key('follow-up-item-${upcoming.id}')))
          .dy;
      final noRemY = tester
          .getTopLeft(find.byKey(Key('follow-up-item-${noRem.id}')))
          .dy;
      expect(dueY, lessThan(upcomingY));
      expect(upcomingY, lessThan(noRemY));

      final doneButton = find.byKey(Key('follow-up-list-done-${due.id}'));
      await tester.ensureVisible(doneButton);
      await tester.pumpAndSettle();
      expect(tester.getSize(doneButton).height, greaterThanOrEqualTo(48));

      await tester.tap(doneButton);
      await tester.pumpAndSettle();

      expect(scheduler.cancelled, contains(due.id));
      expect(find.byKey(Key('follow-up-item-${due.id}')), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'P3-05 FR-ACT-08 ConferenceHomeScreen opens initialActivityId detail sheet from notification tap',
    (tester) async {
      final conf = await t.conference();
      final act = await t.activities.create(
        conferenceId: conf.id,
        typeId: builtinTypeId('business_conversation'),
        title: 'Notification target chat',
        contactName: 'Sam Sample',
        followUpText: 'Reply with slides',
        followUpReminderUtc: DateTime.utc(2026, 11, 5, 9, 0),
      );

      await tester.pumpWidget(
        wrap(
          tester: tester,
          child: ConferenceHomeScreen(
            conferenceId: conf.id,
            initialActivityId: act.id,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('activity-detail-title')), findsOneWidget);
      expect(find.byKey(const Key('detail-follow-up')), findsOneWidget);
      expect(
        find.byKey(const Key('follow-up-reminder-display')),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'P3-05 FR-ACT-08 custom reminder picker uses supplied timezone for initial date, time and minimum date',
    (tester) async {
      final nowUtc = DateTime.utc(2026, 11, 4, 22, 30);
      final currentReminderUtc = DateTime.utc(2026, 11, 5, 14, 30);
      final cases = <(String, DateTime)>[
        // In Asia/Tokyo (+9), 2026-11-04 22:30 UTC is 2026-11-05 07:30.
        ('Asia/Tokyo', DateTime(2026, 11, 5)),
        // In Pacific/Honolulu (-10), 2026-11-04 22:30 UTC is 2026-11-04 12:30.
        ('Pacific/Honolulu', DateTime(2026, 11, 4)),
      ];

      for (final (tzName, expectedFirstDate) in cases) {
        DateTime? pickedExisting;
        await tester.pumpWidget(
          wrap(
            tester: tester,
            child: Scaffold(
              body: Builder(
                builder: (context) => ElevatedButton(
                  key: const Key('open-picker'),
                  onPressed: () async {
                    pickedExisting = await showFollowUpReminderPicker(
                      context,
                      nowUtc: nowUtc,
                      timezone: tzName,
                      currentReminderUtc: currentReminderUtc,
                    );
                  },
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('open-picker')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('reminder-preset-custom')));
        await tester.pumpAndSettle();

        final calendar = tester.widget<CalendarDatePicker>(
          find.byType(CalendarDatePicker),
        );
        expect(calendar.firstDate, expectedFirstDate, reason: 'tz=$tzName');
        expect(
          calendar.initialDate,
          DateTime(2026, 11, 5),
          reason: 'tz=$tzName',
        );

        await tester.tap(find.text('OK'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('OK'));
        await tester.pumpAndSettle();

        expect(pickedExisting, currentReminderUtc, reason: 'tz=$tzName');

        // Also check the default (nowUtc + 1h) when no current reminder exists.
        DateTime? pickedDefault;
        await tester.pumpWidget(
          wrap(
            tester: tester,
            child: Scaffold(
              body: Builder(
                builder: (context) => ElevatedButton(
                  key: const Key('open-picker-default'),
                  onPressed: () async {
                    pickedDefault = await showFollowUpReminderPicker(
                      context,
                      nowUtc: nowUtc,
                      timezone: tzName,
                    );
                  },
                  child: const Text('Open default'),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('open-picker-default')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('reminder-preset-custom')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('OK'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('OK'));
        await tester.pumpAndSettle();

        expect(
          pickedDefault,
          DateTime.utc(2026, 11, 4, 23, 30),
          reason: 'tz=$tzName',
        );
      }
    },
  );

  testWidgets(
    'P3-05 FR-ACT-08 ActivityDetailSheet tells user to choose a future time when scheduling expires',
    (tester) async {
      scheduler.status = ReminderScheduleStatus.expired;
      final conf = await t.conference();
      final act = await t.activities.create(
        conferenceId: conf.id,
        typeId: builtinTypeId('business_conversation'),
        title: 'Stand chat',
        followUpText: 'Send link',
      );
      final summary = (await t.activities.getSummary(act.id))!;

      await tester.pumpWidget(
        wrap(
          tester: tester,
          child: Scaffold(
            body: ActivityDetailSheet(
              summary: summary,
              timezone: 'Europe/London',
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('follow-up-remind-me-button')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('reminder-preset-tomorrow')));
      await tester.pumpAndSettle();

      final snackBarText = find.descendant(
        of: find.byType(SnackBar),
        matching: find.byType(Text),
      );
      expect(snackBarText, findsOneWidget);
      final message = tester.widget<Text>(snackBarText).data!;
      expect(message, contains('already passed'));
      expect(message, contains('Choose a future time'));
      expect(message, isNot(contains('\u2014')));
    },
  );

  testWidgets(
    'P3-05 FR-ACT-08 ActivityEditorScreen tells user to choose a future time when scheduling expires',
    (tester) async {
      scheduler.status = ReminderScheduleStatus.expired;
      final conf = await t.conference();

      await tester.pumpWidget(
        wrap(
          tester: tester,
          child: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                key: const Key('open-editor'),
                onPressed: () {
                  Navigator.of(context).push(
                    MaterialPageRoute<Activity>(
                      builder: (_) =>
                          ActivityEditorScreen(conferenceId: conf.id),
                    ),
                  );
                },
                child: const Text('New activity'),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('open-editor')));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('activity-follow-up-field')),
        'Share report',
      );
      await tester.pumpAndSettle();

      final remindButton = find.byKey(const Key('follow-up-remind-me-button'));
      await tester.ensureVisible(remindButton);
      await tester.tap(remindButton);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('reminder-preset-tomorrow')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('save-activity-appbar-button')));
      await tester.pumpAndSettle();

      final snackBarText = find.descendant(
        of: find.byType(SnackBar),
        matching: find.byType(Text),
      );
      expect(snackBarText, findsOneWidget);
      final message = tester.widget<Text>(snackBarText).data!;
      expect(message, contains('already passed'));
      expect(message, contains('Choose a future time'));
      expect(message, isNot(contains('\u2014')));
    },
  );
}
