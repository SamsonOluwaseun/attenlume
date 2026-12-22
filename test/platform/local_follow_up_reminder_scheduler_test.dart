import 'package:attenlume/data/local_database/builtin_activity_types.dart';
import 'package:attenlume/domain/models/activity.dart';
import 'package:attenlume/domain/models/enums.dart';
import 'package:attenlume/domain/services/device_timezone.dart';
import 'package:attenlume/domain/services/follow_up_reminder.dart';
import 'package:attenlume/domain/services/follow_up_reminder_scheduler.dart';
import 'package:attenlume/platform/notifications/local_follow_up_reminder_scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:timezone/timezone.dart' as tz;

class _FakeAndroidNotificationsPlugin extends Fake
    implements AndroidFlutterLocalNotificationsPlugin {
  bool notificationsEnabled = true;
  bool requestPermissionResult = false;
  List<AndroidNotificationChannel>? channels;
  Object? throwOnGetChannels;
  int requestPermissionCalls = 0;
  int createChannelCalls = 0;
  int deleteChannelCalls = 0;

  @override
  Future<bool?> areNotificationsEnabled() async => notificationsEnabled;

  @override
  Future<bool?> requestNotificationsPermission() async {
    requestPermissionCalls += 1;
    return requestPermissionResult;
  }

  @override
  Future<List<AndroidNotificationChannel>?> getNotificationChannels() async {
    if (throwOnGetChannels != null) {
      throw throwOnGetChannels!;
    }
    return channels;
  }

  @override
  Future<void> createNotificationChannel(
    AndroidNotificationChannel notificationChannel,
  ) async {
    createChannelCalls += 1;
  }

  @override
  Future<void> deleteNotificationChannel({required String channelId}) async {
    deleteChannelCalls += 1;
  }
}

class _FakeNotificationsPlugin extends Fake
    implements FlutterLocalNotificationsPlugin {
  bool initialized = false;
  bool throwOnCancel = false;
  Object? throwOnSchedule;
  AndroidFlutterLocalNotificationsPlugin? androidPlugin;
  final scheduledCalls =
      <
        ({
          int id,
          tz.TZDateTime scheduledDate,
          AndroidScheduleMode androidScheduleMode,
          String? title,
          String? body,
          String? payload,
        })
      >[];
  final cancelledIds = <int>[];

  @override
  T? resolvePlatformSpecificImplementation<
    T extends FlutterLocalNotificationsPlatform
  >() {
    if (T == AndroidFlutterLocalNotificationsPlugin) {
      return androidPlugin as T?;
    }
    return null;
  }

  @override
  Future<bool?> initialize({
    required InitializationSettings settings,
    DidReceiveNotificationResponseCallback? onDidReceiveNotificationResponse,
    DidReceiveBackgroundNotificationResponseCallback?
    onDidReceiveBackgroundNotificationResponse,
  }) async {
    initialized = true;
    return true;
  }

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
    if (throwOnSchedule != null) {
      throw throwOnSchedule!;
    }
    scheduledCalls.add((
      id: id,
      scheduledDate: scheduledDate,
      androidScheduleMode: androidScheduleMode,
      title: title,
      body: body,
      payload: payload,
    ));
  }

  @override
  Future<void> cancel({required int id, String? tag}) async {
    cancelledIds.add(id);
    if (throwOnCancel) {
      throw PlatformException(code: 'denied');
    }
  }
}

class _FixedTimezoneService extends DeviceTimezoneService {
  const _FixedTimezoneService();

  @override
  Future<String> detectTimezone() async => 'Europe/London';
}

class _MutableTimezoneService extends DeviceTimezoneService {
  _MutableTimezoneService(this.current);

  String current;

  @override
  Future<String> detectTimezone() async => current;
}

Activity _activity(String id, {required DateTime reminderUtc}) {
  final at = DateTime.utc(2026, 11, 4, 10, 0);
  final typeDef = builtinActivityTypes.firstWhere(
    (t) => t.key == 'business_conversation',
  );
  return Activity(
    id: id,
    conferenceId: 'conf-1',
    typeId: typeDef.id,
    title: 'Coffee chat',
    speakerNames: const [],
    tags: const [],
    status: ActivityStatus.completed,
    recordingPermissionStatus: RecordingPermissionStatus.participantAware,
    isPrivate: false,
    contactName: 'Alex Example',
    followUpText: 'Send brochure',
    followUpReminderUtc: reminderUtc,
    followUpDone: false,
    createdAt: at,
    updatedAt: at,
  );
}

void main() {
  test('P3-05 FR-ACT-08 schedule cancels stale notification when permission is denied', () async {
    final plugin = _FakeNotificationsPlugin();
    var permitted = true;
    final now = DateTime.utc(2026, 11, 4, 10, 0);
    final scheduler = LocalFollowUpReminderScheduler(
      plugin: plugin,
      timezoneService: const _FixedTimezoneService(),
      permissionCheck: ({required requestPermission}) async => permitted,
      clock: () => now,
    );
    addTearDown(scheduler.dispose);

    final first = _activity(
      'act-1',
      reminderUtc: DateTime.utc(2026, 11, 5, 9, 0),
    );
    final firstStatus = await scheduler.schedule(
      first,
      requestPermission: true,
    );
    expect(firstStatus, ReminderScheduleStatus.scheduled);
    expect(plugin.scheduledCalls, hasLength(1));
    expect(plugin.scheduledCalls.single.id, followUpNotificationId('act-1'));
    expect(
      plugin.scheduledCalls.single.androidScheduleMode,
      AndroidScheduleMode.inexactAllowWhileIdle,
    );
    expect(plugin.cancelledIds, isEmpty);

    // Disable notifications and change the reminder time. The previously
    // scheduled OS notification must be cancelled so it cannot fire at the
    // old time.
    permitted = false;
    final second = _activity(
      'act-1',
      reminderUtc: DateTime.utc(2026, 11, 6, 9, 0),
    );
    final secondStatus = await scheduler.schedule(
      second,
      requestPermission: true,
    );
    expect(secondStatus, ReminderScheduleStatus.permissionDenied);
    expect(plugin.cancelledIds, [followUpNotificationId('act-1')]);
    expect(plugin.scheduledCalls, hasLength(1));
  });

  test('P3-05 FR-ACT-08 schedule returns permissionDenied even when cancelling stale notification fails', () async {
    final plugin = _FakeNotificationsPlugin()..throwOnCancel = true;
    final scheduler = LocalFollowUpReminderScheduler(
      plugin: plugin,
      timezoneService: const _FixedTimezoneService(),
      permissionCheck: ({required requestPermission}) async => false,
      clock: () => DateTime.utc(2026, 11, 4, 10, 0),
    );
    addTearDown(scheduler.dispose);

    final act = _activity(
      'act-2',
      reminderUtc: DateTime.utc(2026, 11, 5, 9, 0),
    );
    final status = await scheduler.schedule(act, requestPermission: true);
    expect(status, ReminderScheduleStatus.permissionDenied);
    expect(plugin.cancelledIds, [followUpNotificationId('act-2')]);
    expect(plugin.scheduledCalls, isEmpty);
  });

  test('P3-05 FR-ACT-08 schedule cancels notification and returns expired when time passes during permission prompt', () async {
    final plugin = _FakeNotificationsPlugin();
    var now = DateTime.utc(2026, 11, 4, 10, 0);
    final scheduler = LocalFollowUpReminderScheduler(
      plugin: plugin,
      timezoneService: const _FixedTimezoneService(),
      permissionCheck: ({required requestPermission}) async {
        // Simulate the permission dialog being left open past the reminder time.
        now = DateTime.utc(2026, 11, 4, 10, 2);
        return true;
      },
      clock: () => now,
    );
    addTearDown(scheduler.dispose);

    final act = _activity(
      'act-3',
      reminderUtc: DateTime.utc(2026, 11, 4, 10, 1),
    );
    final status = await scheduler.schedule(act, requestPermission: true);
    expect(status, ReminderScheduleStatus.expired);
    expect(plugin.cancelledIds, [followUpNotificationId('act-3')]);
    expect(plugin.scheduledCalls, isEmpty);
  });

  test('P3-05 FR-ACT-08 schedule returns expired without prompting when reminder time is already in the past', () async {
    final plugin = _FakeNotificationsPlugin();
    var permissionPrompted = false;
    final scheduler = LocalFollowUpReminderScheduler(
      plugin: plugin,
      timezoneService: const _FixedTimezoneService(),
      permissionCheck: ({required requestPermission}) async {
        permissionPrompted = true;
        return true;
      },
      clock: () => DateTime.utc(2026, 11, 4, 10, 5),
    );
    addTearDown(scheduler.dispose);

    final act = _activity(
      'act-4',
      reminderUtc: DateTime.utc(2026, 11, 4, 10, 0),
    );
    final status = await scheduler.schedule(act, requestPermission: true);
    expect(status, ReminderScheduleStatus.expired);
    expect(permissionPrompted, isFalse);
    expect(plugin.cancelledIds, [followUpNotificationId('act-4')]);
    expect(plugin.scheduledCalls, isEmpty);
  });

  test(
    'P3-05 FR-ACT-08 hasPermission checks permission without requesting it',
    () async {
      final plugin = _FakeNotificationsPlugin();
      var permitted = false;
      final requestFlags = <bool>[];
      final scheduler = LocalFollowUpReminderScheduler(
        plugin: plugin,
        timezoneService: const _FixedTimezoneService(),
        permissionCheck: ({required requestPermission}) async {
          requestFlags.add(requestPermission);
          return permitted;
        },
        clock: () => DateTime.utc(2026, 11, 4, 10, 0),
      );
      addTearDown(scheduler.dispose);

      expect(await scheduler.hasPermission(), isFalse);
      permitted = true;
      expect(await scheduler.hasPermission(), isTrue);
      expect(requestFlags, [false, false]);
    },
  );

  test('P3-05 FR-ACT-08 schedule picks up changed device timezone on subsequent reschedule', () async {
    final plugin = _FakeNotificationsPlugin();
    final tzService = _MutableTimezoneService('America/New_York');
    final scheduler = LocalFollowUpReminderScheduler(
      plugin: plugin,
      timezoneService: tzService,
      permissionCheck: ({required requestPermission}) async => true,
      clock: () => DateTime.utc(2026, 11, 4, 10, 0),
    );
    addTearDown(scheduler.dispose);

    final act = _activity(
      'act-tz',
      reminderUtc: DateTime.utc(2026, 11, 5, 14, 0),
    );

    final firstStatus = await scheduler.schedule(act);
    expect(firstStatus, ReminderScheduleStatus.scheduled);
    expect(
      plugin.scheduledCalls.last.scheduledDate.location.name,
      'America/New_York',
    );
    expect(tz.local.name, 'America/New_York');

    tzService.current = 'Asia/Tokyo';
    final secondStatus = await scheduler.schedule(act);
    expect(secondStatus, ReminderScheduleStatus.scheduled);
    expect(
      plugin.scheduledCalls.last.scheduledDate.location.name,
      'Asia/Tokyo',
    );
    expect(tz.local.name, 'Asia/Tokyo');
  });

  test('P3-05 FR-ACT-08 schedule cancels old notification when replacement zonedSchedule throws', () async {
    final plugin = _FakeNotificationsPlugin();
    final scheduler = LocalFollowUpReminderScheduler(
      plugin: plugin,
      timezoneService: const _FixedTimezoneService(),
      permissionCheck: ({required requestPermission}) async => true,
      clock: () => DateTime.utc(2026, 11, 4, 10, 0),
    );
    addTearDown(scheduler.dispose);

    final first = _activity(
      'act-1',
      reminderUtc: DateTime.utc(2026, 11, 5, 9, 0),
    );
    final firstStatus = await scheduler.schedule(
      first,
      requestPermission: true,
    );
    expect(firstStatus, ReminderScheduleStatus.scheduled);
    expect(plugin.scheduledCalls, hasLength(1));
    expect(plugin.cancelledIds, isEmpty);

    plugin.throwOnSchedule = PlatformException(code: 'schedule_failed');
    final second = _activity(
      'act-1',
      reminderUtc: DateTime.utc(2026, 11, 6, 9, 0),
    );
    final secondStatus = await scheduler.schedule(
      second,
      requestPermission: true,
    );
    expect(secondStatus, ReminderScheduleStatus.unsupported);
    expect(plugin.cancelledIds, [followUpNotificationId('act-1')]);
    expect(plugin.scheduledCalls, hasLength(1));

    plugin.throwOnSchedule = ArgumentError('bad schedule');
    final third = _activity(
      'act-1',
      reminderUtc: DateTime.utc(2026, 11, 7, 9, 0),
    );
    final thirdStatus = await scheduler.schedule(
      third,
      requestPermission: true,
    );
    expect(thirdStatus, ReminderScheduleStatus.unsupported);
    expect(plugin.cancelledIds, [
      followUpNotificationId('act-1'),
      followUpNotificationId('act-1'),
    ]);
  });

  test('P3-05 FR-ACT-08 schedule returns unsupported even when cleanup cancel throws after zonedSchedule failure', () async {
    final plugin = _FakeNotificationsPlugin();
    final scheduler = LocalFollowUpReminderScheduler(
      plugin: plugin,
      timezoneService: const _FixedTimezoneService(),
      permissionCheck: ({required requestPermission}) async => true,
      clock: () => DateTime.utc(2026, 11, 4, 10, 0),
    );
    addTearDown(scheduler.dispose);

    final first = _activity(
      'act-2',
      reminderUtc: DateTime.utc(2026, 11, 5, 9, 0),
    );
    expect(
      await scheduler.schedule(first, requestPermission: true),
      ReminderScheduleStatus.scheduled,
    );

    plugin
      ..throwOnSchedule = PlatformException(code: 'schedule_failed')
      ..throwOnCancel = true;

    final second = _activity(
      'act-2',
      reminderUtc: DateTime.utc(2026, 11, 6, 9, 0),
    );
    final status = await scheduler.schedule(second, requestPermission: true);
    expect(status, ReminderScheduleStatus.unsupported);
    expect(plugin.cancelledIds, [followUpNotificationId('act-2')]);
  });

  test('P3-05 FR-ACT-08 schedule returns permissionDenied and cancels stale alarm when reminder channel importance is none', () async {
    final plugin = _FakeNotificationsPlugin();
    var channels = <AndroidNotificationChannel>[
      const AndroidNotificationChannel(
        LocalFollowUpReminderScheduler.channelId,
        LocalFollowUpReminderScheduler.channelName,
        importance: Importance.high,
      ),
    ];
    final scheduler = LocalFollowUpReminderScheduler(
      plugin: plugin,
      timezoneService: const _FixedTimezoneService(),
      permissionCheck: ({required requestPermission}) async => true,
      androidChannelsCheck: () async => channels,
      clock: () => DateTime.utc(2026, 11, 4, 10, 0),
    );
    addTearDown(scheduler.dispose);

    expect(await scheduler.hasPermission(), isTrue);
    final first = _activity(
      'act-ch-1',
      reminderUtc: DateTime.utc(2026, 11, 5, 9, 0),
    );
    expect(
      await scheduler.schedule(first, requestPermission: true),
      ReminderScheduleStatus.scheduled,
    );
    expect(plugin.scheduledCalls, hasLength(1));

    // User turns off only the follow-up reminder channel in system settings.
    channels = const [
      AndroidNotificationChannel(
        LocalFollowUpReminderScheduler.channelId,
        LocalFollowUpReminderScheduler.channelName,
        importance: Importance.none,
      ),
    ];
    expect(await scheduler.hasPermission(), isFalse);

    final second = _activity(
      'act-ch-1',
      reminderUtc: DateTime.utc(2026, 11, 6, 9, 0),
    );
    expect(
      await scheduler.schedule(second, requestPermission: true),
      ReminderScheduleStatus.permissionDenied,
    );
    expect(plugin.cancelledIds, [followUpNotificationId('act-ch-1')]);
    expect(plugin.scheduledCalls, hasLength(1));
  });

  test(
    'P3-05 FR-ACT-08 missing reminder channel is treated as enabled',
    () async {
      final plugin = _FakeNotificationsPlugin();
      List<AndroidNotificationChannel>? channels = const [];
      final scheduler = LocalFollowUpReminderScheduler(
        plugin: plugin,
        timezoneService: const _FixedTimezoneService(),
        permissionCheck: ({required requestPermission}) async => true,
        androidChannelsCheck: () async => channels,
        clock: () => DateTime.utc(2026, 11, 4, 10, 0),
      );
      addTearDown(scheduler.dispose);

      // Empty channel list (channel not yet created).
      expect(await scheduler.hasPermission(), isTrue);
      expect(
        await scheduler.schedule(
          _activity('act-miss-1', reminderUtc: DateTime.utc(2026, 11, 5, 9, 0)),
        ),
        ReminderScheduleStatus.scheduled,
      );

      // Unrelated disabled channel must not disable reminders.
      channels = const [
        AndroidNotificationChannel(
          'attenlume_recording',
          'Recording',
          importance: Importance.none,
        ),
      ];
      expect(await scheduler.hasPermission(), isTrue);
      expect(
        await scheduler.schedule(
          _activity('act-miss-2', reminderUtc: DateTime.utc(2026, 11, 5, 9, 0)),
        ),
        ReminderScheduleStatus.scheduled,
      );

      // Null channel list.
      channels = null;
      expect(await scheduler.hasPermission(), isTrue);
      expect(
        await scheduler.schedule(
          _activity('act-miss-3', reminderUtc: DateTime.utc(2026, 11, 5, 9, 0)),
        ),
        ReminderScheduleStatus.scheduled,
      );
      expect(plugin.scheduledCalls, hasLength(3));
    },
  );

  test('P3-05 FR-ACT-08 Android plugin path treats disabled reminder channel as permissionDenied without requesting permission or recreating channel', () async {
    final android = _FakeAndroidNotificationsPlugin()..channels = const [];
    final plugin = _FakeNotificationsPlugin()..androidPlugin = android;
    final scheduler = LocalFollowUpReminderScheduler(
      plugin: plugin,
      timezoneService: const _FixedTimezoneService(),
      isAndroid: true,
      clock: () => DateTime.utc(2026, 11, 4, 10, 0),
    );
    addTearDown(scheduler.dispose);

    // Channel not yet created: treated as enabled.
    expect(await scheduler.hasPermission(), isTrue);
    expect(
      await scheduler.schedule(
        _activity('act-and-1', reminderUtc: DateTime.utc(2026, 11, 5, 9, 0)),
        requestPermission: true,
      ),
      ReminderScheduleStatus.scheduled,
    );
    expect(plugin.scheduledCalls, hasLength(1));

    // App permission granted, channel importance none: disabled.
    android.channels = const [
      AndroidNotificationChannel(
        LocalFollowUpReminderScheduler.channelId,
        LocalFollowUpReminderScheduler.channelName,
        importance: Importance.none,
      ),
    ];
    expect(await scheduler.hasPermission(), isFalse);
    expect(
      await scheduler.schedule(
        _activity('act-and-1', reminderUtc: DateTime.utc(2026, 11, 6, 9, 0)),
        requestPermission: true,
      ),
      ReminderScheduleStatus.permissionDenied,
    );
    expect(plugin.cancelledIds, [followUpNotificationId('act-and-1')]);
    expect(plugin.scheduledCalls, hasLength(1));
    expect(android.requestPermissionCalls, 0);
    expect(android.createChannelCalls, 0);
    expect(android.deleteChannelCalls, 0);

    // App-wide permission granted during prompt while channel remains none.
    android
      ..notificationsEnabled = false
      ..requestPermissionResult = true;
    expect(await scheduler.hasPermission(), isFalse);
    expect(
      await scheduler.schedule(
        _activity('act-and-1', reminderUtc: DateTime.utc(2026, 11, 7, 9, 0)),
        requestPermission: true,
      ),
      ReminderScheduleStatus.permissionDenied,
    );
    expect(android.requestPermissionCalls, 1);
    expect(android.createChannelCalls, 0);
    expect(android.deleteChannelCalls, 0);
    expect(plugin.cancelledIds, [
      followUpNotificationId('act-and-1'),
      followUpNotificationId('act-and-1'),
    ]);
    expect(plugin.scheduledCalls, hasLength(1));

    // Re-enabling both restores scheduling.
    android
      ..notificationsEnabled = true
      ..channels = const [
        AndroidNotificationChannel(
          LocalFollowUpReminderScheduler.channelId,
          LocalFollowUpReminderScheduler.channelName,
          importance: Importance.defaultImportance,
        ),
      ];
    expect(await scheduler.hasPermission(), isTrue);
    expect(
      await scheduler.schedule(
        _activity('act-and-1', reminderUtc: DateTime.utc(2026, 11, 8, 9, 0)),
        requestPermission: true,
      ),
      ReminderScheduleStatus.scheduled,
    );
    expect(plugin.scheduledCalls, hasLength(2));
  });

  test('P3-05 FR-ACT-08 Android channel read failure fails open when app notifications are enabled', () async {
    final android = _FakeAndroidNotificationsPlugin()
      ..notificationsEnabled = true
      ..throwOnGetChannels = PlatformException(code: 'channels_unavailable');
    final plugin = _FakeNotificationsPlugin()..androidPlugin = android;
    final scheduler = LocalFollowUpReminderScheduler(
      plugin: plugin,
      timezoneService: const _FixedTimezoneService(),
      isAndroid: true,
      clock: () => DateTime.utc(2026, 11, 4, 10, 0),
    );
    addTearDown(scheduler.dispose);

    expect(await scheduler.hasPermission(), isTrue);
    expect(
      await scheduler.schedule(
        _activity('act-err-1', reminderUtc: DateTime.utc(2026, 11, 5, 9, 0)),
        requestPermission: true,
      ),
      ReminderScheduleStatus.scheduled,
    );
    expect(plugin.scheduledCalls, hasLength(1));
  });
}
