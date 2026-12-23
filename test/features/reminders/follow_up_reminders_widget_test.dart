import 'dart:async';

import 'package:attenlume/app/theme/app_theme.dart';
import 'package:attenlume/data/local_database/database_provider.dart';
import 'package:attenlume/data/repositories/activity_repository.dart';
import 'package:attenlume/data/repositories/conference_repository.dart';
import 'package:attenlume/data/repositories/repository_providers.dart';
import 'package:attenlume/domain/models/activity.dart';
import 'package:attenlume/domain/models/conference.dart';
import 'package:attenlume/domain/models/enums.dart';
import 'package:attenlume/domain/services/capture_settings.dart';
import 'package:attenlume/domain/services/crash_recovery_service.dart';
import 'package:attenlume/domain/services/device_timezone.dart';
import 'package:attenlume/domain/services/follow_up_reminder.dart';
import 'package:attenlume/domain/services/follow_up_reminder_scheduler.dart';
import 'package:attenlume/features/activities/activity_editor_screen.dart';
import 'package:attenlume/features/capture/recording_providers.dart';
import 'package:attenlume/features/conferences/activity_detail_sheet.dart';
import 'package:attenlume/features/conferences/conference_home_screen.dart';
import 'package:attenlume/features/reminders/follow_up_reminder_gate.dart';
import 'package:attenlume/features/reminders/follow_up_reminder_picker.dart';
import 'package:attenlume/features/reminders/follow_up_reminder_providers.dart';
import 'package:attenlume/features/shortcuts/shortcut_providers.dart';
import 'package:attenlume/platform/notifications/local_follow_up_reminder_scheduler.dart';
import 'package:flutter/material.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:timezone/timezone.dart' as tz;

import '../../fixtures/fixtures.dart';

class _WidgetFakeScheduler implements FollowUpReminderScheduler {
  ReminderScheduleStatus status = ReminderScheduleStatus.scheduled;
  bool? permission = true;
  int permissionRequestCount = 0;
  final scheduled = <Activity>[];
  final cancelled = <String>[];
  final requestPermissionFlags = <bool>[];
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
  Future<bool?> requestPermission() async {
    permissionRequestCount++;
    return permission;
  }

  @override
  Future<ReminderScheduleStatus> schedule(
    Activity activity, {
    bool requestPermission = false,
  }) async {
    requestPermissionFlags.add(requestPermission);
    scheduled.add(activity);
    return status;
  }

  @override
  Future<void> cancel(String activityId) async {
    cancelled.add(activityId);
  }

  @override
  Future<ReminderScheduleStatus> scheduleTopUp(DateTime whenUtc) async =>
      status;

  @override
  Future<void> cancelTopUp() async {}

  @override
  Future<Set<String>?> pendingActivityIds() async => null;

  Future<void> dispose() => _taps.close();
}

class _ResumeFakeScheduler implements FollowUpReminderScheduler {
  bool? permission = false;
  int hasPermissionCalls = 0;
  final requestPermissionFlags = <bool>[];
  final activeScheduledIds = <String>{};
  Completer<void>? scheduleStarted;
  Completer<void>? releaseSchedule;
  final _taps = StreamController<FollowUpNotificationTap>.broadcast();

  @override
  Future<void> initialize() async {}

  @override
  Stream<FollowUpNotificationTap> get taps => _taps.stream;

  @override
  Future<FollowUpNotificationTap?> takeInitialTap() async => null;

  @override
  Future<bool?> hasPermission() async {
    hasPermissionCalls++;
    return permission;
  }

  @override
  Future<bool?> requestPermission() async {
    requestPermissionFlags.add(true);
    return permission;
  }

  @override
  Future<ReminderScheduleStatus> schedule(
    Activity activity, {
    bool requestPermission = false,
  }) async {
    requestPermissionFlags.add(requestPermission);
    final started = scheduleStarted;
    if (started != null && !started.isCompleted) {
      started.complete();
    }
    final release = releaseSchedule;
    if (release != null) {
      await release.future;
    }
    if (permission != true) {
      activeScheduledIds.remove(activity.id);
      return ReminderScheduleStatus.permissionDenied;
    }
    activeScheduledIds.add(activity.id);
    return ReminderScheduleStatus.scheduled;
  }

  @override
  Future<void> cancel(String activityId) async {
    activeScheduledIds.remove(activityId);
  }

  @override
  Future<ReminderScheduleStatus> scheduleTopUp(DateTime whenUtc) async =>
      permission == true
      ? ReminderScheduleStatus.scheduled
      : ReminderScheduleStatus.permissionDenied;

  @override
  Future<void> cancelTopUp() async {}

  @override
  Future<Set<String>?> pendingActivityIds() async =>
      Set<String>.of(activeScheduledIds);

  Future<void> dispose() => _taps.close();
}

class _MutableTimezoneService extends DeviceTimezoneService {
  _MutableTimezoneService(this.current);

  String current;

  @override
  Future<String> detectTimezone() async => current;
}

class _DelayedTimezoneService extends DeviceTimezoneService {
  final completer = Completer<String>();

  @override
  Future<String> detectTimezone() => completer.future;
}

class _RecordingNotificationsPlugin extends Fake
    implements FlutterLocalNotificationsPlugin {
  DidReceiveNotificationResponseCallback? onResponse;
  NotificationAppLaunchDetails? launchDetails;
  final scheduledCalls =
      <
        ({
          int id,
          tz.TZDateTime scheduledDate,
          NotificationDetails notificationDetails,
          AndroidScheduleMode androidScheduleMode,
          String? title,
          String? body,
          String? payload,
        })
      >[];

  @override
  Future<bool?> initialize({
    required InitializationSettings settings,
    DidReceiveNotificationResponseCallback? onDidReceiveNotificationResponse,
    DidReceiveBackgroundNotificationResponseCallback?
    onDidReceiveBackgroundNotificationResponse,
  }) async {
    onResponse = onDidReceiveNotificationResponse;
    return true;
  }

  @override
  Future<NotificationAppLaunchDetails?>
  getNotificationAppLaunchDetails() async => launchDetails;

  @override
  Future<void> zonedSchedule({
    required int id,
    required tz.TZDateTime scheduledDate,
    required NotificationDetails notificationDetails,
    required AndroidScheduleMode androidScheduleMode,
    String? title,
    String? body,
    String? payload,
    DateTimeComponents? matchDateTimeComponents,
  }) async {
    scheduledCalls.add((
      id: id,
      scheduledDate: scheduledDate,
      notificationDetails: notificationDetails,
      androidScheduleMode: androidScheduleMode,
      title: title,
      body: body,
      payload: payload,
    ));
  }

  @override
  Future<void> cancel({required int id, String? tag}) async {}

  @override
  Future<List<PendingNotificationRequest>>
  pendingNotificationRequests() async => const [];

  @override
  Future<List<ActiveNotification>> getActiveNotifications() async => const [];
}

class _GatedConferenceRepository extends ConferenceRepository {
  _GatedConferenceRepository(super.db);

  final getStarted = Completer<void>();
  final releaseGet = Completer<void>();

  @override
  Future<Conference?> get(String id) async {
    if (!getStarted.isCompleted) {
      getStarted.complete();
    }
    await releaseGet.future;
    return super.get(id);
  }
}

class _DoneAfterSetActivityRepository extends ActivityRepository {
  _DoneAfterSetActivityRepository(super.db);

  @override
  Future<void> setFollowUpReminder(String id, DateTime? reminderUtc) async {
    await super.setFollowUpReminder(id, reminderUtc);
    await super.markFollowUpDone(id, done: true);
  }
}

class _RecordingNavigatorObserver extends NavigatorObserver {
  final pushedPageRoutes = <Route<dynamic>>[];

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didPush(route, previousRoute);
    if (previousRoute != null && route is MaterialPageRoute<dynamic>) {
      pushedPageRoutes.add(route);
    }
  }
}

class _StartupTapFakeScheduler implements FollowUpReminderScheduler {
  FollowUpNotificationTap? pendingInitialTap;
  final events = <String>[];
  Completer<void>? scheduleStarted;
  Completer<void>? releaseSchedule;
  final _taps = StreamController<FollowUpNotificationTap>.broadcast();

  void emitLiveTap(
    FollowUpNotificationTap tap, {
    bool alsoUpdateInitialIntent = false,
  }) {
    if (alsoUpdateInitialIntent) {
      pendingInitialTap = tap;
    }
    _taps.add(tap);
  }

  @override
  Future<void> initialize() async {}

  @override
  Stream<FollowUpNotificationTap> get taps => _taps.stream;

  @override
  Future<FollowUpNotificationTap?> takeInitialTap() async {
    events.add('takeInitialTap');
    final tap = pendingInitialTap;
    pendingInitialTap = null;
    return tap;
  }

  @override
  Future<bool?> hasPermission() async => true;

  @override
  Future<bool?> requestPermission() async => true;

  @override
  Future<ReminderScheduleStatus> schedule(
    Activity activity, {
    bool requestPermission = false,
  }) async {
    events.add('schedule:${activity.id}');
    final started = scheduleStarted;
    if (started != null && !started.isCompleted) {
      started.complete();
    }
    final release = releaseSchedule;
    if (release != null) {
      await release.future;
    }
    return ReminderScheduleStatus.scheduled;
  }

  @override
  Future<void> cancel(String activityId) async {
    events.add('cancel:$activityId');
  }

  @override
  Future<ReminderScheduleStatus> scheduleTopUp(DateTime whenUtc) async {
    events.add('scheduleTopUp:${whenUtc.toUtc().toIso8601String()}');
    return ReminderScheduleStatus.scheduled;
  }

  @override
  Future<void> cancelTopUp() async {
    events.add('cancelTopUp');
  }

  @override
  Future<Set<String>?> pendingActivityIds() async => null;

  Future<void> dispose() => _taps.close();
}

/// Holds archive until [gate] completes, so a test can leave the screen
/// while the change is still saving (Codex review round 19).
class _GatedArchiveRepository extends ConferenceRepository {
  _GatedArchiveRepository(super.db);

  final gate = Completer<void>();

  @override
  Future<void> archive(String id) async {
    await gate.future;
    await super.archive(id);
  }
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
    'P3-05 FR-ACT-08 archiving still cancels reminders when the screen closes mid-save',
    (tester) async {
      final conf = await t.conference();
      final act = await t.activities.create(
        conferenceId: conf.id,
        typeId: builtinTypeId('business_conversation'),
        title: 'Archive mid-save',
        followUpText: 'Send the deck',
        followUpReminderUtc: fixedNow.add(const Duration(days: 1)),
      );
      final repo = _GatedArchiveRepository(t.db);
      final showScreen = ValueNotifier<bool>(true);
      addTearDown(showScreen.dispose);

      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appDatabaseProvider.overrideWithValue(t.db),
            conferenceRepositoryProvider.overrideWithValue(repo),
            activityRepositoryProvider.overrideWithValue(t.activities),
            mediaAssetRepositoryProvider.overrideWithValue(t.media),
            plannedSessionRepositoryProvider.overrideWithValue(
              t.plannedSessions,
            ),
            capturePlatformProvider.overrideWithValue(CapturePlatform.android),
            mediaFreeBytesProvider.overrideWith((ref) async => null),
            followUpClockProvider.overrideWithValue(() => fixedNow),
            followUpTimezoneProvider.overrideWith(
              (ref) async => 'Europe/London',
            ),
            followUpReminderSchedulerProvider.overrideWithValue(scheduler),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: ValueListenableBuilder<bool>(
              valueListenable: showScreen,
              builder: (_, show, _) => show
                  ? ConferenceHomeScreen(conferenceId: conf.id)
                  : const Scaffold(body: Text('Elsewhere')),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('conference-menu-button')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Archive conference'));
      await tester.pump();

      // The user leaves while the archive is still saving.
      showScreen.value = false;
      await tester.pumpAndSettle();
      expect(find.byType(ConferenceHomeScreen), findsNothing);

      scheduler.cancelled.clear();
      repo.gate.complete();
      await tester.pumpAndSettle();

      expect((await t.conferences.get(conf.id))!.isArchived, isTrue);
      expect(scheduler.cancelled, contains(act.id));
    },
  );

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

      // Setting a reminder clears any delivered alert first (round 17), so
      // count only what marking done cancels.
      final cancelledBeforeDone = scheduler.cancelled.length;
      await tester.tap(find.byKey(const Key('follow-up-mark-done-button')));
      await tester.pumpAndSettle();

      expect(scheduler.cancelled.skip(cancelledBeforeDone), [act.id]);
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

  testWidgets(
    'P3-05 FR-ACT-08 FollowUpReminderGate reschedules pending reminders on resume once permission is granted without prompting',
    (tester) async {
      addTearDown(
        () => tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        ),
      );

      final gateScheduler = _ResumeFakeScheduler()..permission = false;
      addTearDown(gateScheduler.dispose);

      final conf = await t.conference();
      final act = await t.activities.create(
        conferenceId: conf.id,
        typeId: builtinTypeId('business_conversation'),
        title: 'Coffee chat',
        contactName: 'Sam Sample',
        followUpText: 'Send notes',
        followUpReminderUtc: DateTime.utc(2026, 11, 5, 9, 0),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appDatabaseProvider.overrideWithValue(t.db),
            conferenceRepositoryProvider.overrideWithValue(t.conferences),
            activityRepositoryProvider.overrideWithValue(t.activities),
            mediaAssetRepositoryProvider.overrideWithValue(t.media),
            plannedSessionRepositoryProvider.overrideWithValue(
              t.plannedSessions,
            ),
            followUpClockProvider.overrideWithValue(() => fixedNow),
            followUpReminderSchedulerProvider.overrideWithValue(gateScheduler),
          ],
          child: const MaterialApp(
            home: FollowUpReminderGate(child: SizedBox.shrink()),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Startup ran once without prompting; denied permission left nothing scheduled.
      expect(gateScheduler.requestPermissionFlags, [false]);
      expect(gateScheduler.activeScheduledIds, isEmpty);
      expect(gateScheduler.hasPermissionCalls, 0);

      // Resuming while still denied checks permission without prompting or rescheduling.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();

      expect(gateScheduler.hasPermissionCalls, 1);
      expect(gateScheduler.activeScheduledIds, isEmpty);
      expect(gateScheduler.requestPermissionFlags, [false]);

      // Flipping permission to granted and resuming reschedules without prompting.
      gateScheduler.permission = true;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();

      expect(gateScheduler.hasPermissionCalls, 2);
      expect(gateScheduler.activeScheduledIds, {act.id});
      expect(gateScheduler.requestPermissionFlags, everyElement(isFalse));
      expect(gateScheduler.requestPermissionFlags, hasLength(2));

      // Resuming goes through the coordinator's lock, so a concurrent markDone
      // runs after the in-flight reschedule and cancels the reminder cleanly.
      final started = Completer<void>();
      final release = Completer<void>();
      gateScheduler
        ..scheduleStarted = started
        ..releaseSchedule = release;

      final container = ProviderScope.containerOf(
        tester.element(find.byType(FollowUpReminderGate)),
      );
      final coordinator = container.read(followUpReminderCoordinatorProvider);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      await started.future;

      final markDoneFuture = coordinator.markDone(act.id);
      release.complete();
      await markDoneFuture;
      await tester.pumpAndSettle();

      expect(gateScheduler.activeScheduledIds, isEmpty);
      expect(gateScheduler.requestPermissionFlags, everyElement(isFalse));
    },
  );

  testWidgets(
    'P3-05 FR-ACT-08 custom reminder picker clamps initial date for reminder ten years ahead',
    (tester) async {
      final nowUtc = DateTime.utc(2026, 11, 4, 10, 0);
      final farFutureReminderUtc = DateTime.utc(2036, 11, 4, 14, 30);
      DateTime? picked;

      await tester.pumpWidget(
        wrap(
          tester: tester,
          child: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                key: const Key('open-picker-far-future'),
                onPressed: () async {
                  picked = await showFollowUpReminderPicker(
                    context,
                    nowUtc: nowUtc,
                    timezone: 'Europe/London',
                    currentReminderUtc: farFutureReminderUtc,
                  );
                },
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('open-picker-far-future')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('reminder-preset-custom')));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      final calendar = tester.widget<CalendarDatePicker>(
        find.byType(CalendarDatePicker),
      );
      expect(calendar.firstDate, DateTime(2026, 11, 4));
      expect(calendar.lastDate, DateTime(2031, 11, 4));
      expect(calendar.initialDate, DateTime(2031, 11, 4));

      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();

      expect(picked, DateTime.utc(2031, 11, 4, 14, 30));
    },
  );

  testWidgets(
    'P3-05 FR-ACT-08 custom reminder picker rejects nonexistent spring-forward time and does not save',
    (tester) async {
      // 2027-03-27 00:30 UTC == 2027-03-27 00:30 GMT in Europe/London, so the
      // default initial time (now + 1h) is 01:30 and March 2027 opens first.
      final springNow = DateTime.utc(2027, 3, 27, 0, 30);
      final conf = await t.conference();
      final act = await t.activities.create(
        conferenceId: conf.id,
        typeId: builtinTypeId('business_conversation'),
        title: 'Spring forward chat',
        followUpText: 'Follow up after DST change',
      );
      final summary = (await t.activities.getSummary(act.id))!;

      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appDatabaseProvider.overrideWithValue(t.db),
            conferenceRepositoryProvider.overrideWithValue(t.conferences),
            activityRepositoryProvider.overrideWithValue(t.activities),
            mediaAssetRepositoryProvider.overrideWithValue(t.media),
            plannedSessionRepositoryProvider.overrideWithValue(
              t.plannedSessions,
            ),
            capturePlatformProvider.overrideWithValue(CapturePlatform.android),
            mediaFreeBytesProvider.overrideWith((ref) async => null),
            followUpClockProvider.overrideWithValue(() => springNow),
            followUpTimezoneProvider.overrideWith(
              (ref) async => 'Europe/London',
            ),
            followUpReminderSchedulerProvider.overrideWithValue(scheduler),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: Scaffold(
              body: ActivityDetailSheet(
                summary: summary,
                timezone: 'Europe/London',
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final remindButton = find.byKey(const Key('follow-up-remind-me-button'));
      await tester.ensureVisible(remindButton);
      await tester.pumpAndSettle();
      await tester.tap(remindButton);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('reminder-preset-custom')));
      await tester.pumpAndSettle();

      // Pick Sunday 28 March 2027, 01:30 (skipped when clocks spring forward).
      await tester.tap(find.text('28'));
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();

      const expectedMessage =
          'That time does not exist on that day because the clocks go forward. '
          'Please choose another time.';
      expect(find.text(expectedMessage), findsOneWidget);
      expect(expectedMessage, isNot(contains('\u2014')));
      // Sheet stays open and nothing is saved or scheduled.
      expect(find.byKey(const Key('reminder-preset-custom')), findsOneWidget);
      expect((await t.activities.get(act.id))!.followUpReminderUtc, isNull);
      expect(scheduler.scheduled, isEmpty);
    },
  );

  testWidgets(
    'P3-05 FR-ACT-08 FollowUpReminderGate refreshes followUpTimezoneProvider and reschedules in new timezone on resume',
    (tester) async {
      addTearDown(
        () => tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        ),
      );

      final tzService = _MutableTimezoneService('America/New_York');
      final plugin = _RecordingNotificationsPlugin();
      var permitted = true;
      final realScheduler = LocalFollowUpReminderScheduler(
        plugin: plugin,
        permissionCheck: ({required requestPermission}) async => permitted,
        clock: () => fixedNow,
      );
      addTearDown(realScheduler.dispose);

      final conf = await t.conference();
      await t.activities.create(
        conferenceId: conf.id,
        typeId: builtinTypeId('business_conversation'),
        title: 'Travel chat',
        contactName: 'Sam Sample',
        followUpText: 'Send summary',
        followUpReminderUtc: DateTime.utc(2026, 11, 5, 14, 0),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appDatabaseProvider.overrideWithValue(t.db),
            conferenceRepositoryProvider.overrideWithValue(t.conferences),
            activityRepositoryProvider.overrideWithValue(t.activities),
            mediaAssetRepositoryProvider.overrideWithValue(t.media),
            plannedSessionRepositoryProvider.overrideWithValue(
              t.plannedSessions,
            ),
            followUpClockProvider.overrideWithValue(() => fixedNow),
            deviceTimezoneServiceProvider.overrideWithValue(tzService),
            followUpReminderSchedulerProvider.overrideWithValue(realScheduler),
          ],
          child: MaterialApp(
            home: FollowUpReminderGate(
              child: Consumer(
                builder: (context, ref, _) => Text(
                  ref.watch(followUpTimezoneProvider).asData?.value ??
                      'loading',
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final container = ProviderScope.containerOf(
        tester.element(find.byType(FollowUpReminderGate)),
      );

      expect(find.text('America/New_York'), findsOneWidget);
      expect(
        await container.read(followUpTimezoneProvider.future),
        'America/New_York',
      );
      expect(plugin.scheduledCalls, hasLength(1));
      expect(plugin.scheduledCalls.single.scheduledDate.isUtc, isTrue);
      expect(plugin.scheduledCalls.single.scheduledDate.location, tz.UTC);
      expect(
        plugin.scheduledCalls.single.scheduledDate.isAtSameMomentAs(
          DateTime.utc(2026, 11, 5, 14, 0),
        ),
        isTrue,
      );

      tzService.current = 'Asia/Tokyo';
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();

      expect(find.text('Asia/Tokyo'), findsOneWidget);
      expect(
        await container.read(followUpTimezoneProvider.future),
        'Asia/Tokyo',
      );
      expect(plugin.scheduledCalls, hasLength(2));
      expect(plugin.scheduledCalls.last.scheduledDate.isUtc, isTrue);
      expect(plugin.scheduledCalls.last.scheduledDate.location, tz.UTC);
      expect(
        plugin.scheduledCalls.last.scheduledDate.isAtSameMomentAs(
          DateTime.utc(2026, 11, 5, 14, 0),
        ),
        isTrue,
      );

      // Timezone still refreshes on resume even when notifications are off.
      permitted = false;
      tzService.current = 'Pacific/Auckland';
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();

      expect(find.text('Pacific/Auckland'), findsOneWidget);
      expect(
        await container.read(followUpTimezoneProvider.future),
        'Pacific/Auckland',
      );
    },
  );

  testWidgets(
    'P3-05 FR-ACT-08 ConferenceHomeScreen refreshes notifications-off indicator on resume in both directions without prompting',
    (tester) async {
      addTearDown(
        () => tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        ),
      );
      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final resumeScheduler = _ResumeFakeScheduler()..permission = false;
      addTearDown(resumeScheduler.dispose);

      final conf = await t.conference();
      await t.activities.create(
        conferenceId: conf.id,
        typeId: builtinTypeId('business_conversation'),
        title: 'Coffee chat',
        contactName: 'Sam Sample',
        followUpText: 'Share slides',
        followUpReminderUtc: DateTime.utc(2026, 11, 5, 9, 0),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appDatabaseProvider.overrideWithValue(t.db),
            conferenceRepositoryProvider.overrideWithValue(t.conferences),
            activityRepositoryProvider.overrideWithValue(t.activities),
            mediaAssetRepositoryProvider.overrideWithValue(t.media),
            plannedSessionRepositoryProvider.overrideWithValue(
              t.plannedSessions,
            ),
            capturePlatformProvider.overrideWithValue(CapturePlatform.android),
            mediaFreeBytesProvider.overrideWith((ref) async => null),
            followUpClockProvider.overrideWithValue(() => fixedNow),
            followUpTimezoneProvider.overrideWith(
              (ref) async => 'Europe/London',
            ),
            followUpReminderSchedulerProvider.overrideWithValue(
              resumeScheduler,
            ),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: ConferenceHomeScreen(conferenceId: conf.id),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('follow-ups-notifications-off-notice')),
        findsOneWidget,
      );
      expect(resumeScheduler.requestPermissionFlags, isEmpty);
      final initialCalls = resumeScheduler.hasPermissionCalls;

      // Off -> on hides the warning without prompting.
      resumeScheduler.permission = true;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('follow-ups-notifications-off-notice')),
        findsNothing,
      );
      expect(resumeScheduler.requestPermissionFlags, isEmpty);
      expect(resumeScheduler.hasPermissionCalls, greaterThan(initialCalls));
      final afterEnableCalls = resumeScheduler.hasPermissionCalls;

      // On -> off shows the warning again without prompting.
      resumeScheduler.permission = false;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('follow-ups-notifications-off-notice')),
        findsOneWidget,
      );
      expect(resumeScheduler.requestPermissionFlags, isEmpty);
      expect(resumeScheduler.hasPermissionCalls, greaterThan(afterEnableCalls));
    },
  );

  testWidgets(
    'P3-05 FR-ACT-08 ActivityEditorScreen does not throw when disposed while conference get is pending',
    (tester) async {
      final gatedConfRepo = _GatedConferenceRepository(t.db);
      final conf = await t.conference();

      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appDatabaseProvider.overrideWithValue(t.db),
            conferenceRepositoryProvider.overrideWithValue(gatedConfRepo),
            activityRepositoryProvider.overrideWithValue(t.activities),
            mediaAssetRepositoryProvider.overrideWithValue(t.media),
            plannedSessionRepositoryProvider.overrideWithValue(
              t.plannedSessions,
            ),
            capturePlatformProvider.overrideWithValue(CapturePlatform.android),
            mediaFreeBytesProvider.overrideWith((ref) async => null),
            followUpClockProvider.overrideWithValue(() => fixedNow),
            followUpTimezoneProvider.overrideWith(
              (ref) async => 'Europe/London',
            ),
            followUpReminderSchedulerProvider.overrideWithValue(scheduler),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: Scaffold(
              body: Builder(
                builder: (context) => ElevatedButton(
                  key: const Key('open-gated-editor'),
                  onPressed: () {
                    Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) =>
                            ActivityEditorScreen(conferenceId: conf.id),
                      ),
                    );
                  },
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('open-gated-editor')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      await gatedConfRepo.getStarted.future;

      // Pop and dispose ActivityEditorScreen while confRepo.get is still pending.
      Navigator.of(tester.element(find.byType(ActivityEditorScreen))).pop();
      await tester.pumpAndSettle();

      gatedConfRepo.releaseGet.complete();
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.byType(ActivityEditorScreen), findsNothing);
    },
  );

  testWidgets(
    'P3-05 FR-ACT-08 ActivityEditorScreen waits for delayed device timezone before opening reminder picker',
    (tester) async {
      final delayedTz = _DelayedTimezoneService();
      final conf = await t.conference();

      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appDatabaseProvider.overrideWithValue(t.db),
            conferenceRepositoryProvider.overrideWithValue(t.conferences),
            activityRepositoryProvider.overrideWithValue(t.activities),
            mediaAssetRepositoryProvider.overrideWithValue(t.media),
            plannedSessionRepositoryProvider.overrideWithValue(
              t.plannedSessions,
            ),
            capturePlatformProvider.overrideWithValue(CapturePlatform.android),
            mediaFreeBytesProvider.overrideWith((ref) async => null),
            followUpClockProvider.overrideWithValue(() => fixedNow),
            deviceTimezoneServiceProvider.overrideWithValue(delayedTz),
            followUpReminderSchedulerProvider.overrideWithValue(scheduler),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: ActivityEditorScreen(conferenceId: conf.id),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('activity-follow-up-field')),
        'Send slides',
      );
      await tester.pumpAndSettle();

      final remindButton = find.byKey(const Key('follow-up-remind-me-button'));
      await tester.ensureVisible(remindButton);
      await tester.tap(remindButton);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.byKey(const Key('reminder-preset-tomorrow')), findsNothing);

      delayedTz.completer.complete('Asia/Tokyo');
      await tester.pumpAndSettle();

      expect(find.text('Times are in Asia/Tokyo.'), findsOneWidget);
      expect(find.text('Times are in Europe/London.'), findsNothing);

      await tester.tap(find.byKey(const Key('reminder-preset-tomorrow')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('save-activity-appbar-button')));
      await tester.pumpAndSettle();

      expect(scheduler.scheduled, hasLength(1));
      expect(
        scheduler.scheduled.single.followUpReminderUtc,
        DateTime.utc(2026, 11, 5, 0, 0),
      );
    },
  );

  testWidgets(
    'P3-05 FR-ACT-08 ActivityDetailSheet waits for delayed device timezone before opening reminder picker',
    (tester) async {
      final delayedTz = _DelayedTimezoneService();
      final conf = await t.conference();
      final act = await t.activities.create(
        conferenceId: conf.id,
        typeId: builtinTypeId('business_conversation'),
        title: 'Stand chat',
        followUpText: 'Email notes',
      );
      final summary = (await t.activities.getSummary(act.id))!;

      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appDatabaseProvider.overrideWithValue(t.db),
            conferenceRepositoryProvider.overrideWithValue(t.conferences),
            activityRepositoryProvider.overrideWithValue(t.activities),
            mediaAssetRepositoryProvider.overrideWithValue(t.media),
            plannedSessionRepositoryProvider.overrideWithValue(
              t.plannedSessions,
            ),
            capturePlatformProvider.overrideWithValue(CapturePlatform.android),
            mediaFreeBytesProvider.overrideWith((ref) async => null),
            followUpClockProvider.overrideWithValue(() => fixedNow),
            deviceTimezoneServiceProvider.overrideWithValue(delayedTz),
            followUpReminderSchedulerProvider.overrideWithValue(scheduler),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: Scaffold(
              body: ActivityDetailSheet(
                summary: summary,
                timezone: 'Europe/London',
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('follow-up-remind-me-button')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.byKey(const Key('reminder-preset-tomorrow')), findsNothing);

      delayedTz.completer.complete('Asia/Tokyo');
      await tester.pumpAndSettle();

      expect(find.text('Times are in Asia/Tokyo.'), findsOneWidget);

      await tester.tap(find.byKey(const Key('reminder-preset-tomorrow')));
      await tester.pumpAndSettle();

      expect(
        (await t.activities.get(act.id))!.followUpReminderUtc,
        DateTime.utc(2026, 11, 5, 0, 0),
      );
    },
  );

  testWidgets(
    'P3-05 FR-ACT-08 ActivityEditorScreen does not open picker or throw when disposed while waiting for timezone',
    (tester) async {
      final delayedTz = _DelayedTimezoneService();
      final conf = await t.conference();

      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appDatabaseProvider.overrideWithValue(t.db),
            conferenceRepositoryProvider.overrideWithValue(t.conferences),
            activityRepositoryProvider.overrideWithValue(t.activities),
            mediaAssetRepositoryProvider.overrideWithValue(t.media),
            plannedSessionRepositoryProvider.overrideWithValue(
              t.plannedSessions,
            ),
            capturePlatformProvider.overrideWithValue(CapturePlatform.android),
            mediaFreeBytesProvider.overrideWith((ref) async => null),
            followUpClockProvider.overrideWithValue(() => fixedNow),
            deviceTimezoneServiceProvider.overrideWithValue(delayedTz),
            followUpReminderSchedulerProvider.overrideWithValue(scheduler),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: Scaffold(
              body: Builder(
                builder: (context) => ElevatedButton(
                  key: const Key('open-tz-editor'),
                  onPressed: () {
                    Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) =>
                            ActivityEditorScreen(conferenceId: conf.id),
                      ),
                    );
                  },
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('open-tz-editor')));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('activity-follow-up-field')),
        'Send slides',
      );
      await tester.pumpAndSettle();

      final remindButton = find.byKey(const Key('follow-up-remind-me-button'));
      await tester.ensureVisible(remindButton);
      await tester.tap(remindButton);
      await tester.pump();

      Navigator.of(tester.element(find.byType(ActivityEditorScreen))).pop();
      await tester.pumpAndSettle();

      delayedTz.completer.complete('Asia/Tokyo');
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('reminder-preset-tomorrow')), findsNothing);
    },
  );

  testWidgets(
    'P3-05 FR-ACT-08 ActivityDetailSheet reports saved without alert when conference is archived',
    (tester) async {
      final conf = await t.conference();
      final act = await t.activities.create(
        conferenceId: conf.id,
        typeId: builtinTypeId('business_conversation'),
        title: 'Stand chat',
        followUpText: 'Send link',
      );
      await t.conferences.archive(conf.id);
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
      expect(scheduler.scheduled, isEmpty);
      expect(scheduler.cancelled, [act.id]);

      final snackBarText = find.descendant(
        of: find.byType(SnackBar),
        matching: find.byType(Text),
      );
      expect(snackBarText, findsOneWidget);
      final message = tester.widget<Text>(snackBarText).data!;
      expect(message, contains('Reminder saved'));
      expect(message, contains('no alert'));
      expect(message, contains('the conference is archived'));
      expect(message, isNot(contains('\u2014')));
    },
  );

  testWidgets(
    'P3-05 FR-ACT-08 ActivityEditorScreen reports saved without alert when conference is archived',
    (tester) async {
      final conf = await t.conference();
      await t.conferences.archive(conf.id);

      await tester.pumpWidget(
        wrap(
          tester: tester,
          child: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                key: const Key('open-archived-editor'),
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

      await tester.tap(find.byKey(const Key('open-archived-editor')));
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

      final activities = await t.activities.listForConference(conf.id);
      expect(activities, hasLength(1));
      expect(
        activities.single.followUpReminderUtc,
        DateTime.utc(2026, 11, 5, 9, 0),
      );
      expect(scheduler.scheduled, isEmpty);
      expect(scheduler.cancelled, [activities.single.id]);

      final snackBarText = find.descendant(
        of: find.byType(SnackBar),
        matching: find.byType(Text),
      );
      expect(snackBarText, findsOneWidget);
      final message = tester.widget<Text>(snackBarText).data!;
      expect(message, contains('Reminder saved'));
      expect(message, contains('no alert'));
      expect(message, contains('the conference is archived'));
      expect(message, isNot(contains('\u2014')));
    },
  );

  testWidgets(
    'P3-05 FR-ACT-08 ActivityDetailSheet reports saved without alert when follow-up is marked done concurrently',
    (tester) async {
      final conf = await t.conference();
      final act = await t.activities.create(
        conferenceId: conf.id,
        typeId: builtinTypeId('business_conversation'),
        title: 'Stand chat',
        followUpText: 'Send link',
      );
      final summary = (await t.activities.getSummary(act.id))!;

      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appDatabaseProvider.overrideWithValue(t.db),
            conferenceRepositoryProvider.overrideWithValue(t.conferences),
            activityRepositoryProvider.overrideWithValue(
              _DoneAfterSetActivityRepository(t.db),
            ),
            mediaAssetRepositoryProvider.overrideWithValue(t.media),
            plannedSessionRepositoryProvider.overrideWithValue(
              t.plannedSessions,
            ),
            capturePlatformProvider.overrideWithValue(CapturePlatform.android),
            mediaFreeBytesProvider.overrideWith((ref) async => null),
            followUpClockProvider.overrideWithValue(() => fixedNow),
            followUpTimezoneProvider.overrideWith(
              (ref) async => 'Europe/London',
            ),
            followUpReminderSchedulerProvider.overrideWithValue(scheduler),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: Scaffold(
              body: ActivityDetailSheet(
                summary: summary,
                timezone: 'Europe/London',
              ),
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
      expect(scheduler.scheduled, isEmpty);
      expect(scheduler.cancelled, [act.id]);

      final snackBarText = find.descendant(
        of: find.byType(SnackBar),
        matching: find.byType(Text),
      );
      expect(snackBarText, findsOneWidget);
      final message = tester.widget<Text>(snackBarText).data!;
      expect(message, contains('Reminder saved'));
      expect(message, contains('no alert'));
      expect(message, contains('marked done'));
      expect(message, isNot(contains('\u2014')));
    },
  );

  testWidgets(
    'P3-05 FR-ACT-08 ActivityEditorScreen preserves reminder and done state changed behind editor when saving unrelated field',
    (tester) async {
      final conf = await t.conference();
      final originalReminder = DateTime.utc(2026, 11, 5, 9, 0);
      final newerReminder = DateTime.utc(2026, 11, 8, 14, 0);
      final act = await t.activities.create(
        conferenceId: conf.id,
        typeId: builtinTypeId('business_conversation'),
        title: 'Original title',
        followUpText: 'Email slides',
        followUpReminderUtc: originalReminder,
        followUpDone: false,
      );

      Activity? popped;
      await tester.pumpWidget(
        wrap(
          tester: tester,
          child: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                key: const Key('open-edit-preserve-done'),
                onPressed: () async {
                  popped = await Navigator.of(context).push<Activity>(
                    MaterialPageRoute<Activity>(
                      builder: (_) => ActivityEditorScreen(activityId: act.id),
                    ),
                  );
                },
                child: const Text('Edit'),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('open-edit-preserve-done')));
      await tester.pumpAndSettle();

      final container = ProviderScope.containerOf(
        tester.element(find.byType(ActivityEditorScreen)),
      );
      final coordinator = container.read(followUpReminderCoordinatorProvider);
      await coordinator.setReminder(act.id, newerReminder);
      await coordinator.markDone(act.id);

      scheduler.scheduled.clear();
      scheduler.cancelled.clear();
      scheduler.requestPermissionFlags.clear();

      await tester.enterText(
        find.byKey(const Key('activity-title-field')),
        'Updated title',
      );
      await tester.tap(find.byKey(const Key('save-activity-appbar-button')));
      await tester.pumpAndSettle();

      final stored = (await t.activities.get(act.id))!;
      expect(stored.title, 'Updated title');
      expect(stored.followUpReminderUtc, newerReminder);
      expect(stored.followUpDone, isTrue);
      expect(popped?.title, 'Updated title');
      expect(popped?.followUpReminderUtc, newerReminder);
      expect(popped?.followUpDone, isTrue);
      expect(scheduler.scheduled, isEmpty);
      expect(scheduler.cancelled, contains(act.id));
    },
  );

  testWidgets(
    'P3-05 FR-ACT-08 ActivityEditorScreen preserves updated reminder time changed behind editor and syncs scheduling from stored row',
    (tester) async {
      final conf = await t.conference();
      final originalReminder = DateTime.utc(2026, 11, 5, 9, 0);
      final newerReminder = DateTime.utc(2026, 11, 9, 11, 30);
      final act = await t.activities.create(
        conferenceId: conf.id,
        typeId: builtinTypeId('business_conversation'),
        title: 'Original title',
        contactName: 'Sam Sample',
        followUpText: 'Email slides',
        followUpReminderUtc: originalReminder,
        followUpDone: false,
      );

      await tester.pumpWidget(
        wrap(
          tester: tester,
          child: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                key: const Key('open-edit-preserve-time'),
                onPressed: () {
                  Navigator.of(context).push<Activity>(
                    MaterialPageRoute<Activity>(
                      builder: (_) => ActivityEditorScreen(activityId: act.id),
                    ),
                  );
                },
                child: const Text('Edit'),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('open-edit-preserve-time')));
      await tester.pumpAndSettle();

      await t.activities.setFollowUpReminder(act.id, newerReminder);

      scheduler.scheduled.clear();
      scheduler.cancelled.clear();
      scheduler.requestPermissionFlags.clear();

      await tester.enterText(
        find.byKey(const Key('activity-title-field')),
        'Renamed chat',
      );
      await tester.tap(find.byKey(const Key('save-activity-appbar-button')));
      await tester.pumpAndSettle();

      final stored = (await t.activities.get(act.id))!;
      expect(stored.title, 'Renamed chat');
      expect(stored.followUpReminderUtc, newerReminder);
      expect(stored.followUpDone, isFalse);
      expect(scheduler.scheduled, hasLength(1));
      expect(scheduler.scheduled.single.followUpReminderUtc, newerReminder);
      expect(scheduler.scheduled.single.title, 'Renamed chat');
      expect(scheduler.requestPermissionFlags, [false]);
    },
  );

  testWidgets(
    'P3-05 FR-ACT-08 ActivityEditorScreen still clears stored reminder when follow-up text is cleared',
    (tester) async {
      final conf = await t.conference();
      final originalReminder = DateTime.utc(2026, 11, 5, 9, 0);
      final newerReminder = DateTime.utc(2026, 11, 9, 11, 30);
      final act = await t.activities.create(
        conferenceId: conf.id,
        typeId: builtinTypeId('business_conversation'),
        title: 'Original title',
        followUpText: 'Email slides',
        followUpReminderUtc: originalReminder,
        followUpDone: false,
      );

      await tester.pumpWidget(
        wrap(
          tester: tester,
          child: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                key: const Key('open-edit-clear-followup'),
                onPressed: () {
                  Navigator.of(context).push<Activity>(
                    MaterialPageRoute<Activity>(
                      builder: (_) => ActivityEditorScreen(activityId: act.id),
                    ),
                  );
                },
                child: const Text('Edit'),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('open-edit-clear-followup')));
      await tester.pumpAndSettle();

      await t.activities.setFollowUpReminder(act.id, newerReminder);
      await t.activities.markFollowUpDone(act.id, done: true);

      scheduler.scheduled.clear();
      scheduler.cancelled.clear();
      scheduler.requestPermissionFlags.clear();

      await tester.enterText(
        find.byKey(const Key('activity-follow-up-field')),
        '',
      );
      await tester.tap(find.byKey(const Key('save-activity-appbar-button')));
      await tester.pumpAndSettle();

      final stored = (await t.activities.get(act.id))!;
      expect(stored.followUpText, isNull);
      expect(stored.followUpReminderUtc, isNull);
      expect(stored.followUpDone, isFalse);
      expect(scheduler.scheduled, isEmpty);
      expect(scheduler.cancelled, contains(act.id));
    },
  );

  testWidgets(
    'P3-05 FR-ACT-08 ActivityEditorScreen reschedules notification text when privacy is toggled on and off',
    (tester) async {
      final conf = await t.conference();
      final reminderUtc = DateTime.utc(2026, 11, 5, 9, 0);
      final act = await t.activities.create(
        conferenceId: conf.id,
        typeId: builtinTypeId('business_conversation'),
        title: 'Confidential deal',
        contactName: 'Sam Sample',
        followUpText: 'Share contract terms',
        followUpReminderUtc: reminderUtc,
        isPrivate: false,
      );

      final recordingPlugin = _RecordingNotificationsPlugin();
      final localScheduler = LocalFollowUpReminderScheduler(
        plugin: recordingPlugin,
        permissionCheck: ({required requestPermission}) async => true,
        clock: () => fixedNow,
      );
      addTearDown(localScheduler.dispose);

      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appDatabaseProvider.overrideWithValue(t.db),
            conferenceRepositoryProvider.overrideWithValue(t.conferences),
            activityRepositoryProvider.overrideWithValue(t.activities),
            mediaAssetRepositoryProvider.overrideWithValue(t.media),
            plannedSessionRepositoryProvider.overrideWithValue(
              t.plannedSessions,
            ),
            capturePlatformProvider.overrideWithValue(CapturePlatform.android),
            mediaFreeBytesProvider.overrideWith((ref) async => null),
            followUpClockProvider.overrideWithValue(() => fixedNow),
            followUpTimezoneProvider.overrideWith(
              (ref) async => 'Europe/London',
            ),
            followUpReminderSchedulerProvider.overrideWithValue(localScheduler),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: Scaffold(
              body: Builder(
                builder: (context) => ElevatedButton(
                  key: const Key('open-privacy-editor'),
                  onPressed: () {
                    Navigator.of(context).push(
                      MaterialPageRoute<Activity>(
                        builder: (_) =>
                            ActivityEditorScreen(activityId: act.id),
                      ),
                    );
                  },
                  child: const Text('Edit'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Toggle false -> true and save.
      await tester.tap(find.byKey(const Key('open-privacy-editor')));
      await tester.pumpAndSettle();
      final privacySwitch = find.byKey(const Key('activity-privacy-switch'));
      await tester.ensureVisible(privacySwitch);
      await tester.tap(privacySwitch);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('save-activity-appbar-button')));
      await tester.pumpAndSettle();

      final privateStored = (await t.activities.get(act.id))!;
      expect(privateStored.isPrivate, isTrue);
      expect(privateStored.followUpReminderUtc, reminderUtc);
      expect(recordingPlugin.scheduledCalls, hasLength(1));
      final firstCall = recordingPlugin.scheduledCalls.single;
      expect(firstCall.id, followUpNotificationId(act.id));
      expect(firstCall.title, 'Follow-up reminder');
      expect(
        firstCall.body,
        'You have a follow-up due. Open Attenlume to see it.',
      );
      expect(
        decodeFollowUpPayload(firstCall.payload),
        FollowUpNotificationTap(conferenceId: conf.id, activityId: act.id),
      );
      expect(
        firstCall.notificationDetails.android?.visibility,
        NotificationVisibility.private,
      );

      // Re-open, toggle true -> false and save.
      await tester.tap(find.byKey(const Key('open-privacy-editor')));
      await tester.pumpAndSettle();
      final privacySwitchAgain = find.byKey(
        const Key('activity-privacy-switch'),
      );
      await tester.ensureVisible(privacySwitchAgain);
      await tester.tap(privacySwitchAgain);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('save-activity-appbar-button')));
      await tester.pumpAndSettle();

      final publicStored = (await t.activities.get(act.id))!;
      expect(publicStored.isPrivate, isFalse);
      expect(publicStored.followUpReminderUtc, reminderUtc);
      expect(recordingPlugin.scheduledCalls, hasLength(2));
      final secondCall = recordingPlugin.scheduledCalls.last;
      expect(secondCall.id, followUpNotificationId(act.id));
      expect(secondCall.title, 'Follow up: Sam Sample');
      expect(secondCall.body, 'Share contract terms');
      expect(
        decodeFollowUpPayload(secondCall.payload),
        FollowUpNotificationTap(conferenceId: conf.id, activityId: act.id),
      );
      expect(
        secondCall.notificationDetails.android?.visibility,
        NotificationVisibility.private,
      );
    },
  );

  testWidgets(
    'P3-05 FR-ACT-08 ActivityDetailSheet reports queued status when reminder falls outside cap and keeps it in Follow-ups list',
    (tester) async {
      final conf = await t.conference();
      final earlier = await t.activities.create(
        conferenceId: conf.id,
        typeId: builtinTypeId('business_conversation'),
        title: 'Earlier chat',
        followUpText: 'Earlier action',
        followUpReminderUtc: DateTime.utc(2026, 11, 5, 9, 0),
      );
      final target = await t.activities.create(
        conferenceId: conf.id,
        typeId: builtinTypeId('business_conversation'),
        title: 'Later chat',
        followUpText: 'Later action',
      );
      final targetSummary = (await t.activities.getSummary(target.id))!;

      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appDatabaseProvider.overrideWithValue(t.db),
            conferenceRepositoryProvider.overrideWithValue(t.conferences),
            activityRepositoryProvider.overrideWithValue(t.activities),
            mediaAssetRepositoryProvider.overrideWithValue(t.media),
            plannedSessionRepositoryProvider.overrideWithValue(
              t.plannedSessions,
            ),
            capturePlatformProvider.overrideWithValue(CapturePlatform.android),
            mediaFreeBytesProvider.overrideWith((ref) async => null),
            followUpClockProvider.overrideWithValue(() => fixedNow),
            followUpTimezoneProvider.overrideWith(
              (ref) async => 'Europe/London',
            ),
            followUpReminderSchedulerProvider.overrideWithValue(scheduler),
            followUpMaxScheduledRemindersProvider.overrideWithValue(1),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: Scaffold(
              body: ActivityDetailSheet(
                summary: targetSummary,
                timezone: 'Europe/London',
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final remindButton = find.byKey(const Key('follow-up-remind-me-button'));
      await tester.ensureVisible(remindButton);
      await tester.pumpAndSettle();
      await tester.tap(remindButton);
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('reminder-preset-three-days')));
      await tester.pumpAndSettle();

      expect(find.text(followUpQueuedReminderMessage), findsOneWidget);
      expect(followUpQueuedReminderMessage, isNot(contains('\u2014')));
      final stored = (await t.activities.get(target.id))!;
      expect(stored.followUpReminderUtc, DateTime.utc(2026, 11, 7, 9, 0));
      expect(scheduler.scheduled.map((a) => a.id), [earlier.id]);
    },
  );

  testWidgets(
    'P3-05 FR-ACT-08 ActivityEditorScreen reports queued status when edited reminder falls outside cap',
    (tester) async {
      final conf = await t.conference();
      final earlier = await t.activities.create(
        conferenceId: conf.id,
        typeId: builtinTypeId('business_conversation'),
        title: 'Earlier chat',
        followUpText: 'Earlier action',
        followUpReminderUtc: DateTime.utc(2026, 11, 5, 9, 0),
      );

      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appDatabaseProvider.overrideWithValue(t.db),
            conferenceRepositoryProvider.overrideWithValue(t.conferences),
            activityRepositoryProvider.overrideWithValue(t.activities),
            mediaAssetRepositoryProvider.overrideWithValue(t.media),
            plannedSessionRepositoryProvider.overrideWithValue(
              t.plannedSessions,
            ),
            capturePlatformProvider.overrideWithValue(CapturePlatform.android),
            mediaFreeBytesProvider.overrideWith((ref) async => null),
            followUpClockProvider.overrideWithValue(() => fixedNow),
            followUpTimezoneProvider.overrideWith(
              (ref) async => 'Europe/London',
            ),
            followUpReminderSchedulerProvider.overrideWithValue(scheduler),
            followUpMaxScheduledRemindersProvider.overrideWithValue(1),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: Scaffold(
              body: Builder(
                builder: (context) => ElevatedButton(
                  key: const Key('open-queued-editor'),
                  onPressed: () {
                    Navigator.of(context).push<Activity>(
                      MaterialPageRoute<Activity>(
                        builder: (_) =>
                            ActivityEditorScreen(conferenceId: conf.id),
                      ),
                    );
                  },
                  child: const Text('New'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('open-queued-editor')));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('activity-title-field')),
        'Queued chat',
      );
      final followUpField = find.byKey(const Key('activity-follow-up-field'));
      await tester.ensureVisible(followUpField);
      await tester.enterText(followUpField, 'Queued follow-up');
      await tester.pumpAndSettle();

      final remindButton = find.byKey(const Key('follow-up-remind-me-button'));
      await tester.ensureVisible(remindButton);
      await tester.tap(remindButton);
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('reminder-preset-three-days')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('save-activity-appbar-button')));
      await tester.pumpAndSettle();

      expect(find.text(followUpQueuedReminderMessage), findsOneWidget);
      expect(followUpQueuedReminderMessage, isNot(contains('\u2014')));
      final all = await t.activities.listForConference(conf.id);
      final created = all.singleWhere((a) => a.title == 'Queued chat');
      expect(created.followUpReminderUtc, DateTime.utc(2026, 11, 7, 9, 0));
      expect(scheduler.scheduled.map((a) => a.id), [earlier.id]);
    },
  );

  testWidgets(
    'P3-05 FR-ACT-08 ActivityEditorScreen cancels elapsed reminder when activity is marked private',
    (tester) async {
      final conf = await t.conference();
      final elapsedClock = DateTime.utc(2026, 11, 4, 10, 6);
      final act = await t.activities.create(
        conferenceId: conf.id,
        typeId: builtinTypeId('business_conversation'),
        title: 'Elapsed public chat',
        contactName: 'Sam Sample',
        followUpText: 'Share contract terms',
        isPrivate: false,
        followUpReminderUtc: DateTime.utc(2026, 11, 4, 10, 5),
      );

      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appDatabaseProvider.overrideWithValue(t.db),
            conferenceRepositoryProvider.overrideWithValue(t.conferences),
            activityRepositoryProvider.overrideWithValue(t.activities),
            mediaAssetRepositoryProvider.overrideWithValue(t.media),
            plannedSessionRepositoryProvider.overrideWithValue(
              t.plannedSessions,
            ),
            capturePlatformProvider.overrideWithValue(CapturePlatform.android),
            mediaFreeBytesProvider.overrideWith((ref) async => null),
            followUpClockProvider.overrideWithValue(() => elapsedClock),
            followUpTimezoneProvider.overrideWith(
              (ref) async => 'Europe/London',
            ),
            followUpReminderSchedulerProvider.overrideWithValue(scheduler),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: Scaffold(
              body: Builder(
                builder: (context) => ElevatedButton(
                  key: const Key('open-elapsed-privacy-editor'),
                  onPressed: () {
                    Navigator.of(context).push(
                      MaterialPageRoute<Activity>(
                        builder: (_) =>
                            ActivityEditorScreen(activityId: act.id),
                      ),
                    );
                  },
                  child: const Text('Edit'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('open-elapsed-privacy-editor')));
      await tester.pumpAndSettle();
      final privacySwitch = find.byKey(const Key('activity-privacy-switch'));
      await tester.ensureVisible(privacySwitch);
      await tester.tap(privacySwitch);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('save-activity-appbar-button')));
      await tester.pumpAndSettle();

      final stored = (await t.activities.get(act.id))!;
      expect(stored.isPrivate, isTrue);
      expect(scheduler.cancelled, contains(act.id));
    },
  );

  testWidgets(
    'P3-05 FR-ACT-08 FollowUpReminderGate consumes initial tap before reconciliation and does not navigate twice on startup live tap',
    (tester) async {
      final conf = await t.conference();
      final act = await t.activities.create(
        conferenceId: conf.id,
        typeId: builtinTypeId('business_conversation'),
        title: 'Startup tap chat',
        contactName: 'Sam Sample',
        followUpText: 'Follow up',
        followUpReminderUtc: DateTime.utc(2026, 11, 5, 9, 0),
      );
      final tap = FollowUpNotificationTap(
        conferenceId: conf.id,
        activityId: act.id,
      );

      final startupScheduler = _StartupTapFakeScheduler()
        ..scheduleStarted = Completer<void>()
        ..releaseSchedule = Completer<void>();
      addTearDown(startupScheduler.dispose);
      final navKey = GlobalKey<NavigatorState>();
      final observer = _RecordingNavigatorObserver();

      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appDatabaseProvider.overrideWithValue(t.db),
            conferenceRepositoryProvider.overrideWithValue(t.conferences),
            activityRepositoryProvider.overrideWithValue(t.activities),
            mediaAssetRepositoryProvider.overrideWithValue(t.media),
            plannedSessionRepositoryProvider.overrideWithValue(
              t.plannedSessions,
            ),
            capturePlatformProvider.overrideWithValue(CapturePlatform.android),
            mediaFreeBytesProvider.overrideWith((ref) async => null),
            appNavigatorKeyProvider.overrideWithValue(navKey),
            crashRecoveryReportProvider.overrideWith(
              (ref) async => RecoveryReport.empty,
            ),
            followUpClockProvider.overrideWithValue(() => fixedNow),
            followUpTimezoneProvider.overrideWith(
              (ref) async => 'Europe/London',
            ),
            followUpReminderSchedulerProvider.overrideWithValue(
              startupScheduler,
            ),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            navigatorKey: navKey,
            navigatorObservers: [observer],
            builder: (_, child) =>
                FollowUpReminderGate(child: child ?? const SizedBox.shrink()),
            home: const Scaffold(body: Text('Home')),
          ),
        ),
      );

      await tester.pump();
      await startupScheduler.scheduleStarted!.future;

      final takeIdx = startupScheduler.events.indexOf('takeInitialTap');
      final scheduleIdx = startupScheduler.events.indexOf('schedule:${act.id}');
      expect(takeIdx, greaterThanOrEqualTo(0));
      expect(scheduleIdx, greaterThan(takeIdx));

      // Simulate a tap delivered while startup reconciliation is paused, where
      // MainActivity.onNewIntent also updates the activity intent.
      startupScheduler.emitLiveTap(tap, alsoUpdateInitialIntent: true);
      await tester.pump();

      startupScheduler.releaseSchedule!.complete();
      await tester.pumpAndSettle();

      expect(observer.pushedPageRoutes, hasLength(1));
    },
  );

  testWidgets(
    'P3-05 FR-ACT-08 FollowUpReminderGate deduplicates identical initial and live tap within window and allows later or different taps',
    (tester) async {
      final conf = await t.conference();
      final act1 = await t.activities.create(
        conferenceId: conf.id,
        typeId: builtinTypeId('business_conversation'),
        title: 'First chat',
        followUpText: 'Follow up 1',
      );
      final act2 = await t.activities.create(
        conferenceId: conf.id,
        typeId: builtinTypeId('business_conversation'),
        title: 'Second chat',
        followUpText: 'Follow up 2',
      );
      final tap1 = FollowUpNotificationTap(
        conferenceId: conf.id,
        activityId: act1.id,
      );
      final tap2 = FollowUpNotificationTap(
        conferenceId: conf.id,
        activityId: act2.id,
      );

      var nowUtc = fixedNow;
      final startupScheduler = _StartupTapFakeScheduler()
        ..pendingInitialTap = tap1;
      addTearDown(startupScheduler.dispose);
      final navKey = GlobalKey<NavigatorState>();
      final observer = _RecordingNavigatorObserver();

      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appDatabaseProvider.overrideWithValue(t.db),
            conferenceRepositoryProvider.overrideWithValue(t.conferences),
            activityRepositoryProvider.overrideWithValue(t.activities),
            mediaAssetRepositoryProvider.overrideWithValue(t.media),
            plannedSessionRepositoryProvider.overrideWithValue(
              t.plannedSessions,
            ),
            capturePlatformProvider.overrideWithValue(CapturePlatform.android),
            mediaFreeBytesProvider.overrideWith((ref) async => null),
            appNavigatorKeyProvider.overrideWithValue(navKey),
            crashRecoveryReportProvider.overrideWith(
              (ref) async => RecoveryReport.empty,
            ),
            followUpClockProvider.overrideWithValue(() => nowUtc),
            followUpTimezoneProvider.overrideWith(
              (ref) async => 'Europe/London',
            ),
            followUpReminderSchedulerProvider.overrideWithValue(
              startupScheduler,
            ),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            navigatorKey: navKey,
            navigatorObservers: [observer],
            builder: (_, child) =>
                FollowUpReminderGate(child: child ?? const SizedBox.shrink()),
            home: const Scaffold(body: Text('Home')),
          ),
        ),
      );

      await tester.pumpAndSettle();
      expect(observer.pushedPageRoutes, hasLength(1));

      // Identical live tap inside the duplicate window is ignored.
      startupScheduler.emitLiveTap(tap1);
      await tester.pumpAndSettle();
      expect(observer.pushedPageRoutes, hasLength(1));

      // A tap for a different activity navigates immediately.
      startupScheduler.emitLiveTap(tap2);
      await tester.pumpAndSettle();
      expect(observer.pushedPageRoutes, hasLength(2));

      // Interleaved duplicate tap for tap1 inside the window is still ignored.
      startupScheduler.emitLiveTap(tap1);
      await tester.pumpAndSettle();
      expect(observer.pushedPageRoutes, hasLength(2));

      // After the window expires, tapping tap1 again navigates.
      nowUtc = nowUtc.add(const Duration(seconds: 5));
      startupScheduler.emitLiveTap(tap1);
      await tester.pumpAndSettle();
      expect(observer.pushedPageRoutes, hasLength(3));
    },
  );

  testWidgets(
    'P3-05 FR-ACT-08 conference screen underneath reloads after a notification screen closes',
    (tester) async {
      final conf = await t.conference();
      final act = await t.activities.create(
        conferenceId: conf.id,
        typeId: builtinTypeId('business_conversation'),
        title: 'Underneath chat',
        contactName: 'Sam Sample',
        followUpText: 'Send the deck',
        followUpReminderUtc: fixedNow.add(const Duration(days: 1)),
      );
      final tap = FollowUpNotificationTap(
        conferenceId: conf.id,
        activityId: act.id,
      );

      final startupScheduler = _StartupTapFakeScheduler();
      addTearDown(startupScheduler.dispose);
      final navKey = GlobalKey<NavigatorState>();
      final observer = _RecordingNavigatorObserver();

      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appDatabaseProvider.overrideWithValue(t.db),
            conferenceRepositoryProvider.overrideWithValue(t.conferences),
            activityRepositoryProvider.overrideWithValue(t.activities),
            mediaAssetRepositoryProvider.overrideWithValue(t.media),
            plannedSessionRepositoryProvider.overrideWithValue(
              t.plannedSessions,
            ),
            capturePlatformProvider.overrideWithValue(CapturePlatform.android),
            mediaFreeBytesProvider.overrideWith((ref) async => null),
            appNavigatorKeyProvider.overrideWithValue(navKey),
            crashRecoveryReportProvider.overrideWith(
              (ref) async => RecoveryReport.empty,
            ),
            followUpClockProvider.overrideWithValue(() => fixedNow),
            followUpTimezoneProvider.overrideWith(
              (ref) async => 'Europe/London',
            ),
            followUpReminderSchedulerProvider.overrideWithValue(
              startupScheduler,
            ),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            navigatorKey: navKey,
            navigatorObservers: [observer],
            builder: (_, child) =>
                FollowUpReminderGate(child: child ?? const SizedBox.shrink()),
            home: ConferenceHomeScreen(conferenceId: conf.id),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('follow-ups-section')), findsOneWidget);

      // The reminder for this conference is tapped while it is open.
      startupScheduler.emitLiveTap(tap);
      await tester.pumpAndSettle();
      expect(observer.pushedPageRoutes, hasLength(1));

      // The follow-up is dealt with on the screen opened from the
      // notification, then the user goes back.
      await t.activities.markFollowUpDone(act.id);
      navKey.currentState!.popUntil((route) => route.isFirst);
      await tester.pumpAndSettle();

      expect(find.byType(ConferenceHomeScreen), findsOneWidget);
      expect(find.byKey(const Key('follow-ups-section')), findsNothing);
    },
  );

  testWidgets(
    'P3-05 FR-ACT-08 tapping top-up notification opens app without navigating to an activity',
    (tester) async {
      final conf = await t.conference();
      final act = await t.activities.create(
        conferenceId: conf.id,
        typeId: builtinTypeId('business_conversation'),
        title: 'Waiting chat',
        followUpText: 'Follow up',
        followUpReminderUtc: DateTime.utc(2026, 11, 5, 9, 0),
      );
      final plugin = _RecordingNotificationsPlugin()
        ..launchDetails = NotificationAppLaunchDetails(
          true,
          notificationResponse: NotificationResponse(
            notificationResponseType:
                NotificationResponseType.selectedNotification,
            id: followUpTopUpNotificationId,
            payload: encodeFollowUpTopUpPayload(),
          ),
        );
      final realScheduler = LocalFollowUpReminderScheduler(
        plugin: plugin,
        permissionCheck: ({required requestPermission}) async => true,
        clock: () => fixedNow,
      );
      addTearDown(realScheduler.dispose);
      final navKey = GlobalKey<NavigatorState>();
      final observer = _RecordingNavigatorObserver();

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appDatabaseProvider.overrideWithValue(t.db),
            conferenceRepositoryProvider.overrideWithValue(t.conferences),
            activityRepositoryProvider.overrideWithValue(t.activities),
            mediaAssetRepositoryProvider.overrideWithValue(t.media),
            plannedSessionRepositoryProvider.overrideWithValue(
              t.plannedSessions,
            ),
            capturePlatformProvider.overrideWithValue(CapturePlatform.android),
            mediaFreeBytesProvider.overrideWith((ref) async => null),
            appNavigatorKeyProvider.overrideWithValue(navKey),
            crashRecoveryReportProvider.overrideWith(
              (ref) async => RecoveryReport.empty,
            ),
            followUpClockProvider.overrideWithValue(() => fixedNow),
            followUpTimezoneProvider.overrideWith(
              (ref) async => 'Europe/London',
            ),
            followUpReminderSchedulerProvider.overrideWithValue(realScheduler),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            navigatorKey: navKey,
            navigatorObservers: [observer],
            builder: (_, child) =>
                FollowUpReminderGate(child: child ?? const SizedBox.shrink()),
            home: const Scaffold(body: Text('Home')),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Cold launch ran reconciliation but did not navigate to an activity.
      expect(
        plugin.scheduledCalls.map((c) => c.id),
        contains(followUpNotificationId(act.id)),
      );
      expect(observer.pushedPageRoutes, isEmpty);

      // Warm tap on the top-up notification also does not navigate.
      plugin.onResponse!(
        NotificationResponse(
          notificationResponseType:
              NotificationResponseType.selectedNotification,
          id: followUpTopUpNotificationId,
          payload: encodeFollowUpTopUpPayload(),
        ),
      );
      await tester.pumpAndSettle();
      expect(observer.pushedPageRoutes, isEmpty);
    },
  );
}
