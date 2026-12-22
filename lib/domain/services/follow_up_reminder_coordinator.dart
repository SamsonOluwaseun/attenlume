/// Coordinates follow-up reminder persistence with OS notification scheduling
/// across set, change, remove, mark done, delete, archive, restore, and app
/// start (P3-05, FR-ACT-08).
library;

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
  ) async {
    await activities.setFollowUpReminder(activityId, reminderUtc.toUtc());
    final activity = await activities.get(activityId);
    if (activity == null) return ReminderScheduleStatus.scheduled;
    final conference = await conferences.get(activity.conferenceId);
    if (_shouldSchedule(
      activity,
      conferenceArchived: conference?.isArchived ?? false,
    )) {
      return scheduler.schedule(activity, requestPermission: true);
    }
    await scheduler.cancel(activityId);
    return ReminderScheduleStatus.scheduled;
  }

  /// Removes the saved reminder time and cancels any scheduled notification.
  Future<void> removeReminder(String activityId) async {
    await activities.setFollowUpReminder(activityId, null);
    await scheduler.cancel(activityId);
  }

  /// Marks [activityId]'s follow-up done (cancelling its reminder) or reopens
  /// it (rescheduling without prompting if the reminder is still in the future).
  Future<void> markDone(String activityId, {bool done = true}) async {
    await activities.markFollowUpDone(activityId, done: done);
    if (done) {
      await scheduler.cancel(activityId);
      return;
    }
    final activity = await activities.get(activityId);
    if (activity == null) return;
    final conference = await conferences.get(activity.conferenceId);
    if (_shouldSchedule(
      activity,
      conferenceArchived: conference?.isArchived ?? false,
    )) {
      await scheduler.schedule(activity, requestPermission: false);
    }
  }

  /// Syncs scheduling for an activity after it has been created or edited.
  Future<ReminderScheduleStatus?> syncActivityAfterEdit(
    Activity activity, {
    bool requestPermission = false,
  }) async {
    final conference = await conferences.get(activity.conferenceId);
    if (_shouldSchedule(
      activity,
      conferenceArchived: conference?.isArchived ?? false,
    )) {
      return scheduler.schedule(activity, requestPermission: requestPermission);
    }
    await scheduler.cancel(activity.id);
    return null;
  }

  /// Cancels the reminder for a deleted activity.
  Future<void> onActivityDeleted(String activityId) =>
      scheduler.cancel(activityId);

  /// Cancels reminders for every deleted activity ID in a conference.
  Future<void> onConferenceDeleted(Iterable<String> activityIds) async {
    for (final id in activityIds) {
      await scheduler.cancel(id);
    }
  }

  /// Cancels all reminders belonging to an archived conference.
  Future<void> onConferenceArchived(String conferenceId) async {
    final items = await activities.listWithFollowUpReminderForConference(
      conferenceId,
    );
    for (final item in items) {
      await scheduler.cancel(item.id);
    }
  }

  /// Reschedules future, not-done reminders for a restored/unarchived or
  /// freshly imported conference without prompting for permission.
  Future<void> onConferenceRestored(String conferenceId) async {
    final items = await activities.listWithFollowUpReminderForConference(
      conferenceId,
    );
    final now = clock().toUtc();
    for (final item in items) {
      if (!item.followUpDone &&
          hasFollowUpAction(item) &&
          item.followUpReminderUtc != null &&
          item.followUpReminderUtc!.toUtc().isAfter(now)) {
        await scheduler.schedule(item, requestPermission: false);
      }
    }
  }

  /// Reschedules every future, not-done reminder across all non-archived
  /// conferences at app start without prompting for permission.
  Future<int> rescheduleAllPending() async {
    await scheduler.initialize();
    final pending = await activities.listPendingReminders();
    final now = clock().toUtc();
    var count = 0;
    for (final item in pending) {
      final reminder = item.followUpReminderUtc;
      if (reminder != null && reminder.toUtc().isAfter(now)) {
        await scheduler.schedule(item, requestPermission: false);
        count++;
      }
    }
    return count;
  }
}
