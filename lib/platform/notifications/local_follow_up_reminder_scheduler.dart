/// `flutter_local_notifications` implementation of
/// [FollowUpReminderScheduler] (P3-05, FR-ACT-08).
///
/// Android uses `AndroidScheduleMode.inexactAllowWhileIdle` only (no exact
/// alarm permissions, Play policy). iOS reuses the plugin once the Mac adds
/// the `UNUserNotificationCenter` delegate hook. Windows uses
/// [NoopFollowUpReminderScheduler] (list-only) because
/// `flutter_local_notifications_windows` requires MSVC ATL (`atlbase.h`).
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:timezone/timezone.dart' as tz;

import '../../domain/models/activity.dart';
import '../../domain/services/activity_title.dart';
import '../../domain/services/follow_up_reminder.dart';
import '../../domain/services/follow_up_reminder_scheduler.dart';

class LocalFollowUpReminderScheduler implements FollowUpReminderScheduler {
  LocalFollowUpReminderScheduler({
    FlutterLocalNotificationsPlugin? plugin,
    this._permissionCheck,
    this._androidChannelsCheck,
    this._isAndroid,
    this._clock,
  }) : _plugin = plugin ?? FlutterLocalNotificationsPlugin();

  static const channelId = 'attenlume_follow_up_reminders';
  static const channelName = 'Follow-up reminders';
  static const channelDescription =
      'Reminders to follow up after conference conversations';
  static const _notificationDetails = NotificationDetails(
    android: AndroidNotificationDetails(
      channelId,
      channelName,
      channelDescription: channelDescription,
      importance: Importance.high,
      priority: Priority.high,
      visibility: NotificationVisibility.private,
      icon: '@drawable/ic_tile_record',
    ),
    iOS: DarwinNotificationDetails(
      presentAlert: true,
      presentBadge: true,
      presentSound: true,
    ),
  );

  final FlutterLocalNotificationsPlugin _plugin;
  final Future<bool> Function({required bool requestPermission})?
  _permissionCheck;
  final Future<List<AndroidNotificationChannel>?> Function()?
  _androidChannelsCheck;
  final bool? _isAndroid;
  final DateTime Function()? _clock;

  bool get _runningOnAndroid => _isAndroid ?? Platform.isAndroid;

  /// Returns `false` only when [channelId] exists and its importance is
  /// [Importance.none]. Missing channels (not yet created or pre-Android 8.0)
  /// and `null` lists are treated as enabled.
  static bool isReminderChannelEnabled(
    List<AndroidNotificationChannel>? channels,
  ) {
    if (channels == null) return true;
    for (final channel in channels) {
      if (channel.id == channelId) {
        return channel.importance != Importance.none;
      }
    }
    // Channel not yet created (or pre-Android 8.0): treat as enabled.
    return true;
  }

  Future<bool> _isReminderChannelEnabled([
    AndroidFlutterLocalNotificationsPlugin? android,
  ]) async {
    final override = _androidChannelsCheck;
    try {
      final channels = override != null
          ? await override()
          : await android?.getNotificationChannels();
      return isReminderChannelEnabled(channels);
    } on Object {
      // Fail open if channel inspection throws on an unusual device, rather
      // than cancelling an active alarm or reporting unsupported.
      return true;
    }
  }

  final _taps = StreamController<FollowUpNotificationTap>.broadcast();
  _FollowUpNotificationInventory? _inventory;
  bool _initialized = false;
  bool _initFailed = false;
  bool _checkedInitialTap = false;
  bool _disposed = false;

  @override
  Stream<FollowUpNotificationTap> get taps => _taps.stream;

  @override
  Future<void> initialize() async {
    if (_initialized || _initFailed) return;
    try {
      ensureTimeZonesLoaded();
      const settings = InitializationSettings(
        android: AndroidInitializationSettings('@drawable/ic_tile_record'),
        // Request permission when the user first sets a reminder, not at
        // cold launch (calm UX, ADR-029).
        iOS: DarwinInitializationSettings(
          requestAlertPermission: false,
          requestBadgePermission: false,
          requestSoundPermission: false,
        ),
      );
      await _plugin.initialize(
        settings: settings,
        onDidReceiveNotificationResponse: _handleResponse,
      );
      _initialized = true;
    } on MissingPluginException {
      _initFailed = true;
    } on UnsupportedError {
      _initFailed = true;
    } on PlatformException {
      _initFailed = true;
    } on ArgumentError {
      _initFailed = true;
    } on Object {
      _initFailed = true;
    }
  }

  void _handleResponse(NotificationResponse response) {
    if (isFollowUpTopUpPayload(response.payload)) return;
    final tap = decodeFollowUpPayload(response.payload);
    if (tap != null && !_disposed && !_taps.isClosed) {
      _taps.add(tap);
    }
  }

  @override
  Future<FollowUpNotificationTap?> takeInitialTap() async {
    if (_checkedInitialTap) return null;
    _checkedInitialTap = true;
    await initialize();
    if (!_initialized) return null;
    try {
      final details = await _plugin.getNotificationAppLaunchDetails();
      if (details?.didNotificationLaunchApp != true) return null;
      final payload = details?.notificationResponse?.payload;
      if (isFollowUpTopUpPayload(payload)) return null;
      return decodeFollowUpPayload(payload);
    } on MissingPluginException {
      return null;
    } on UnsupportedError {
      return null;
    } on PlatformException {
      return null;
    } on Object {
      return null;
    }
  }

  @override
  Future<bool?> hasPermission() async {
    final override = _permissionCheck;
    if (override != null) {
      await initialize();
      if (!_initialized) return null;
      try {
        final permitted = await override(requestPermission: false);
        if (!permitted) return false;
        if (_androidChannelsCheck != null) {
          return await _isReminderChannelEnabled();
        }
        return true;
      } on Object {
        return null;
      }
    }
    if (!_runningOnAndroid && !Platform.isIOS) return null;
    await initialize();
    if (!_initialized) return null;
    try {
      if (_runningOnAndroid) {
        final android = _plugin
            .resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin
            >();
        final enabled = await android?.areNotificationsEnabled();
        if (enabled != true) return enabled;
        return await _isReminderChannelEnabled(android);
      }
      if (Platform.isIOS) {
        final ios = _plugin
            .resolvePlatformSpecificImplementation<
              IOSFlutterLocalNotificationsPlugin
            >();
        final options = await ios?.checkPermissions();
        if (options == null) return null;
        return options.isEnabled || options.isAlertEnabled;
      }
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    } on Object {
      return null;
    }
    return null;
  }

  @override
  Future<bool?> requestPermission() async {
    final override = _permissionCheck;
    if (override == null && !_runningOnAndroid && !Platform.isIOS) {
      return null;
    }
    await initialize();
    if (!_initialized) return null;
    try {
      return await _ensurePermission(requestPermission: true);
    } on Object {
      return null;
    }
  }

  Future<bool> _ensurePermission({required bool requestPermission}) async {
    final override = _permissionCheck;
    if (override != null) {
      final permitted = await override(requestPermission: requestPermission);
      if (!permitted) return false;
      if (_androidChannelsCheck != null) {
        return await _isReminderChannelEnabled();
      }
      return true;
    }
    if (_runningOnAndroid) {
      final android = _plugin
          .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin
          >();
      if (android == null) return false;
      var enabled = await android.areNotificationsEnabled() == true;
      if (!enabled) {
        if (!requestPermission) return false;
        enabled = await android.requestNotificationsPermission() == true;
        if (!enabled) return false;
      }
      return await _isReminderChannelEnabled(android);
    }
    if (Platform.isIOS) {
      final ios = _plugin
          .resolvePlatformSpecificImplementation<
            IOSFlutterLocalNotificationsPlugin
          >();
      if (ios == null) return false;
      final current = await ios.checkPermissions();
      if (current != null && (current.isEnabled || current.isAlertEnabled)) {
        return true;
      }
      if (!requestPermission) return false;
      final granted = await ios.requestPermissions(
        alert: true,
        badge: true,
        sound: true,
      );
      return granted == true;
    }
    // Windows toast notifications do not expose a runtime permission prompt.
    return true;
  }

  @override
  Future<ReminderScheduleStatus> schedule(
    Activity activity, {
    bool requestPermission = false,
  }) async {
    final reminderUtc = activity.followUpReminderUtc;
    if (reminderUtc == null) return ReminderScheduleStatus.unsupported;
    await initialize();
    if (!_initialized) return ReminderScheduleStatus.unsupported;

    try {
      ensureTimeZonesLoaded();
      // Schedule one-off reminders in UTC so Android's wall-clock + zone
      // reconstruction (and iOS UNCalendarNotificationTrigger components)
      // cannot shift an hour early across a DST fall-back overlap.
      final scheduledDate = tz.TZDateTime.from(reminderUtc.toUtc(), tz.UTC);
      tz.TZDateTime nowUtc() => _clock != null
          ? tz.TZDateTime.from(_clock().toUtc(), tz.UTC)
          : tz.TZDateTime.now(tz.UTC);

      if (!scheduledDate.isAfter(nowUtc())) {
        await _bestEffortCancel(activity.id);
        return ReminderScheduleStatus.expired;
      }

      final permitted = await _ensurePermission(
        requestPermission: requestPermission,
      );
      if (!permitted) {
        // Cancel any previously scheduled notification so disabling
        // notifications cannot leave an older alarm at the stale time.
        await _bestEffortCancel(activity.id);
        return ReminderScheduleStatus.permissionDenied;
      }

      if (!scheduledDate.isAfter(nowUtc())) {
        await _bestEffortCancel(activity.id);
        return ReminderScheduleStatus.expired;
      }

      final inventory = _inventory ?? await _loadInventory();
      final notificationId = inventory == null
          ? followUpNotificationId(activity.id)
          : inventory.resolveNotificationId(activity.id);
      final payload = encodeFollowUpPayload(
        conferenceId: activity.conferenceId,
        activityId: activity.id,
      );

      await _plugin.zonedSchedule(
        id: notificationId,
        scheduledDate: scheduledDate,
        notificationDetails: _notificationDetails,
        // Play policy: inexact alarms only; no SCHEDULE_EXACT_ALARM /
        // USE_EXACT_ALARM permissions.
        androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
        title: followUpNotificationTitle(activity),
        body: followUpNotificationBody(activity),
        payload: payload,
      );
      _inventory?.recordScheduled(
        id: notificationId,
        activityId: activity.id,
        payload: payload,
      );
      return ReminderScheduleStatus.scheduled;
    } on Object {
      // Drop the cached inventory so the next call reloads fresh state after
      // a failed platform schedule. Cancel any previously scheduled notification
      // so a failed replacement cannot leave an older alarm at the stale time.
      _inventory = null;
      await _bestEffortCancel(activity.id);
      _inventory = null;
      return ReminderScheduleStatus.unsupported;
    }
  }

  Future<
    ({
      bool pendingListed,
      Set<String> pendingActivityIds,
      _FollowUpNotificationInventory? inventory,
    })
  >
  _fetchInventory() async {
    var pendingListed = false;
    var activeListed = false;
    final inventory = _FollowUpNotificationInventory();
    final pendingIds = <String>{};
    try {
      final pending = await _plugin.pendingNotificationRequests();
      pendingListed = true;
      for (final request in pending) {
        final activityId = inventory.recordFromOs(
          id: request.id,
          payload: request.payload,
        );
        if (activityId != null) {
          pendingIds.add(activityId);
        }
      }
    } on Object {
      // Ignore pending-list failures; active notifications or hash fallback still apply.
    }
    try {
      final active = await _plugin.getActiveNotifications();
      activeListed = true;
      for (final notification in active) {
        final id = notification.id;
        if (id != null) {
          inventory.recordFromOs(id: id, payload: notification.payload);
        }
      }
    } on Object {
      // Unsupported or unavailable on this platform; proceed with what we have.
    }
    if (pendingListed) {
      _inventory = inventory;
    } else {
      _inventory = null;
    }
    return (
      pendingListed: pendingListed,
      pendingActivityIds: pendingIds,
      inventory: (pendingListed || activeListed) ? inventory : null,
    );
  }

  Future<_FollowUpNotificationInventory?> _loadInventory() async =>
      (await _fetchInventory()).inventory;

  Future<void> _bestEffortCancel(String activityId) async {
    try {
      await cancel(activityId);
    } on Object {
      // Never let a cleanup cancellation failure escape or mask the result.
    }
  }

  @override
  Future<void> cancel(String activityId) async {
    await initialize();
    if (!_initialized) return;
    final inventory = _inventory ?? await _loadInventory();
    final idsToCancel = inventory == null
        ? [followUpNotificationId(activityId)]
        : inventory.resolveCancelIds(activityId);
    for (final id in idsToCancel) {
      try {
        await _plugin.cancel(id: id);
        _inventory?.removeId(id);
      } on MissingPluginException {
        _inventory = null;
      } on UnsupportedError {
        _inventory = null;
      } on PlatformException {
        _inventory = null;
      } on ArgumentError {
        _inventory = null;
      } on Object {
        _inventory = null;
      }
    }
  }

  @override
  Future<ReminderScheduleStatus> scheduleTopUp(DateTime whenUtc) async {
    await initialize();
    if (!_initialized) return ReminderScheduleStatus.unsupported;

    try {
      ensureTimeZonesLoaded();
      final scheduledDate = tz.TZDateTime.from(whenUtc.toUtc(), tz.UTC);
      tz.TZDateTime nowUtc() => _clock != null
          ? tz.TZDateTime.from(_clock().toUtc(), tz.UTC)
          : tz.TZDateTime.now(tz.UTC);

      if (!scheduledDate.isAfter(nowUtc())) {
        await _bestEffortCancelTopUp();
        return ReminderScheduleStatus.expired;
      }

      final permitted = await _ensurePermission(requestPermission: false);
      if (!permitted) {
        await _bestEffortCancelTopUp();
        return ReminderScheduleStatus.permissionDenied;
      }

      if (!scheduledDate.isAfter(nowUtc())) {
        await _bestEffortCancelTopUp();
        return ReminderScheduleStatus.expired;
      }

      await _plugin.zonedSchedule(
        id: followUpTopUpNotificationId,
        scheduledDate: scheduledDate,
        notificationDetails: _notificationDetails,
        // Play policy: inexact alarms only; no SCHEDULE_EXACT_ALARM /
        // USE_EXACT_ALARM permissions.
        androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
        title: followUpTopUpNotificationTitle,
        body: followUpTopUpNotificationBody,
        payload: encodeFollowUpTopUpPayload(),
      );
      return ReminderScheduleStatus.scheduled;
    } on Object {
      await _bestEffortCancelTopUp();
      return ReminderScheduleStatus.unsupported;
    }
  }

  Future<void> _bestEffortCancelTopUp() async {
    try {
      await cancelTopUp();
    } on Object {
      // Never let a cleanup cancellation failure escape or mask the result.
    }
  }

  @override
  Future<void> cancelTopUp() async {
    await initialize();
    if (!_initialized) return;
    try {
      await _plugin.cancel(id: followUpTopUpNotificationId);
    } on MissingPluginException {
      // Unsupported in this environment.
    } on UnsupportedError {
      // Unsupported in this environment.
    } on PlatformException {
      // Keep the app usable even if the OS notification store rejects cancel.
    } on ArgumentError {
      // Ignore invalid notification state on desktop.
    } on Object {
      // Ignore best-effort cancel errors.
    }
  }

  @override
  Future<Set<String>?> pendingActivityIds() async {
    await initialize();
    if (!_initialized) return null;
    final result = await _fetchInventory();
    return result.pendingListed ? result.pendingActivityIds : null;
  }

  Future<void> dispose() async {
    _disposed = true;
    _inventory = null;
    await _taps.close();
  }
}

/// Indexed in-memory mirror of follow-up notifications across pending requests
/// and active delivered alerts so `schedule()` and `cancel()` avoid re-listing
/// and re-decoding every OS notification on each call.
class _FollowUpNotificationInventory {
  final Map<int, String> idToPayload = <int, String>{};
  final Map<int, Set<String>> _idToActivities = <int, Set<String>>{};
  final Map<String, Set<int>> _activityToIds = <String, Set<int>>{};

  String? recordFromOs({required int id, required String? payload}) {
    if (!isFollowUpNotificationId(id) ||
        id == followUpTopUpNotificationId ||
        isFollowUpTopUpPayload(payload)) {
      return null;
    }
    final tap = decodeFollowUpPayload(payload);
    if (tap == null || payload == null) return null;
    idToPayload[id] = payload;
    _idToActivities.putIfAbsent(id, () => <String>{}).add(tap.activityId);
    _activityToIds.putIfAbsent(tap.activityId, () => <int>{}).add(id);
    return tap.activityId;
  }

  void recordScheduled({
    required int id,
    required String activityId,
    required String payload,
  }) {
    if (!isFollowUpNotificationId(id) || id == followUpTopUpNotificationId) {
      return;
    }
    removeId(id);
    idToPayload[id] = payload;
    _idToActivities[id] = <String>{activityId};
    _activityToIds.putIfAbsent(activityId, () => <int>{}).add(id);
  }

  void removeId(int id) {
    idToPayload.remove(id);
    final owners = _idToActivities.remove(id);
    if (owners == null) return;
    for (final activityId in owners) {
      final ids = _activityToIds[activityId];
      if (ids == null) continue;
      ids.remove(id);
      if (ids.isEmpty) {
        _activityToIds.remove(activityId);
      }
    }
  }

  bool _isHeldByOther(int id, String activityId) {
    final owners = _idToActivities[id];
    if (owners == null || owners.isEmpty) return false;
    return owners.length > 1 || !owners.contains(activityId);
  }

  int resolveNotificationId(String activityId) {
    final ownIds = _activityToIds[activityId];
    if (ownIds != null) {
      for (final id in ownIds) {
        if (isFollowUpNotificationId(id) && !_isHeldByOther(id, activityId)) {
          return id;
        }
      }
    }
    final baseId = followUpNotificationId(activityId);
    var candidate = baseId;
    while (_isHeldByOther(candidate, activityId) ||
        !isFollowUpNotificationId(candidate)) {
      candidate = candidate >= followUpNotificationIdMax
          ? followUpNotificationIdMin
          : candidate + 1;
      if (candidate == baseId) return baseId;
    }
    return candidate;
  }

  List<int> resolveCancelIds(String activityId) {
    final idsToCancel = <int>{};
    final ownIds = _activityToIds[activityId];
    if (ownIds != null) {
      for (final id in ownIds) {
        if (isFollowUpNotificationId(id)) {
          idsToCancel.add(id);
        }
      }
    }
    final hashId = followUpNotificationId(activityId);
    if (!_isHeldByOther(hashId, activityId)) {
      idsToCancel.add(hashId);
    }
    return idsToCancel.toList();
  }
}
