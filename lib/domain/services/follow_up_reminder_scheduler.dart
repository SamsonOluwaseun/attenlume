/// Platform abstraction for scheduling follow-up reminder notifications
/// (P3-05, FR-ACT-08).
library;

import '../models/activity.dart';
import 'follow_up_reminder.dart';

/// Outcome of asking the platform to schedule a follow-up reminder.
enum ReminderScheduleStatus {
  /// Scheduled with the OS notification service.
  scheduled,

  /// The reminder time was no longer in the future when scheduling ran, so
  /// no notification was scheduled.
  expired,

  /// The reminder is saved and eligible, but earlier reminders already fill
  /// the platform's pending notification limit. It will be scheduled the next
  /// time the user opens Attenlume or as earlier reminders are cleared.
  queued,

  /// The reminder is saved in the database, but no OS notification was
  /// scheduled because the activity is not eligible for an alert (for
  /// example, its conference is archived or missing, the follow-up is marked
  /// done, or there is no follow-up action).
  savedWithoutAlert,

  /// The reminder is saved in the database, but notification permission is off.
  permissionDenied,

  /// This platform does not support scheduling local notifications; the
  /// follow-ups list still shows the reminder.
  unsupported,
}

/// Schedules and cancels local follow-up reminder notifications.
abstract interface class FollowUpReminderScheduler {
  /// Initializes the underlying notification plugin and tap callbacks.
  Future<void> initialize();

  /// Stream of notification taps received while the app is running or resumed.
  Stream<FollowUpNotificationTap> get taps;

  /// Returns and clears the notification tap that cold-launched the app, if any.
  Future<FollowUpNotificationTap?> takeInitialTap();

  /// Whether the app currently has permission to post notifications.
  /// Returns `null` when permission cannot be queried on this platform.
  Future<bool?> hasPermission();

  /// Requests OS notification permission if not yet granted (Android 13+ / iOS).
  ///
  /// Returns `true` when notifications are permitted, `false` when denied (or
  /// when the Android reminder channel is disabled), or `null` when
  /// notifications are unsupported on this platform. Never throws.
  Future<bool?> requestPermission();

  /// Schedules (or replaces) the notification for [activity].
  ///
  /// When [requestPermission] is true, asks the OS for notification permission
  /// if not yet granted (Android 13+ / iOS). Never throws on permission denial.
  Future<ReminderScheduleStatus> schedule(
    Activity activity, {
    bool requestPermission = false,
  });

  /// Cancels any scheduled or shown notification for [activityId].
  Future<void> cancel(String activityId);

  /// Schedules (or replaces) a single generic "top-up" notification at
  /// [whenUtc] reminding the user to reopen Attenlume so waiting overflow
  /// reminders can be scheduled. Never requests notification permission.
  Future<ReminderScheduleStatus> scheduleTopUp(DateTime whenUtc);

  /// Cancels any scheduled or shown overflow top-up notification.
  Future<void> cancelTopUp();

  /// Returns the activity IDs of follow-up reminders currently pending with
  /// the OS, or `null` when the platform cannot list pending notifications.
  ///
  /// Only includes notifications created by this feature; foreign
  /// notifications are ignored. Never throws.
  Future<Set<String>?> pendingActivityIds();
}

/// No-op scheduler used in tests or unsupported platforms.
class NoopFollowUpReminderScheduler implements FollowUpReminderScheduler {
  const NoopFollowUpReminderScheduler();

  @override
  Future<void> initialize() async {}

  @override
  Stream<FollowUpNotificationTap> get taps => const Stream.empty();

  @override
  Future<FollowUpNotificationTap?> takeInitialTap() async => null;

  @override
  Future<bool?> hasPermission() async => null;

  @override
  Future<bool?> requestPermission() async => null;

  @override
  Future<ReminderScheduleStatus> schedule(
    Activity activity, {
    bool requestPermission = false,
  }) async => ReminderScheduleStatus.unsupported;

  @override
  Future<void> cancel(String activityId) async {}

  @override
  Future<ReminderScheduleStatus> scheduleTopUp(DateTime whenUtc) async =>
      ReminderScheduleStatus.unsupported;

  @override
  Future<void> cancelTopUp() async {}

  @override
  Future<Set<String>?> pendingActivityIds() async => null;
}
