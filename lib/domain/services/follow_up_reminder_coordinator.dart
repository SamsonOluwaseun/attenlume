/// Coordinates follow-up reminder persistence with OS notification scheduling
/// across set, change, remove, mark done, delete, archive, restore, and app
/// start (P3-05, FR-ACT-08).
library;

import 'dart:async';
import 'dart:io';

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
    int? maxScheduledReminders,
  }) : assert(
         maxScheduledReminders == null || maxScheduledReminders >= 0,
         'maxScheduledReminders must be non-negative',
       ),
       maxScheduledReminders =
           maxScheduledReminders ?? defaultMaxScheduledReminders();

  /// Pending notification cap on iOS (headroom of 4 below iOS's 64-item
  /// UNUserNotificationCenter limit).
  static const int iosMaxScheduledReminders = 60;

  /// Pending notification cap on Android (headroom of 100 below Android
  /// AlarmManager's 500 alarms-per-UID limit).
  static const int androidMaxScheduledReminders = 400;

  /// How far ahead of the first overflow reminder to schedule the top-up
  /// prompt so waiting reminders sharing a boundary timestamp (such as
  /// "Tomorrow 09:00") are not already due when the prompt appears.
  static const Duration topUpLeadTime = Duration(hours: 1);

  /// Minimum delay from now when scheduling a top-up prompt.
  static const Duration minTopUpDelay = Duration(minutes: 1);

  /// Platform default cap for concurrently scheduled OS reminders, or `null`
  /// on desktop platforms without a small OS queue ceiling.
  static int? defaultMaxScheduledReminders({bool? isIOS, bool? isAndroid}) {
    if (isIOS ?? Platform.isIOS) return iosMaxScheduledReminders;
    if (isAndroid ?? Platform.isAndroid) {
      return androidMaxScheduledReminders;
    }
    return null;
  }

  final ActivityRepository activities;
  final ConferenceRepository conferences;
  final FollowUpReminderScheduler scheduler;
  final UtcClock clock;
  final int? maxScheduledReminders;

  Future<void> _pending = Future<void>.value();
  final Map<String, bool?> _knownScheduledIsPrivate = <String, bool?>{};
  DateTime? _knownScheduledTopUpUtc;
  // The first waiting reminder's time the scheduled top-up was for, and the
  // one a top-up has already fired for (Codex review round 25).
  DateTime? _knownScheduledTopUpOverflowUtc;
  DateTime? _promptedOverflowUtc;
  bool _hasReconciledOnce = false;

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

  static int _compareReminderOrder(Activity a, Activity b) {
    final byTime = a.followUpReminderUtc!.toUtc().compareTo(
      b.followUpReminderUtc!.toUtc(),
    );
    if (byTime != 0) return byTime;
    final byCreated = a.createdAt.toUtc().compareTo(b.createdAt.toUtc());
    if (byCreated != 0) return byCreated;
    return a.id.compareTo(b.id);
  }

  bool _shouldSchedule(Activity activity, {required bool conferenceArchived}) {
    if (conferenceArchived) return false;
    if (activity.followUpDone) return false;
    if (!hasFollowUpAction(activity)) return false;
    final reminder = activity.followUpReminderUtc;
    if (reminder == null) return false;
    return reminder.toUtc().isAfter(clock().toUtc());
  }

  Future<_ReconcileResult> _reconcile({
    String? targetActivityId,
    bool requestPermissionForTarget = false,
    bool targetBecamePrivate = false,
    Set<String> forceRescheduleIds = const {},
    Set<String> excludeActivityIds = const {},
    Set<String> excludeConferenceIds = const {},
    bool forceRescheduleAll = false,
    bool cancelAllOverflow = false,
  }) async {
    final pending = await activities.listPendingReminders();
    final nowUtc = clock().toUtc();
    final conferenceArchivedCache = <String, bool?>{};

    final eligible = <Activity>[];
    final elapsedEligibleIds = <String>{};
    for (final item in pending) {
      if (excludeActivityIds.contains(item.id) ||
          excludeConferenceIds.contains(item.conferenceId)) {
        continue;
      }
      final bool? archived;
      if (conferenceArchivedCache.containsKey(item.conferenceId)) {
        archived = conferenceArchivedCache[item.conferenceId];
      } else {
        final conference = await conferences.get(item.conferenceId);
        archived = conference?.isArchived;
        conferenceArchivedCache[item.conferenceId] = archived;
      }
      if (archived == null || archived) continue;
      if (item.followUpDone || !hasFollowUpAction(item)) continue;
      final reminder = item.followUpReminderUtc;
      if (reminder == null) continue;
      if (!reminder.toUtc().isAfter(nowUtc)) {
        // Leave elapsed-but-still-eligible reminders untouched: do not cancel
        // (may still be pending under inexactAllowWhileIdle or already shown
        // in the notification tray) and do not reschedule. Those still known
        // to be scheduled are counted against the cap below. If a
        // known-scheduled public reminder turned private, omit it from
        // elapsedEligibleIds so it is cancelled rather than left showing
        // public details.
        final turnedPrivate =
            item.isPrivate && _knownScheduledIsPrivate[item.id] == false;
        if (!turnedPrivate) {
          elapsedEligibleIds.add(item.id);
        }
        continue;
      }
      eligible.add(item);
    }

    eligible.sort(_compareReminderOrder);

    // Ask the OS what it still holds on every pass: at cold start to find
    // stale alarms, and later so reminders that have already fired stop
    // using a slot (Codex review round 22).
    Set<String>? osPendingIds;
    try {
      osPendingIds = await scheduler.pendingActivityIds();
    } on Object {
      osPendingIds = null;
    }
    // Merge on every successful read, so a failed first read or a failed
    // cancel is retried on a later pass (Codex review round 26).
    if (osPendingIds != null) {
      for (final id in osPendingIds) {
        _knownScheduledIsPrivate.putIfAbsent(id, () => null);
      }
    }

    // Count elapsed-but-eligible reminders that are still known scheduled
    // (including IDs seeded from pendingActivityIds() at cold start) against
    // the cap before filling the future window or promoting overflow, so
    // pending inexactAllowWhileIdle alarms cannot push total OS alarms over
    // the limit. Never cancel elapsed alarms to make room. One the OS no
    // longer reports as pending has fired and frees its slot; when the OS
    // cannot list pending alarms, count it to stay safe.
    final elapsedKnownScheduledCount = elapsedEligibleIds
        .where(
          (id) =>
              _knownScheduledIsPrivate.containsKey(id) &&
              (osPendingIds == null || osPendingIds.contains(id)) &&
              !(requestPermissionForTarget && id == targetActivityId),
        )
        .length;

    final cap = maxScheduledReminders;
    final int? remainingCap = cap == null
        ? null
        : (cap > elapsedKnownScheduledCount
              ? cap - elapsedKnownScheduledCount
              : 0);
    // When there is overflow and at least two slots remain, reserve one slot
    // for a generic "top-up" notification reminding the user to reopen the
    // app so waiting reminders can be scheduled (Codex review rounds 20 & 21).
    final hasInitialOverflow =
        remainingCap != null &&
        remainingCap >= 2 &&
        eligible.length > remainingCap;
    final int? windowCapacity = remainingCap == null
        ? null
        : hasInitialOverflow
        ? remainingCap - 1
        : remainingCap;
    final List<Activity> initialWindow;
    final List<Activity> initialOverflow;
    if (windowCapacity == null || eligible.length <= windowCapacity) {
      initialWindow = eligible;
      initialOverflow = const <Activity>[];
    } else {
      initialWindow = eligible.sublist(0, windowCapacity);
      initialOverflow = eligible.sublist(windowCapacity);
    }
    final initialWindowIds = <String>{
      for (final item in initialWindow) item.id,
    };

    // Cancel displaced future notifications and explicitly ineligible
    // notifications before scheduling new ones so we never transiently exceed
    // the platform's pending notification limit. Elapsed-but-eligible
    // reminders are left alone unless the user just edited that reminder.
    final shouldCancelAllOverflow = cancelAllOverflow || !_hasReconciledOnce;
    final idsToCancel = <String>{
      for (final id in _knownScheduledIsPrivate.keys)
        if (!initialWindowIds.contains(id) && !elapsedEligibleIds.contains(id))
          id,
      if (shouldCancelAllOverflow)
        for (final item in initialOverflow) item.id,
      if (targetActivityId != null &&
          !initialWindowIds.contains(targetActivityId) &&
          (!elapsedEligibleIds.contains(targetActivityId) ||
              requestPermissionForTarget))
        targetActivityId,
    };
    for (final id in idsToCancel) {
      await scheduler.cancel(id);
      _knownScheduledIsPrivate.remove(id);
    }

    // Cancel any existing top-up before scheduling newly fitting reminders so
    // the total OS notification count never transiently exceeds the cap.
    var cancelledTopUp = false;
    if (!hasInitialOverflow &&
        (_knownScheduledTopUpUtc != null ||
            !_hasReconciledOnce ||
            cancelAllOverflow)) {
      await scheduler.cancelTopUp();
      _knownScheduledTopUpUtc = null;
      cancelledTopUp = true;
    }

    var scheduledCount = 0;
    var filledSlots = 0;
    DateTime? lastWindowReminderUtc;
    void recordWindowReminderTime(DateTime reminderUtc) {
      final utc = reminderUtc.toUtc();
      if (lastWindowReminderUtc == null ||
          utc.isAfter(lastWindowReminderUtc!)) {
        lastWindowReminderUtc = utc;
      }
    }

    ReminderScheduleStatus? targetStatus;
    var sawPermissionDenied = false;
    var sawUnsupported = false;
    var stopNonTargetScheduling = false;

    final targetInOverflow =
        targetActivityId != null &&
        initialOverflow.any((item) => item.id == targetActivityId);
    var permissionRequestedForOverflow = false;
    var forceRescheduleWindow = false;
    if (requestPermissionForTarget && targetInOverflow) {
      final permitted = await scheduler.hasPermission();
      if (permitted != true) {
        permissionRequestedForOverflow = true;
        final granted = await scheduler.requestPermission();
        if (granted == true) {
          forceRescheduleWindow = true;
        } else if (granted == false) {
          sawPermissionDenied = true;
          stopNonTargetScheduling = true;
          for (final id in initialWindowIds) {
            _knownScheduledIsPrivate.remove(id);
          }
        } else {
          sawUnsupported = true;
          stopNonTargetScheduling = true;
        }
      }
    }

    Future<void> processCandidate(
      Activity candidate, {
      required bool isTarget,
    }) async {
      final needsSchedule =
          forceRescheduleAll ||
          forceRescheduleWindow ||
          isTarget ||
          forceRescheduleIds.contains(candidate.id) ||
          !_knownScheduledIsPrivate.containsKey(candidate.id) ||
          _knownScheduledIsPrivate[candidate.id] != candidate.isPrivate;
      if (!needsSchedule) {
        final candidateReminder = candidate.followUpReminderUtc;
        if (candidateReminder != null) {
          recordWindowReminderTime(candidateReminder);
        }
        filledSlots++;
        return;
      }

      final current = await activities.get(candidate.id);
      if (current == null ||
          excludeActivityIds.contains(current.id) ||
          excludeConferenceIds.contains(current.conferenceId)) {
        _knownScheduledIsPrivate.remove(candidate.id);
        return;
      }
      final conference = await conferences.get(current.conferenceId);
      final currentReminder = current.followUpReminderUtc;
      if (conference == null ||
          conference.isArchived ||
          current.followUpDone ||
          !hasFollowUpAction(current) ||
          currentReminder == null) {
        _knownScheduledIsPrivate.remove(candidate.id);
        return;
      }
      if (!currentReminder.toUtc().isAfter(clock().toUtc())) {
        if (isTarget && requestPermissionForTarget) {
          await scheduler.cancel(current.id);
          _knownScheduledIsPrivate.remove(current.id);
          targetStatus = ReminderScheduleStatus.expired;
        } else if (current.isPrivate &&
            ((isTarget && targetBecamePrivate) ||
                _knownScheduledIsPrivate[current.id] == false)) {
          await scheduler.cancel(current.id);
          _knownScheduledIsPrivate.remove(current.id);
        } else if (_knownScheduledIsPrivate.containsKey(current.id)) {
          filledSlots++;
        }
        return;
      }

      // A public alert already delivered stays in the tray when a future
      // replacement is scheduled, so a public-to-private change clears it
      // first (Codex review round 14). So does a reminder time the user has
      // just changed, so an obsolete due alert does not linger (round 17).
      if ((isTarget && requestPermissionForTarget) ||
          (current.isPrivate &&
              ((isTarget && targetBecamePrivate) ||
                  _knownScheduledIsPrivate[current.id] == false))) {
        await scheduler.cancel(current.id);
        _knownScheduledIsPrivate.remove(current.id);
      }

      final status = await scheduler.schedule(
        current,
        requestPermission:
            isTarget &&
            requestPermissionForTarget &&
            !permissionRequestedForOverflow,
      );
      if (isTarget) {
        targetStatus = status;
      }
      if (status == ReminderScheduleStatus.scheduled) {
        _knownScheduledIsPrivate[current.id] = current.isPrivate;
        recordWindowReminderTime(currentReminder);
        scheduledCount++;
        filledSlots++;
      } else {
        _knownScheduledIsPrivate.remove(current.id);
        if (status == ReminderScheduleStatus.permissionDenied) {
          sawPermissionDenied = true;
          if (!forceRescheduleAll) {
            stopNonTargetScheduling = true;
          }
        } else if (status == ReminderScheduleStatus.unsupported) {
          sawUnsupported = true;
          if (!forceRescheduleAll) {
            stopNonTargetScheduling = true;
          }
        }
      }
    }

    Activity? targetCandidate;
    if (targetActivityId != null &&
        initialWindowIds.contains(targetActivityId)) {
      for (final item in initialWindow) {
        if (item.id == targetActivityId) {
          targetCandidate = item;
          break;
        }
      }
    }
    if (targetCandidate != null) {
      await processCandidate(targetCandidate, isTarget: true);
    }

    for (final item in initialWindow) {
      if (targetCandidate != null && item.id == targetCandidate.id) continue;
      if (stopNonTargetScheduling) break;
      await processCandidate(item, isTarget: false);
    }

    var nextOverflowIndex = 0;
    if (windowCapacity != null &&
        !stopNonTargetScheduling &&
        !sawPermissionDenied &&
        !sawUnsupported) {
      for (; nextOverflowIndex < initialOverflow.length; nextOverflowIndex++) {
        if (filledSlots >= windowCapacity || stopNonTargetScheduling) break;
        final item = initialOverflow[nextOverflowIndex];
        await processCandidate(item, isTarget: item.id == targetActivityId);
      }
    }

    final topUpNowUtc = clock().toUtc();
    final elapsedPreviousTopUp =
        _knownScheduledTopUpUtc != null &&
        !_knownScheduledTopUpUtc!.isAfter(topUpNowUtc);
    if (elapsedPreviousTopUp) {
      _promptedOverflowUtc = _knownScheduledTopUpOverflowUtc;
    }
    final DateTime? firstWaitingUtc = nextOverflowIndex < initialOverflow.length
        ? initialOverflow[nextOverflowIndex].followUpReminderUtc?.toUtc()
        : null;
    // Once the user has been prompted for this group of waiting reminders,
    // prompt again only when a slot actually frees (the last scheduled
    // reminder's time), and not at all if that is no earlier than the waiting
    // reminders themselves, so opening the app does not just re-arm the
    // prompt a minute later (Codex review round 25).
    final alreadyPrompted =
        firstWaitingUtc != null &&
        _promptedOverflowUtc != null &&
        _promptedOverflowUtc!.isAtSameMomentAs(firstWaitingUtc);
    final promptWouldHelp =
        !alreadyPrompted ||
        (lastWindowReminderUtc != null &&
            lastWindowReminderUtc!.isBefore(firstWaitingUtc) &&
            lastWindowReminderUtc!.isAfter(topUpNowUtc));

    final needsTopUp =
        promptWouldHelp &&
        remainingCap != null &&
        remainingCap >= 2 &&
        !stopNonTargetScheduling &&
        !sawPermissionDenied &&
        !sawUnsupported &&
        lastWindowReminderUtc != null &&
        nextOverflowIndex < initialOverflow.length;

    if (needsTopUp) {
      final firstOverflowUtc = firstWaitingUtc!;
      final leadTimeUtc = firstOverflowUtc.subtract(topUpLeadTime);
      final targetTopUpUtc =
          !alreadyPrompted && leadTimeUtc.isBefore(lastWindowReminderUtc!)
          ? leadTimeUtc
          : lastWindowReminderUtc!;
      final minTopUpUtc = topUpNowUtc.add(minTopUpDelay);
      final topUpUtc = targetTopUpUtc.isBefore(minTopUpUtc)
          ? minTopUpUtc
          : targetTopUpUtc;
      final needsTopUpSchedule =
          forceRescheduleAll ||
          forceRescheduleWindow ||
          _knownScheduledTopUpUtc == null ||
          elapsedPreviousTopUp ||
          !_knownScheduledTopUpUtc!.isAtSameMomentAs(topUpUtc);
      if (needsTopUpSchedule) {
        if (elapsedPreviousTopUp) {
          await scheduler.cancelTopUp();
          _knownScheduledTopUpUtc = null;
        }
        final topUpStatus = await scheduler.scheduleTopUp(topUpUtc);
        if (topUpStatus == ReminderScheduleStatus.scheduled) {
          _knownScheduledTopUpUtc = topUpUtc;
          _knownScheduledTopUpOverflowUtc = firstOverflowUtc;
        } else {
          _knownScheduledTopUpUtc = null;
          _knownScheduledTopUpOverflowUtc = null;
        }
      }
    } else if (!cancelledTopUp &&
        (_knownScheduledTopUpUtc != null ||
            !_hasReconciledOnce ||
            cancelAllOverflow)) {
      await scheduler.cancelTopUp();
      _knownScheduledTopUpUtc = null;
      _knownScheduledTopUpOverflowUtc = null;
    }

    _hasReconciledOnce = true;

    ReminderScheduleStatus? resolvedTargetStatus;
    if (targetActivityId != null) {
      if (targetStatus != null) {
        resolvedTargetStatus = targetStatus;
      } else if (elapsedEligibleIds.contains(targetActivityId)) {
        resolvedTargetStatus = requestPermissionForTarget
            ? ReminderScheduleStatus.expired
            : null;
      } else if (!initialWindowIds.contains(targetActivityId)) {
        if (sawPermissionDenied) {
          resolvedTargetStatus = ReminderScheduleStatus.permissionDenied;
        } else if (sawUnsupported) {
          resolvedTargetStatus = ReminderScheduleStatus.unsupported;
        } else if (requestPermissionForTarget &&
            !permissionRequestedForOverflow &&
            await scheduler.hasPermission() == false) {
          resolvedTargetStatus = ReminderScheduleStatus.permissionDenied;
        } else if (permissionRequestedForOverflow) {
          final fresh = await activities.get(targetActivityId);
          if (fresh == null) {
            resolvedTargetStatus = ReminderScheduleStatus.unsupported;
          } else {
            final conf = await conferences.get(fresh.conferenceId);
            final reminder = fresh.followUpReminderUtc;
            if (conf == null ||
                conf.isArchived ||
                fresh.followUpDone ||
                !hasFollowUpAction(fresh) ||
                reminder == null) {
              resolvedTargetStatus = ReminderScheduleStatus.savedWithoutAlert;
            } else if (!reminder.toUtc().isAfter(clock().toUtc())) {
              resolvedTargetStatus = ReminderScheduleStatus.expired;
            } else {
              resolvedTargetStatus = ReminderScheduleStatus.queued;
            }
          }
        } else {
          resolvedTargetStatus = ReminderScheduleStatus.queued;
        }
      } else {
        final fresh = await activities.get(targetActivityId);
        if (fresh == null) {
          resolvedTargetStatus = ReminderScheduleStatus.unsupported;
        } else if (fresh.followUpReminderUtc != null &&
            !fresh.followUpReminderUtc!.toUtc().isAfter(clock().toUtc())) {
          resolvedTargetStatus = ReminderScheduleStatus.expired;
        } else {
          resolvedTargetStatus = ReminderScheduleStatus.savedWithoutAlert;
        }
      }
    }

    return _ReconcileResult(
      scheduledCount: scheduledCount,
      targetStatus: resolvedTargetStatus,
    );
  }

  /// Saves [reminderUtc] on [activityId] and schedules it if the activity is
  /// eligible and falls within the platform's earliest-reminder cap. Requests
  /// notification permission when scheduling.
  Future<ReminderScheduleStatus> setReminder(
    String activityId,
    DateTime reminderUtc,
  ) => _synchronized(() async {
    final utc = reminderUtc.toUtc();
    await activities.setFollowUpReminder(activityId, utc);
    final activity = await activities.get(activityId);
    if (!utc.isAfter(clock().toUtc())) {
      await scheduler.cancel(activityId);
      _knownScheduledIsPrivate.remove(activityId);
      await _reconcile();
      return ReminderScheduleStatus.expired;
    }
    if (activity == null) {
      await scheduler.cancel(activityId);
      _knownScheduledIsPrivate.remove(activityId);
      await _reconcile();
      return ReminderScheduleStatus.unsupported;
    }
    final conference = await conferences.get(activity.conferenceId);
    if (conference == null ||
        conference.isArchived ||
        activity.followUpDone ||
        !hasFollowUpAction(activity)) {
      await scheduler.cancel(activityId);
      _knownScheduledIsPrivate.remove(activityId);
      await _reconcile();
      return ReminderScheduleStatus.savedWithoutAlert;
    }
    if (!_shouldSchedule(activity, conferenceArchived: false)) {
      await scheduler.cancel(activityId);
      _knownScheduledIsPrivate.remove(activityId);
      await _reconcile();
      final savedReminder = activity.followUpReminderUtc;
      if (savedReminder != null &&
          !savedReminder.toUtc().isAfter(clock().toUtc())) {
        return ReminderScheduleStatus.expired;
      }
      return ReminderScheduleStatus.savedWithoutAlert;
    }
    final result = await _reconcile(
      targetActivityId: activityId,
      requestPermissionForTarget: true,
    );
    return result.targetStatus ?? ReminderScheduleStatus.savedWithoutAlert;
  });

  /// Removes the saved reminder time, cancels any scheduled notification, and
  /// promotes the next waiting reminder if one exists.
  Future<void> removeReminder(String activityId) => _synchronized(() async {
    await activities.setFollowUpReminder(activityId, null);
    await scheduler.cancel(activityId);
    _knownScheduledIsPrivate.remove(activityId);
    await _reconcile();
  });

  /// Marks [activityId]'s follow-up done (cancelling its reminder and
  /// replenishing the window) or reopens it (reconciling without prompting).
  Future<void> markDone(String activityId, {bool done = true}) =>
      _synchronized(() async {
        await activities.markFollowUpDone(activityId, done: done);
        if (done) {
          await scheduler.cancel(activityId);
          _knownScheduledIsPrivate.remove(activityId);
          await _reconcile();
          return;
        }
        await _reconcile(forceRescheduleIds: {activityId});
      });

  /// Syncs scheduling for an activity after it has been created or edited.
  ///
  /// Pass [previousIsPrivate] when known so that turning an activity private
  /// cancels an elapsed notification even if this coordinator instance has not
  /// yet scheduled it (for example after an app restart).
  Future<ReminderScheduleStatus?> syncActivityAfterEdit(
    Activity activity, {
    bool requestPermission = false,
    bool? previousIsPrivate,
  }) => _synchronized(() async {
    final current = await activities.get(activity.id);
    if (current == null ||
        current.followUpReminderUtc == null ||
        current.followUpDone ||
        !hasFollowUpAction(current)) {
      await scheduler.cancel(activity.id);
      _knownScheduledIsPrivate.remove(activity.id);
      await _reconcile();
      return null;
    }
    final isFuture = current.followUpReminderUtc!.toUtc().isAfter(
      clock().toUtc(),
    );
    if (!isFuture && requestPermission) {
      await scheduler.cancel(current.id);
      _knownScheduledIsPrivate.remove(current.id);
      await _reconcile();
      return ReminderScheduleStatus.expired;
    }
    final conference = await conferences.get(current.conferenceId);
    if (conference == null || conference.isArchived) {
      await scheduler.cancel(current.id);
      _knownScheduledIsPrivate.remove(current.id);
      await _reconcile();
      return requestPermission
          ? ReminderScheduleStatus.savedWithoutAlert
          : null;
    }
    if (!isFuture) {
      final becamePrivate =
          current.isPrivate &&
          (previousIsPrivate == false ||
              _knownScheduledIsPrivate[current.id] == false);
      if (becamePrivate) {
        await scheduler.cancel(current.id);
        _knownScheduledIsPrivate.remove(current.id);
      }
      await _reconcile();
      return null;
    }
    final result = await _reconcile(
      targetActivityId: current.id,
      requestPermissionForTarget: requestPermission,
      targetBecamePrivate: current.isPrivate && previousIsPrivate == false,
    );
    if (result.targetStatus == ReminderScheduleStatus.queued &&
        !requestPermission) {
      return null;
    }
    return result.targetStatus;
  });

  /// Cancels the reminder for a deleted activity and replenishes the window.
  Future<void> onActivityDeleted(String activityId) => _synchronized(() async {
    await scheduler.cancel(activityId);
    _knownScheduledIsPrivate.remove(activityId);
    await _reconcile(excludeActivityIds: {activityId});
  });

  /// Cancels reminders for every deleted activity ID in a conference and
  /// replenishes the window.
  Future<void> onConferenceDeleted(Iterable<String> activityIds) =>
      _synchronized(() async {
        final ids = activityIds.toSet();
        for (final id in ids) {
          await scheduler.cancel(id);
          _knownScheduledIsPrivate.remove(id);
        }
        await _reconcile(excludeActivityIds: ids);
      });

  /// Cancels all reminders belonging to an archived conference and replenishes
  /// the window from remaining active conferences.
  Future<void> onConferenceArchived(String conferenceId) =>
      _synchronized(() async {
        final items = await activities.listWithFollowUpReminderForConference(
          conferenceId,
        );
        for (final item in items) {
          await scheduler.cancel(item.id);
          _knownScheduledIsPrivate.remove(item.id);
        }
        await _reconcile(excludeConferenceIds: {conferenceId});
      });

  /// Reconciles reminders for a restored/unarchived or freshly imported
  /// conference without prompting for permission.
  Future<void> onConferenceRestored(String conferenceId) => _synchronized(
    () async {
      final conference = await conferences.get(conferenceId);
      if (conference == null || conference.isArchived) return;
      final items = await activities.listWithFollowUpReminderForConference(
        conferenceId,
      );
      await _reconcile(forceRescheduleIds: {for (final item in items) item.id});
    },
  );

  /// Reschedules the earliest eligible reminders up to [maxScheduledReminders]
  /// across all non-archived conferences without prompting for permission, and
  /// cancels any overflow notifications beyond the cap.
  Future<int> rescheduleAllPending() => _synchronized(() async {
    await scheduler.initialize();
    final result = await _reconcile(
      forceRescheduleAll: true,
      cancelAllOverflow: true,
    );
    return result.scheduledCount;
  });
}

class _ReconcileResult {
  const _ReconcileResult({required this.scheduledCount, this.targetStatus});

  final int scheduledCount;
  final ReminderScheduleStatus? targetStatus;
}
