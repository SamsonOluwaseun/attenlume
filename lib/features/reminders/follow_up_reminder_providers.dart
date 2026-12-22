import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:timezone/timezone.dart' as tz;

import '../../data/repositories/repository_providers.dart';
import '../../domain/services/activity_title.dart';
import '../../domain/services/device_timezone.dart';
import '../../domain/services/follow_up_reminder_coordinator.dart';
import '../../domain/services/follow_up_reminder_scheduler.dart';
import '../../platform/notifications/local_follow_up_reminder_scheduler.dart';

/// Current UTC clock for follow-up reminders. Overridden in tests.
final followUpClockProvider = Provider<DateTime Function()>(
  (ref) =>
      () => DateTime.now().toUtc(),
);

/// Device IANA timezone for local reminder preset calculation and formatting.
/// Refreshed on app resume so travellers see the current device zone.
final followUpTimezoneProvider = FutureProvider<String>((ref) async {
  ensureTimeZonesLoaded();
  final service = ref.watch(deviceTimezoneServiceProvider);
  try {
    final detected = await service.detectTimezone();
    if (tz.timeZoneDatabase.locations.containsKey(detected)) {
      return detected;
    }
  } catch (_) {
    // Platform channel unavailable or unknown timezone; fall back safely.
  }
  return DeviceTimezoneService.defaultFallbackTimezone;
});

/// Resolves the detected device timezone, awaiting [followUpTimezoneProvider]
/// while it is loading or refreshing, and falling back to [fallback] only on
/// error.
Future<String> resolveFollowUpTimezone(
  WidgetRef ref, {
  required String fallback,
}) async {
  try {
    return await ref.read(followUpTimezoneProvider.future);
  } on Object {
    return fallback;
  }
}

/// Whether follow-up notification permission is currently granted (`true`),
/// denied (`false`), or not applicable on this platform (`null`).
///
/// Checks without prompting the user. Refreshed on app resume so changes
/// made in system settings are reflected immediately.
final followUpNotificationPermissionProvider = FutureProvider<bool?>((ref) {
  return ref.watch(followUpReminderSchedulerProvider).hasPermission();
});

/// Platform notification scheduler for follow-up reminders (P3-05, FR-ACT-08).
/// Tests override this with a fake.
final followUpReminderSchedulerProvider = Provider<FollowUpReminderScheduler>((
  ref,
) {
  // Windows stays list-only because flutter_local_notifications_windows
  // requires MSVC ATL (atlbase.h), which is not installed in this toolchain.
  if (Platform.isAndroid || Platform.isIOS) {
    final scheduler = LocalFollowUpReminderScheduler();
    ref.onDispose(scheduler.dispose);
    return scheduler;
  }
  return const NoopFollowUpReminderScheduler();
});

/// Maximum number of earliest pending follow-up notifications kept
/// scheduled with the OS on this platform, or `null` for no cap.
/// Overridden in tests.
final followUpMaxScheduledRemindersProvider = Provider<int?>(
  (ref) => FollowUpReminderCoordinator.defaultMaxScheduledReminders(),
);

/// Coordinates database updates with reminder scheduling across the app.
final followUpReminderCoordinatorProvider =
    Provider<FollowUpReminderCoordinator>((ref) {
      return FollowUpReminderCoordinator(
        activities: ref.watch(activityRepositoryProvider),
        conferences: ref.watch(conferenceRepositoryProvider),
        scheduler: ref.watch(followUpReminderSchedulerProvider),
        clock: ref.watch(followUpClockProvider),
        maxScheduledReminders: ref.watch(followUpMaxScheduledRemindersProvider),
      );
    });

/// Bumped when a screen opened from a reminder notification closes, so
/// conference screens already open underneath reload what may have changed
/// there (marked done, edited, deleted) (Codex review round 15).
final followUpChangesProvider = Provider<ValueNotifier<int>>((ref) {
  final changes = ValueNotifier<int>(0);
  ref.onDispose(changes.dispose);
  return changes;
});
