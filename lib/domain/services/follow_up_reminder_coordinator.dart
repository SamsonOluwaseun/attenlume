/// Coordinates follow-up reminder persistence with OS notification scheduling
/// across set, change, remove, mark done, delete, archive, restore, and app
/// start (P3-05, FR-ACT-08).
library;

import 'dart:async';

import '../../data/repositories/activity_repository.dart';
import '../../data/repositories/conference_repository.dart';
import '../../data/repositories/repository_support.dart';
import '../models/activity.dart';
import 'follow_up_reminder.dart';
import 'follow_up_reminder_scheduler.dart';

class FollowUpReminderCoordinator {
  FollowUpReminderCoordinator({
    required this.activities,
    required this.conferences,
    required this.scheduler,
    this.clock = systemUtcClock,
  });

  final ActivityRepository activities;
  final ConferenceRepository conferences;
  final FollowUpReminderScheduler scheduler;
  final UtcClock clock;

  Future<void> _pending = Future<void>.value();

  Future<T> _synchronized<T>(Future<T> Function() action) {
    final previous = _pending;
    final completer = Completer<void>();
    _pending = completer.future;
    return () async {
      await previous;
      try {
        return await action();
      } finally {
        completer.complete();
      }
    }();
  }

  bool _shouldSchedule(Activity activity, {required bool conferenceArchived}) {
    if (conferenceArchived) return false;
    if (activity.followUpDone) return false;
    if (!hasFollowUpAction(activity)) return false;
    final reminder = activity.followUpReminderUtc;
    if (reminder == null) return false;
    return reminder.toUtc().isAfter(clock().toUtc());
  }

  /// Saves [reminderUtc] on [activityId] and schedules it if the activity is
  /// eligible (non-archived conference, not done, non-blank follow-up action,
  /// and in the future). Requests notification permission when scheduling.
  Future<ReminderScheduleStatus> setReminder(
    String activityId,
    DateTime reminderUtc,
  ) => _synchronized(() async {
    final utc = reminderUtc.toUtc();
    await activities.setFollowUpReminder(activityId, utc);
    final activity = await activities.get(activityId);
    if (!utc.isAfter(clock().toUtc())) {
      await scheduler.cancel(activityId);
      return ReminderScheduleStatus.expired;
    }
    if (activity == null) {
      await scheduler.cancel(activityId);
      return ReminderScheduleStatus.unsupported;
    }
    final conference = await conferences.get(activity.conferenceId);
    if (conference == null ||
        conference.isArchived ||
        activity.followUpDone ||
        !hasFollowUpAction(activity)) {
      await scheduler.cancel(activityId);
      return ReminderScheduleStatus.savedWithoutAlert;
    }
    if (!_shouldSchedule(activity, conferenceArchived: false)) {
      await scheduler.cancel(activityId);
      final savedReminder = activity.followUpReminderUtc;
      if (savedReminder != null &&
          !savedReminder.toUtc().isAfter(clock().toUtc())) {
        return ReminderScheduleStatus.expired;
      }
      return ReminderScheduleStatus.savedWithoutAlert;
    }
    return scheduler.schedule(activity, requestPermission: true);
  });

  /// Removes the saved reminder time and cancels any scheduled notification.
  Future<void> removeReminder(String activityId) => _synchronized(() async {
    await activities.setFollowUpReminder(activityId, null);
    await scheduler.cancel(activityId);
  });

  /// Marks [activityId]'s follow-up done (cancelling its reminder) or reopens
  /// it (rescheduling without prompting if the reminder is still in the future).
  Future<void> markDone(String activityId, {bool done = true}) =>
      _synchronized(() async {
        await activities.markFollowUpDone(activityId, done: done);
        if (done) {
          await scheduler.cancel(activityId);
          return;
        }
        final activity = await activities.get(activityId);
        if (activity == null) return;
        final conference = await conferences.get(activity.conferenceId);
        if (conference != null &&
            _shouldSchedule(
              activity,
              conferenceArchived: conference.isArchived,
            )) {
          await scheduler.schedule(activity, requestPermission: false);
        }
      });

  /// Syncs scheduling for an activity after it has been created or edited.
  Future<ReminderScheduleStatus?> syncActivityAfterEdit(
    Activity activity, {
    bool requestPermission = false,
  }) => _synchronized(() async {
    final current = await activities.get(activity.id);
    if (current == null) {
      await scheduler.cancel(activity.id);
      return null;
    }
    if (current.followUpReminderUtc == null ||
        current.followUpDone ||
        !hasFollowUpAction(current)) {
      await scheduler.cancel(current.id);
      return null;
    }
    if (!current.followUpReminderUtc!.toUtc().isAfter(clock().toUtc())) {
      await scheduler.cancel(current.id);
      return requestPermission ? ReminderScheduleStatus.expired : null;
    }
    final conference = await conferences.get(current.conferenceId);
    if (conference == null || conference.isArchived) {
      await scheduler.cancel(current.id);
      return requestPermission
          ? ReminderScheduleStatus.savedWithoutAlert
          : null;
    }
    return scheduler.schedule(current, requestPermission: requestPermission);
  });

  /// Cancels the reminder for a deleted activity.
  Future<void> onActivityDeleted(String activityId) =>
      _synchronized(() => scheduler.cancel(activityId));

  /// Cancels reminders for every deleted activity ID in a conference.
  Future<void> onConferenceDeleted(Iterable<String> activityIds) =>
      _synchronized(() async {
        for (final id in activityIds) {
          await scheduler.cancel(id);
        }
      });

  /// Cancels all reminders belonging to an archived conference.
  Future<void> onConferenceArchived(String conferenceId) =>
      _synchronized(() async {
        final items = await activities.listWithFollowUpReminderForConference(
          conferenceId,
        );
        for (final item in items) {
          await scheduler.cancel(item.id);
        }
      });

  /// Reschedules future, not-done reminders for a restored/unarchived or
  /// freshly imported conference without prompting for permission.
  Future<void> onConferenceRestored(String conferenceId) =>
      _synchronized(() async {
        final conference = await conferences.get(conferenceId);
        if (conference == null || conference.isArchived) return;
        final items = await activities.listWithFollowUpReminderForConference(
          conferenceId,
        );
        for (final item in items) {
          final current = await activities.get(item.id);
          if (current == null) continue;
          final currentConference = await conferences.get(current.conferenceId);
          if (currentConference == null ||
              !_shouldSchedule(
                current,
                conferenceArchived: currentConference.isArchived,
              )) {
            continue;
          }
          await scheduler.schedule(current, requestPermission: false);
        }
      });

  /// Reschedules every future, not-done reminder across all non-archived
  /// conferences at app start without prompting for permission.
  Future<int> rescheduleAllPending() => _synchronized(() async {
    await scheduler.initialize();
    final pending = await activities.listPendingReminders();
    var count = 0;
    for (final item in pending) {
      final current = await activities.get(item.id);
      if (current == null) continue;
      final conference = await conferences.get(current.conferenceId);
      if (conference == null ||
          !_shouldSchedule(
            current,
            conferenceArchived: conference.isArchived,
          )) {
        continue;
      }
      final status = await scheduler.schedule(
        current,
        requestPermission: false,
      );
      if (status == ReminderScheduleStatus.scheduled) {
        count++;
      }
    }
    return count;
  });
}
