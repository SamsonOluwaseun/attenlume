import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_timezone/flutter_timezone.dart';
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
/// Resolves directly without a timeout timer so widget tests do not retain
/// pending timers after disposal.
final followUpTimezoneProvider = FutureProvider<String>((ref) async {
  ensureTimeZonesLoaded();
  try {
    final info = await FlutterTimezone.getLocalTimezone();
    final detected = info.identifier;
    if (tz.timeZoneDatabase.locations.containsKey(detected)) {
      return detected;
    }
  } catch (_) {
    // Platform channel unavailable or unknown timezone; fall back safely.
  }
  return DeviceTimezoneService.defaultFallbackTimezone;
});

/// Platform notification scheduler for follow-up reminders (P3-05, FR-ACT-08).
/// Tests override this with a fake.
final followUpReminderSchedulerProvider = Provider<FollowUpReminderScheduler>((
  ref,
) {
  // Windows stays list-only because flutter_local_notifications_windows
  // requires MSVC ATL (atlbase.h), which is not installed in this toolchain.
  if (Platform.isAndroid || Platform.isIOS) {
    final scheduler = LocalFollowUpReminderScheduler(
      timezoneService: ref.watch(deviceTimezoneServiceProvider),
    );
    ref.onDispose(scheduler.dispose);
    return scheduler;
  }
  return const NoopFollowUpReminderScheduler();
});

/// Coordinates database updates with reminder scheduling across the app.
final followUpReminderCoordinatorProvider =
    Provider<FollowUpReminderCoordinator>((ref) {
      return FollowUpReminderCoordinator(
        activities: ref.watch(activityRepositoryProvider),
        conferences: ref.watch(conferenceRepositoryProvider),
        scheduler: ref.watch(followUpReminderSchedulerProvider),
        clock: ref.watch(followUpClockProvider),
      );
    });
