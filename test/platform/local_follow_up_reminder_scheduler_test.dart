import 'package:attenlume/data/local_database/builtin_activity_types.dart';
import 'package:attenlume/domain/models/activity.dart';
import 'package:attenlume/domain/models/enums.dart';
import 'package:attenlume/domain/services/activity_title.dart';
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
  Object? throwOnPendingRequests;
  Object? throwOnActiveNotifications;
  List<PendingNotificationRequest> pendingRequests = const [];
  List<ActiveNotification> activeNotifications = const [];
  bool syncPendingStore = false;
  final Map<int, PendingNotificationRequest> _pendingById = {};
  int pendingRequestsCalls = 0;
  int activeNotificationsCalls = 0;
  void seedPending(Iterable<PendingNotificationRequest> requests) {
    for (final request in requests) {
      _pendingById[request.id] = request;
    }
  }

  AndroidFlutterLocalNotificationsPlugin? androidPlugin;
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
          DateTimeComponents? matchDateTimeComponents,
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
    if (throwOnSchedule != null) {
      throw throwOnSchedule!;
    }
    scheduledCalls.add((
      id: id,
      scheduledDate: scheduledDate,
      notificationDetails: notificationDetails,
      androidScheduleMode: androidScheduleMode,
      title: title,
      body: body,
      payload: payload,
      matchDateTimeComponents: matchDateTimeComponents,
    ));
    if (syncPendingStore) {
      _pendingById[id] = PendingNotificationRequest(id, title, body, payload);
    }
  }

  @override
  Future<void> cancel({required int id, String? tag}) async {
    cancelledIds.add(id);
    if (throwOnCancel) {
      throw PlatformException(code: 'denied');
    }
    if (syncPendingStore) {
      _pendingById.remove(id);
      activeNotifications = activeNotifications
          .where((n) => n.id != id)
          .toList();
    }
  }

  @override
  Future<List<PendingNotificationRequest>> pendingNotificationRequests() async {
    pendingRequestsCalls += 1;
    if (throwOnPendingRequests != null) {
      throw throwOnPendingRequests!;
    }
    return syncPendingStore ? _pendingById.values.toList() : pendingRequests;
  }

  @override
  Future<List<ActiveNotification>> getActiveNotifications() async {
    activeNotificationsCalls += 1;
    if (throwOnActiveNotifications != null) {
      throw throwOnActiveNotifications!;
    }
    return activeNotifications;
  }
}

Activity _activity(
  String id, {
  required DateTime reminderUtc,
  bool isPrivate = false,
  String title = 'Coffee chat',
  String? contactName = 'Alex Example',
  String? followUpText = 'Send brochure',
}) {
  final at = DateTime.utc(2026, 11, 4, 10, 0);
  final typeDef = builtinActivityTypes.firstWhere(
    (t) => t.key == 'business_conversation',
  );
  return Activity(
    id: id,
    conferenceId: 'conf-1',
    typeId: typeDef.id,
    title: title,
    speakerNames: const [],
    tags: const [],
    status: ActivityStatus.completed,
    recordingPermissionStatus: RecordingPermissionStatus.participantAware,
    isPrivate: isPrivate,
    contactName: contactName,
    followUpText: followUpText,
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

  test('P3-05 FR-ACT-08 schedule keeps UTC TZDateTime when device local timezone changes', () async {
    ensureTimeZonesLoaded();
    final previousLocal = tz.local;
    addTearDown(() => tz.setLocalLocation(previousLocal));

    final plugin = _FakeNotificationsPlugin();
    final scheduler = LocalFollowUpReminderScheduler(
      plugin: plugin,
      permissionCheck: ({required requestPermission}) async => true,
      clock: () => DateTime.utc(2026, 11, 4, 10, 0),
    );
    addTearDown(scheduler.dispose);

    final targetUtc = DateTime.utc(2026, 11, 5, 14, 0);
    final act = _activity('act-tz', reminderUtc: targetUtc);

    tz.setLocalLocation(tz.getLocation('America/New_York'));
    final firstStatus = await scheduler.schedule(act);
    expect(firstStatus, ReminderScheduleStatus.scheduled);
    expect(plugin.scheduledCalls.last.scheduledDate.isUtc, isTrue);
    expect(plugin.scheduledCalls.last.scheduledDate.location, tz.UTC);
    expect(
      plugin.scheduledCalls.last.scheduledDate.isAtSameMomentAs(targetUtc),
      isTrue,
    );

    tz.setLocalLocation(tz.getLocation('Asia/Tokyo'));
    final secondStatus = await scheduler.schedule(act);
    expect(secondStatus, ReminderScheduleStatus.scheduled);
    expect(plugin.scheduledCalls.last.scheduledDate.isUtc, isTrue);
    expect(plugin.scheduledCalls.last.scheduledDate.location, tz.UTC);
    expect(
      plugin.scheduledCalls.last.scheduledDate.isAtSameMomentAs(targetUtc),
      isTrue,
    );
  });

  test('P3-05 FR-ACT-08 schedule cancels old notification when replacement zonedSchedule throws', () async {
    final plugin = _FakeNotificationsPlugin();
    final scheduler = LocalFollowUpReminderScheduler(
      plugin: plugin,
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

  test('P3-05 FR-ACT-08 schedule passes UTC TZDateTime across Europe/London DST overlap', () async {
    ensureTimeZonesLoaded();
    final previousLocal = tz.local;
    tz.setLocalLocation(tz.getLocation('Europe/London'));
    addTearDown(() => tz.setLocalLocation(previousLocal));

    final plugin = _FakeNotificationsPlugin();
    final scheduler = LocalFollowUpReminderScheduler(
      plugin: plugin,
      permissionCheck: ({required requestPermission}) async => true,
      clock: () => DateTime.utc(2026, 10, 24, 12, 0),
    );
    addTearDown(scheduler.dispose);

    // 2026-10-25T01:30:00Z is the second 01:30 in Europe/London (after the
    // autumn clock change back to GMT).
    final targetUtc = DateTime.utc(2026, 10, 25, 1, 30);
    final status = await scheduler.schedule(
      _activity('act-dst-overlap', reminderUtc: targetUtc),
      requestPermission: true,
    );

    expect(status, ReminderScheduleStatus.scheduled);
    expect(plugin.scheduledCalls, hasLength(1));
    final call = plugin.scheduledCalls.single;
    expect(call.matchDateTimeComponents, isNull);
    expect(call.scheduledDate.isUtc, isTrue);
    expect(call.scheduledDate.location, tz.UTC);
    expect(call.scheduledDate.location.name, 'Etc/UTC');
    expect(call.scheduledDate.timeZoneOffset, Duration.zero);
    expect(call.scheduledDate.isAtSameMomentAs(targetUtc), isTrue);
    expect(call.scheduledDate.year, 2026);
    expect(call.scheduledDate.month, 10);
    expect(call.scheduledDate.day, 25);
    expect(call.scheduledDate.hour, 1);
    expect(call.scheduledDate.minute, 30);
    expect(call.scheduledDate.second, 0);
    expect(call.scheduledDate.toIso8601String(), '2026-10-25T01:30:00.000Z');
  });

  test('P3-05 FR-ACT-08 schedule uses generic text for private activity, keeps payload intact and sets Android visibility private', () async {
    final plugin = _FakeNotificationsPlugin();
    final scheduler = LocalFollowUpReminderScheduler(
      plugin: plugin,
      permissionCheck: ({required requestPermission}) async => true,
      clock: () => DateTime.utc(2026, 11, 4, 10, 0),
    );
    addTearDown(scheduler.dispose);

    final status = await scheduler.schedule(
      _activity(
        'act-priv-1',
        reminderUtc: DateTime.utc(2026, 11, 5, 9, 0),
        isPrivate: true,
        title: 'Sensitive HR chat',
        contactName: 'Jordan Secret',
        followUpText: 'Discuss contract terms',
      ),
      requestPermission: true,
    );

    expect(status, ReminderScheduleStatus.scheduled);
    expect(plugin.scheduledCalls, hasLength(1));
    final call = plugin.scheduledCalls.single;
    expect(call.title, 'Follow-up reminder');
    expect(call.body, 'You have a follow-up due. Open Attenlume to see it.');
    for (final text in [call.title ?? '', call.body ?? '']) {
      expect(text, isNot(contains('Jordan Secret')));
      expect(text, isNot(contains('Sensitive HR chat')));
      expect(text, isNot(contains('Discuss contract terms')));
      expect(text, isNot(contains('\u2014')));
    }
    expect(
      decodeFollowUpPayload(call.payload),
      const FollowUpNotificationTap(
        conferenceId: 'conf-1',
        activityId: 'act-priv-1',
      ),
    );
    expect(
      call.notificationDetails.android?.visibility,
      NotificationVisibility.private,
    );
    expect(call.notificationDetails.iOS?.presentAlert, isTrue);
    expect(call.notificationDetails.iOS?.presentBadge, isTrue);
    expect(call.notificationDetails.iOS?.presentSound, isTrue);
  });

  test('P3-05 FR-ACT-08 schedule keeps non-private text and sets Android visibility private', () async {
    final plugin = _FakeNotificationsPlugin();
    final scheduler = LocalFollowUpReminderScheduler(
      plugin: plugin,
      permissionCheck: ({required requestPermission}) async => true,
      clock: () => DateTime.utc(2026, 11, 4, 10, 0),
    );
    addTearDown(scheduler.dispose);

    final status = await scheduler.schedule(
      _activity(
        'act-pub-1',
        reminderUtc: DateTime.utc(2026, 11, 5, 9, 0),
        isPrivate: false,
        contactName: 'Alex Example',
        followUpText: 'Send brochure',
      ),
      requestPermission: true,
    );

    expect(status, ReminderScheduleStatus.scheduled);
    expect(plugin.scheduledCalls, hasLength(1));
    final call = plugin.scheduledCalls.single;
    expect(call.title, 'Follow up: Alex Example');
    expect(call.body, 'Send brochure');
    expect(
      decodeFollowUpPayload(call.payload),
      const FollowUpNotificationTap(
        conferenceId: 'conf-1',
        activityId: 'act-pub-1',
      ),
    );
    expect(
      call.notificationDetails.android?.visibility,
      NotificationVisibility.private,
    );
  });

  test('P3-05 FR-ACT-08 requestPermission prompts on Android when disabled, '
      'respects disabled channel without prompting, and returns null when '
      'unsupported', () async {
    final plugin = _FakeNotificationsPlugin();
    final android = _FakeAndroidNotificationsPlugin()
      ..notificationsEnabled = false
      ..requestPermissionResult = false;
    plugin.androidPlugin = android;
    final scheduler = LocalFollowUpReminderScheduler(
      plugin: plugin,
      isAndroid: true,
      clock: () => DateTime.utc(2026, 11, 4, 10, 0),
    );
    addTearDown(scheduler.dispose);

    expect(await scheduler.requestPermission(), isFalse);
    expect(android.requestPermissionCalls, 1);

    android.requestPermissionResult = true;
    expect(await scheduler.requestPermission(), isTrue);
    expect(android.requestPermissionCalls, 2);

    android
      ..notificationsEnabled = true
      ..channels = const [
        AndroidNotificationChannel(
          LocalFollowUpReminderScheduler.channelId,
          LocalFollowUpReminderScheduler.channelName,
          importance: Importance.none,
        ),
      ];
    expect(await scheduler.requestPermission(), isFalse);
    expect(android.requestPermissionCalls, 2);

    final desktopScheduler = LocalFollowUpReminderScheduler(
      plugin: _FakeNotificationsPlugin(),
      isAndroid: false,
      clock: () => DateTime.utc(2026, 11, 4, 10, 0),
    );
    addTearDown(desktopScheduler.dispose);
    expect(await desktopScheduler.requestPermission(), isNull);
  });

  test('P3-05 FR-ACT-08 pendingActivityIds extracts only follow-up reminders '
      'and ignores foreign payloads', () async {
    final plugin = _FakeNotificationsPlugin()
      ..pendingRequests = [
        PendingNotificationRequest(
          followUpNotificationId('act-1'),
          'Follow up: Sam',
          'Send brochure',
          encodeFollowUpPayload(conferenceId: 'conf-1', activityId: 'act-1'),
        ),
        PendingNotificationRequest(
          followUpNotificationId('act-2'),
          'Follow-up reminder',
          'You have a follow-up due. Open Attenlume to see it.',
          encodeFollowUpPayload(conferenceId: 'conf-2', activityId: 'act-2'),
        ),
        const PendingNotificationRequest(2001, 'Other', 'Null payload', null),
        const PendingNotificationRequest(2002, 'Other', 'Empty payload', ''),
        const PendingNotificationRequest(
          2003,
          'Other',
          'Plain text',
          'not-json',
        ),
        const PendingNotificationRequest(
          2004,
          'Other',
          'Other json',
          '{"kind":"other","id":"x"}',
        ),
        const PendingNotificationRequest(
          2005,
          'Other',
          'Missing activity',
          '{"conferenceId":"conf-1"}',
        ),
        const PendingNotificationRequest(
          2006,
          'Other',
          'Empty conference',
          '{"conferenceId":"","activityId":"act-empty"}',
        ),
        const PendingNotificationRequest(
          2007,
          'Other',
          'Array json',
          '["conf-1","act-arr"]',
        ),
        PendingNotificationRequest(
          1001,
          'Recording',
          'Foreground id with matching payload',
          encodeFollowUpPayload(
            conferenceId: 'conf-1',
            activityId: 'act-wrong-id',
          ),
        ),
      ];
    final scheduler = LocalFollowUpReminderScheduler(plugin: plugin);
    addTearDown(scheduler.dispose);

    expect(await scheduler.pendingActivityIds(), {'act-1', 'act-2'});

    plugin.pendingRequests = const [];
    expect(await scheduler.pendingActivityIds(), <String>{});
  });

  test('P3-05 FR-ACT-08 pendingActivityIds returns null and never throws on '
      'plugin error or noop scheduler', () async {
    final plugin = _FakeNotificationsPlugin()
      ..throwOnPendingRequests = PlatformException(code: 'failed');
    final scheduler = LocalFollowUpReminderScheduler(plugin: plugin);
    addTearDown(scheduler.dispose);

    expect(await scheduler.pendingActivityIds(), isNull);

    plugin.throwOnPendingRequests = UnimplementedError('not supported');
    expect(await scheduler.pendingActivityIds(), isNull);

    expect(
      await const NoopFollowUpReminderScheduler().pendingActivityIds(),
      isNull,
    );
  });

  test('P3-05 FR-ACT-08 scheduleTopUp schedules generic private-safe top-up '
      'with fixed id and cancelTopUp cancels it', () async {
    final plugin = _FakeNotificationsPlugin();
    final now = DateTime.utc(2026, 11, 4, 10, 0);
    var permitted = true;
    final requestFlags = <bool>[];
    final scheduler = LocalFollowUpReminderScheduler(
      plugin: plugin,
      permissionCheck: ({required requestPermission}) async {
        requestFlags.add(requestPermission);
        return permitted;
      },
      clock: () => now,
    );
    addTearDown(scheduler.dispose);

    final when = DateTime.utc(2026, 11, 6, 9, 0);
    final status = await scheduler.scheduleTopUp(when);
    expect(status, ReminderScheduleStatus.scheduled);
    expect(requestFlags, [false]);
    expect(plugin.scheduledCalls, hasLength(1));
    final call = plugin.scheduledCalls.single;
    expect(call.id, followUpTopUpNotificationId);
    expect(call.title, followUpTopUpNotificationTitle);
    expect(call.body, followUpTopUpNotificationBody);
    expect(call.payload, encodeFollowUpTopUpPayload());
    expect(call.scheduledDate.isUtc, isTrue);
    expect(call.scheduledDate.isAtSameMomentAs(when), isTrue);
    expect(call.androidScheduleMode, AndroidScheduleMode.inexactAllowWhileIdle);
    expect(
      call.notificationDetails.android?.visibility,
      NotificationVisibility.private,
    );

    // Denied permission cancels any stale top-up without prompting.
    permitted = false;
    expect(
      await scheduler.scheduleTopUp(when),
      ReminderScheduleStatus.permissionDenied,
    );
    expect(requestFlags, [false, false]);
    expect(plugin.cancelledIds, [followUpTopUpNotificationId]);

    // Expired time cancels any stale top-up.
    permitted = true;
    expect(
      await scheduler.scheduleTopUp(DateTime.utc(2026, 11, 4, 9, 0)),
      ReminderScheduleStatus.expired,
    );
    expect(plugin.cancelledIds, [
      followUpTopUpNotificationId,
      followUpTopUpNotificationId,
    ]);

    // Explicit cancelTopUp cancels the fixed ID.
    await scheduler.cancelTopUp();
    expect(plugin.cancelledIds, hasLength(3));
    expect(plugin.cancelledIds.last, followUpTopUpNotificationId);

    // Noop returns unsupported and completes cleanly.
    expect(
      await const NoopFollowUpReminderScheduler().scheduleTopUp(when),
      ReminderScheduleStatus.unsupported,
    );
    await const NoopFollowUpReminderScheduler().cancelTopUp();
  });

  test('P3-05 FR-ACT-08 tapping top-up notification does not emit activity '
      'tap and pendingActivityIds ignores it', () async {
    final plugin = _FakeNotificationsPlugin()
      ..launchDetails = NotificationAppLaunchDetails(
        true,
        notificationResponse: NotificationResponse(
          notificationResponseType:
              NotificationResponseType.selectedNotification,
          id: followUpTopUpNotificationId,
          payload: encodeFollowUpTopUpPayload(),
        ),
      )
      ..pendingRequests = [
        PendingNotificationRequest(
          followUpNotificationId('act-1'),
          'Follow up: Sam',
          'Send brochure',
          encodeFollowUpPayload(conferenceId: 'conf-1', activityId: 'act-1'),
        ),
        PendingNotificationRequest(
          followUpTopUpNotificationId,
          followUpTopUpNotificationTitle,
          followUpTopUpNotificationBody,
          encodeFollowUpTopUpPayload(),
        ),
      ];
    final scheduler = LocalFollowUpReminderScheduler(plugin: plugin);
    addTearDown(scheduler.dispose);

    final received = <FollowUpNotificationTap>[];
    final sub = scheduler.taps.listen(received.add);
    addTearDown(sub.cancel);

    expect(await scheduler.takeInitialTap(), isNull);
    expect(await scheduler.pendingActivityIds(), {'act-1'});

    plugin.onResponse!(
      NotificationResponse(
        notificationResponseType: NotificationResponseType.selectedNotification,
        id: followUpTopUpNotificationId,
        payload: encodeFollowUpTopUpPayload(),
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(received, isEmpty);

    // Normal activity tap still emits.
    plugin.onResponse!(
      NotificationResponse(
        notificationResponseType: NotificationResponseType.selectedNotification,
        id: followUpNotificationId('act-1'),
        payload: encodeFollowUpPayload(
          conferenceId: 'conf-1',
          activityId: 'act-1',
        ),
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(received, const [
      FollowUpNotificationTap(conferenceId: 'conf-1', activityId: 'act-1'),
    ]);
  });

  test('P3-05 FR-ACT-08 colliding activities keep two scheduled notifications, '
      'cancel independently, and both appear in pendingActivityIds', () async {
    const collidingA = '12345678-1234-4234-8123-037bf588cc2c';
    const collidingB = '12345678-1234-4234-8123-c240ef55bc41';
    expect(followUpNotificationId(collidingA), 497348796);
    expect(followUpNotificationId(collidingB), 497348796);

    final now = DateTime.utc(2026, 11, 4, 10, 0);
    final plugin = _FakeNotificationsPlugin()..syncPendingStore = true;
    final scheduler = LocalFollowUpReminderScheduler(
      plugin: plugin,
      permissionCheck: ({required requestPermission}) async => true,
      clock: () => now,
    );
    addTearDown(scheduler.dispose);

    final actA = _activity(
      collidingA,
      reminderUtc: DateTime.utc(2026, 11, 5, 9, 0),
    );
    final actB = _activity(
      collidingB,
      reminderUtc: DateTime.utc(2026, 11, 5, 10, 0),
    );

    expect(await scheduler.schedule(actA), ReminderScheduleStatus.scheduled);
    expect(await scheduler.schedule(actB), ReminderScheduleStatus.scheduled);

    final idA = plugin.scheduledCalls[0].id;
    final idB = plugin.scheduledCalls[1].id;
    expect(idA, 497348796);
    expect(idB, 497348797);
    expect(idB, isNot(idA));
    expect(idB, isNot(followUpTopUpNotificationId));
    expect(idB, isNot(1001));
    expect(idB, greaterThanOrEqualTo(100000));

    final pending = await plugin.pendingNotificationRequests();
    expect(pending, hasLength(2));
    expect(await scheduler.pendingActivityIds(), {collidingA, collidingB});

    // Rescheduling the second activity reuses its probed ID.
    final actBUpdated = _activity(
      collidingB,
      reminderUtc: DateTime.utc(2026, 11, 6, 10, 0),
    );
    expect(
      await scheduler.schedule(actBUpdated),
      ReminderScheduleStatus.scheduled,
    );
    expect(plugin.scheduledCalls.last.id, 497348797);
    expect(await plugin.pendingNotificationRequests(), hasLength(2));

    // Cancelling the first leaves the second intact.
    await scheduler.cancel(collidingA);
    expect(plugin.cancelledIds, [497348796]);
    final afterCancelA = await plugin.pendingNotificationRequests();
    expect(afterCancelA, hasLength(1));
    expect(afterCancelA.single.id, 497348797);
    expect(await scheduler.pendingActivityIds(), {collidingB});

    // Reverse order on a fresh plugin: cancelling the second must not touch the first.
    final plugin2 = _FakeNotificationsPlugin()..syncPendingStore = true;
    final scheduler2 = LocalFollowUpReminderScheduler(
      plugin: plugin2,
      permissionCheck: ({required requestPermission}) async => true,
      clock: () => now,
    );
    addTearDown(scheduler2.dispose);

    expect(await scheduler2.schedule(actA), ReminderScheduleStatus.scheduled);
    expect(await scheduler2.schedule(actB), ReminderScheduleStatus.scheduled);
    expect(plugin2.scheduledCalls[0].id, 497348796);
    expect(plugin2.scheduledCalls[1].id, 497348797);

    await scheduler2.cancel(collidingB);
    expect(plugin2.cancelledIds, [497348797]);
    final afterCancelB = await plugin2.pendingNotificationRequests();
    expect(afterCancelB, hasLength(1));
    expect(afterCancelB.single.id, 497348796);
    expect(await scheduler2.pendingActivityIds(), {collidingA});
  });

  test('P3-05 FR-ACT-08 colliding active delivered notification is avoided on '
      'schedule and preserved when cancelling the other activity', () async {
    const collidingA = '12345678-1234-4234-8123-037bf588cc2c';
    const collidingB = '12345678-1234-4234-8123-c240ef55bc41';

    final now = DateTime.utc(2026, 11, 4, 10, 0);
    final plugin = _FakeNotificationsPlugin()
      ..syncPendingStore = true
      ..activeNotifications = [
        ActiveNotification(
          id: 497348796,
          title: 'Follow up: A',
          body: 'A',
          payload: encodeFollowUpPayload(
            conferenceId: 'conf-1',
            activityId: collidingA,
          ),
        ),
      ];
    final scheduler = LocalFollowUpReminderScheduler(
      plugin: plugin,
      permissionCheck: ({required requestPermission}) async => true,
      clock: () => now,
    );
    addTearDown(scheduler.dispose);

    final actB = _activity(
      collidingB,
      reminderUtc: DateTime.utc(2026, 11, 5, 10, 0),
    );
    expect(await scheduler.schedule(actB), ReminderScheduleStatus.scheduled);
    expect(plugin.scheduledCalls.single.id, 497348797);

    await scheduler.cancel(collidingB);
    expect(plugin.cancelledIds, [497348797]);
    expect(plugin.activeNotifications.map((n) => n.id), [497348796]);

    // Scheduling B again still avoids A's active alert; cancelling A clears 497348796
    // without touching B at 497348797.
    expect(await scheduler.schedule(actB), ReminderScheduleStatus.scheduled);
    expect(plugin.scheduledCalls.last.id, 497348797);
    plugin.cancelledIds.clear();

    await scheduler.cancel(collidingA);
    expect(plugin.cancelledIds, [497348796]);
    expect(plugin.activeNotifications, isEmpty);
    final remaining = await plugin.pendingNotificationRequests();
    expect(remaining.map((r) => r.id), [497348797]);
  });

  test('P3-05 FR-ACT-08 schedule and cancel fall back to hash id without '
      'throwing when OS listing fails', () async {
    const collidingA = '12345678-1234-4234-8123-037bf588cc2c';
    const collidingB = '12345678-1234-4234-8123-c240ef55bc41';
    final now = DateTime.utc(2026, 11, 4, 10, 0);

    // Case A: Both pendingNotificationRequests and getActiveNotifications fail.
    final pluginAllFail = _FakeNotificationsPlugin()
      ..throwOnPendingRequests = PlatformException(code: 'pending_failed')
      ..throwOnActiveNotifications = UnimplementedError('no active list');
    final schedulerAllFail = LocalFollowUpReminderScheduler(
      plugin: pluginAllFail,
      permissionCheck: ({required requestPermission}) async => true,
      clock: () => now,
    );
    addTearDown(schedulerAllFail.dispose);

    final actA = _activity(
      collidingA,
      reminderUtc: DateTime.utc(2026, 11, 5, 9, 0),
    );
    final actB = _activity(
      collidingB,
      reminderUtc: DateTime.utc(2026, 11, 5, 10, 0),
    );

    expect(
      await schedulerAllFail.schedule(actA),
      ReminderScheduleStatus.scheduled,
    );
    expect(pluginAllFail.scheduledCalls.single.id, 497348796);
    await schedulerAllFail.cancel(collidingA);
    expect(pluginAllFail.cancelledIds, [497348796]);

    // Case B: Only getActiveNotifications fails while pending list works.
    final pluginActiveFail = _FakeNotificationsPlugin()
      ..syncPendingStore = true
      ..throwOnActiveNotifications = UnimplementedError('no active list');
    final schedulerActiveFail = LocalFollowUpReminderScheduler(
      plugin: pluginActiveFail,
      permissionCheck: ({required requestPermission}) async => true,
      clock: () => now,
    );
    addTearDown(schedulerActiveFail.dispose);

    expect(
      await schedulerActiveFail.schedule(actA),
      ReminderScheduleStatus.scheduled,
    );
    expect(
      await schedulerActiveFail.schedule(actB),
      ReminderScheduleStatus.scheduled,
    );
    expect(pluginActiveFail.scheduledCalls[0].id, 497348796);
    expect(pluginActiveFail.scheduledCalls[1].id, 497348797);

    await schedulerActiveFail.cancel(collidingB);
    expect(pluginActiveFail.cancelledIds, [497348797]);
    final remaining = await pluginActiveFail.pendingNotificationRequests();
    expect(remaining.map((r) => r.id), [497348796]);
  });

  test('P3-05 FR-ACT-08 reconcile sequence reuses inventory with at most one '
      'pending and one active list call', () async {
    const collidingA = '12345678-1234-4234-8123-037bf588cc2c';
    const collidingB = '12345678-1234-4234-8123-c240ef55bc41';
    final now = DateTime.utc(2026, 11, 4, 10, 0);

    final plugin = _FakeNotificationsPlugin()
      ..syncPendingStore = true
      ..activeNotifications = [
        ActiveNotification(
          id: followUpNotificationId('delivered-active-1'),
          title: 'Follow up: Delivered',
          body: 'Already shown',
          payload: encodeFollowUpPayload(
            conferenceId: 'conf-1',
            activityId: 'delivered-active-1',
          ),
        ),
      ];
    plugin.seedPending([
      for (var i = 0; i < 10; i++)
        PendingNotificationRequest(
          followUpNotificationId('old-$i'),
          'Follow up: Old $i',
          'Old action $i',
          encodeFollowUpPayload(conferenceId: 'conf-1', activityId: 'old-$i'),
        ),
      PendingNotificationRequest(
        followUpTopUpNotificationId,
        followUpTopUpNotificationTitle,
        followUpTopUpNotificationBody,
        encodeFollowUpTopUpPayload(),
      ),
    ]);

    final scheduler = LocalFollowUpReminderScheduler(
      plugin: plugin,
      permissionCheck: ({required requestPermission}) async => true,
      clock: () => now,
    );
    addTearDown(scheduler.dispose);

    final pendingIds = await scheduler.pendingActivityIds();
    expect(pendingIds, {for (var i = 0; i < 10; i++) 'old-$i'});
    expect(plugin.pendingRequestsCalls, 1);
    expect(plugin.activeNotificationsCalls, 1);

    // Schedule 50 reminders: 48 distinct plus the two colliding IDs.
    for (var i = 0; i < 48; i++) {
      final status = await scheduler.schedule(
        _activity(
          'new-$i',
          reminderUtc: DateTime.utc(
            2026,
            11,
            5,
            9,
            0,
          ).add(Duration(minutes: i)),
        ),
      );
      expect(status, ReminderScheduleStatus.scheduled);
    }
    expect(
      await scheduler.schedule(
        _activity(collidingA, reminderUtc: DateTime.utc(2026, 11, 5, 11, 0)),
      ),
      ReminderScheduleStatus.scheduled,
    );
    expect(
      await scheduler.schedule(
        _activity(collidingB, reminderUtc: DateTime.utc(2026, 11, 5, 11, 5)),
      ),
      ReminderScheduleStatus.scheduled,
    );

    // Cancel all 10 old reminders.
    for (var i = 0; i < 10; i++) {
      await scheduler.cancel('old-$i');
    }

    // Top-up schedule/cancel must not touch the follow-up inventory.
    expect(
      await scheduler.scheduleTopUp(DateTime.utc(2026, 11, 6, 9, 0)),
      ReminderScheduleStatus.scheduled,
    );
    await scheduler.cancelTopUp();

    expect(plugin.pendingRequestsCalls, 1);
    expect(plugin.activeNotificationsCalls, 1);
    expect(plugin.scheduledCalls, hasLength(51)); // 50 reminders + 1 top-up
    expect(plugin.scheduledCalls[48].id, 497348796);
    expect(plugin.scheduledCalls[49].id, 497348797);
    expect(
      plugin.cancelledIds,
      containsAll([
        for (var i = 0; i < 10; i++) followUpNotificationId('old-$i'),
      ]),
    );
    expect(plugin.activeNotifications.map((n) => n.id), [
      followUpNotificationId('delivered-active-1'),
    ]);
  });

  test('P3-05 FR-ACT-08 schedule and cancel lazily load inventory once and '
      'update it for colliding activities without refreshing', () async {
    const collidingA = '12345678-1234-4234-8123-037bf588cc2c';
    const collidingB = '12345678-1234-4234-8123-c240ef55bc41';
    final now = DateTime.utc(2026, 11, 4, 10, 0);

    final plugin = _FakeNotificationsPlugin()..syncPendingStore = true;
    final scheduler = LocalFollowUpReminderScheduler(
      plugin: plugin,
      permissionCheck: ({required requestPermission}) async => true,
      clock: () => now,
    );
    addTearDown(scheduler.dispose);

    final actA = _activity(
      collidingA,
      reminderUtc: DateTime.utc(2026, 11, 5, 9, 0),
    );
    final actB = _activity(
      collidingB,
      reminderUtc: DateTime.utc(2026, 11, 5, 10, 0),
    );

    expect(await scheduler.schedule(actA), ReminderScheduleStatus.scheduled);
    expect(await scheduler.schedule(actB), ReminderScheduleStatus.scheduled);
    expect(plugin.scheduledCalls[0].id, 497348796);
    expect(plugin.scheduledCalls[1].id, 497348797);
    expect(plugin.pendingRequestsCalls, 1);
    expect(plugin.activeNotificationsCalls, 1);

    // Rescheduling collidingB reuses its probed ID without re-listing.
    expect(
      await scheduler.schedule(
        _activity(collidingB, reminderUtc: DateTime.utc(2026, 11, 6, 10, 0)),
      ),
      ReminderScheduleStatus.scheduled,
    );
    expect(plugin.scheduledCalls.last.id, 497348797);
    expect(plugin.pendingRequestsCalls, 1);
    expect(plugin.activeNotificationsCalls, 1);

    // Cancelling collidingA leaves collidingB intact without re-listing.
    await scheduler.cancel(collidingA);
    expect(plugin.cancelledIds, [497348796]);
    expect(plugin.pendingRequestsCalls, 1);
    expect(plugin.activeNotificationsCalls, 1);

    // After collidingA is cancelled, the hash ID 497348796 is no longer held by
    // another activity, so cancelling collidingB clears both its probed ID and
    // its unheld hash ID (matching resolveFollowUpCancelIds).
    await scheduler.cancel(collidingB);
    expect(plugin.cancelledIds, [497348796, 497348797, 497348796]);
    expect(plugin.pendingRequestsCalls, 1);
    expect(plugin.activeNotificationsCalls, 1);
  });

  test('P3-05 FR-ACT-08 schedule or cancel platform error drops cached '
      'inventory so next call reloads it', () async {
    final now = DateTime.utc(2026, 11, 4, 10, 0);
    final plugin = _FakeNotificationsPlugin()..syncPendingStore = true;
    final scheduler = LocalFollowUpReminderScheduler(
      plugin: plugin,
      permissionCheck: ({required requestPermission}) async => true,
      clock: () => now,
    );
    addTearDown(scheduler.dispose);

    expect(await scheduler.pendingActivityIds(), <String>{});
    expect(plugin.pendingRequestsCalls, 1);
    expect(plugin.activeNotificationsCalls, 1);

    expect(
      await scheduler.schedule(
        _activity('act-1', reminderUtc: DateTime.utc(2026, 11, 5, 9, 0)),
      ),
      ReminderScheduleStatus.scheduled,
    );
    expect(plugin.pendingRequestsCalls, 1);
    expect(plugin.activeNotificationsCalls, 1);

    // A platform error during schedule must drop the inventory so the next call
    // reloads it from the OS.
    plugin.throwOnSchedule = PlatformException(code: 'schedule_failed');
    expect(
      await scheduler.schedule(
        _activity('act-1', reminderUtc: DateTime.utc(2026, 11, 6, 9, 0)),
      ),
      ReminderScheduleStatus.unsupported,
    );
    plugin.throwOnSchedule = null;
    final pAfterScheduleErr = plugin.pendingRequestsCalls;
    final aAfterScheduleErr = plugin.activeNotificationsCalls;

    expect(
      await scheduler.schedule(
        _activity('act-2', reminderUtc: DateTime.utc(2026, 11, 6, 10, 0)),
      ),
      ReminderScheduleStatus.scheduled,
    );
    expect(plugin.pendingRequestsCalls, pAfterScheduleErr + 1);
    expect(plugin.activeNotificationsCalls, aAfterScheduleErr + 1);

    // A platform error during cancel must also drop the inventory.
    final pBeforeCancelErr = plugin.pendingRequestsCalls;
    final aBeforeCancelErr = plugin.activeNotificationsCalls;
    plugin.throwOnCancel = true;
    await scheduler.cancel('act-2');
    plugin.throwOnCancel = false;

    expect(
      await scheduler.schedule(
        _activity('act-3', reminderUtc: DateTime.utc(2026, 11, 6, 11, 0)),
      ),
      ReminderScheduleStatus.scheduled,
    );
    expect(plugin.pendingRequestsCalls, pBeforeCancelErr + 1);
    expect(plugin.activeNotificationsCalls, aBeforeCancelErr + 1);

    // Once reloaded, subsequent calls reuse the cached inventory again.
    expect(
      await scheduler.schedule(
        _activity('act-4', reminderUtc: DateTime.utc(2026, 11, 6, 12, 0)),
      ),
      ReminderScheduleStatus.scheduled,
    );
    expect(plugin.pendingRequestsCalls, pBeforeCancelErr + 1);
    expect(plugin.activeNotificationsCalls, aBeforeCancelErr + 1);
  });
}
