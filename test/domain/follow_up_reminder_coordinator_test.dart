import 'dart:async';

import 'package:attenlume/data/local_database/app_database.dart';
import 'package:attenlume/data/repositories/activity_repository.dart';
import 'package:attenlume/data/repositories/conference_repository.dart';
import 'package:attenlume/domain/models/activity.dart';
import 'package:attenlume/domain/models/conference.dart';
import 'package:attenlume/domain/services/follow_up_reminder.dart';
import 'package:attenlume/domain/services/follow_up_reminder_coordinator.dart';
import 'package:attenlume/domain/services/follow_up_reminder_scheduler.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';

import '../fixtures/fixtures.dart';

class _MissingConferenceRepository extends ConferenceRepository {
  _MissingConferenceRepository(super.db);

  @override
  Future<Conference?> get(String id) async => null;
}

class _DoneAfterSetActivityRepository extends ActivityRepository {
  _DoneAfterSetActivityRepository(super.db);

  @override
  Future<void> setFollowUpReminder(String id, DateTime? reminderUtc) async {
    await super.setFollowUpReminder(id, reminderUtc);
    await super.markFollowUpDone(id, done: true);
  }
}

class FakeFollowUpReminderScheduler implements FollowUpReminderScheduler {
  FakeFollowUpReminderScheduler({
    this.scheduleResult = ReminderScheduleStatus.scheduled,
    this.onPendingActivityIds,
  });

  ReminderScheduleStatus scheduleResult;
  bool initialized = false;
  final scheduled = <(Activity, bool)>[];
  final cancelled = <String>[];
  final events = <String>[];
  final activeScheduledIds = <String>{};
  DateTime? activeTopUpUtc;
  final scheduledTopUps = <DateTime>[];
  int cancelTopUpCalls = 0;
  int maxConcurrentScheduled = 0;
  int permissionRequestCount = 0;
  int pendingActivityIdsCallCount = 0;
  Future<bool?> Function()? onRequestPermission;
  Future<void> Function(Activity activity)? onSchedule;
  Future<Set<String>?> Function()? onPendingActivityIds;
  final _taps = StreamController<FollowUpNotificationTap>.broadcast();

  void _recordConcurrency() {
    final total = activeScheduledIds.length + (activeTopUpUtc != null ? 1 : 0);
    if (total > maxConcurrentScheduled) {
      maxConcurrentScheduled = total;
    }
  }

  @override
  Future<void> initialize() async => initialized = true;

  @override
  Stream<FollowUpNotificationTap> get taps => _taps.stream;

  @override
  Future<FollowUpNotificationTap?> takeInitialTap() async => null;

  @override
  Future<bool?> hasPermission() async =>
      scheduleResult != ReminderScheduleStatus.permissionDenied;

  @override
  Future<bool?> requestPermission() async {
    permissionRequestCount++;
    events.add('requestPermission');
    final hook = onRequestPermission;
    if (hook != null) {
      final granted = await hook();
      if (granted == true) {
        scheduleResult = ReminderScheduleStatus.scheduled;
      } else if (granted == false) {
        scheduleResult = ReminderScheduleStatus.permissionDenied;
      }
      return granted;
    }
    return scheduleResult != ReminderScheduleStatus.permissionDenied;
  }

  @override
  Future<ReminderScheduleStatus> schedule(
    Activity activity, {
    bool requestPermission = false,
  }) async {
    final hook = onSchedule;
    if (hook != null) {
      await hook(activity);
    }
    scheduled.add((activity, requestPermission));
    events.add('schedule:${activity.id}');
    if (scheduleResult == ReminderScheduleStatus.scheduled) {
      activeScheduledIds.add(activity.id);
    } else {
      activeScheduledIds.remove(activity.id);
    }
    _recordConcurrency();
    return scheduleResult;
  }

  @override
  Future<void> cancel(String activityId) async {
    cancelled.add(activityId);
    events.add('cancel:$activityId');
    activeScheduledIds.remove(activityId);
  }

  @override
  Future<ReminderScheduleStatus> scheduleTopUp(DateTime whenUtc) async {
    final utc = whenUtc.toUtc();
    scheduledTopUps.add(utc);
    events.add('scheduleTopUp:${utc.toIso8601String()}');
    if (scheduleResult == ReminderScheduleStatus.scheduled) {
      activeTopUpUtc = utc;
    } else {
      activeTopUpUtc = null;
    }
    _recordConcurrency();
    return scheduleResult;
  }

  @override
  Future<void> cancelTopUp() async {
    cancelTopUpCalls++;
    events.add('cancelTopUp');
    activeTopUpUtc = null;
  }

  @override
  Future<Set<String>?> pendingActivityIds() async {
    pendingActivityIdsCallCount++;
    final hook = onPendingActivityIds;
    if (hook != null) return hook();
    return Set<String>.of(activeScheduledIds);
  }

  void clearLog() {
    scheduled.clear();
    cancelled.clear();
    events.clear();
    scheduledTopUps.clear();
    permissionRequestCount = 0;
    pendingActivityIdsCallCount = 0;
    cancelTopUpCalls = 0;
    maxConcurrentScheduled =
        activeScheduledIds.length + (activeTopUpUtc != null ? 1 : 0);
  }

  Future<void> dispose() => _taps.close();
}

void main() {
  late TestData t;
  late FakeFollowUpReminderScheduler scheduler;
  late FollowUpReminderCoordinator coordinator;

  setUp(() {
    t = TestData(start: DateTime.utc(2026, 11, 4, 10, 0));
    scheduler = FakeFollowUpReminderScheduler();
    coordinator = FollowUpReminderCoordinator(
      activities: t.activities,
      conferences: t.conferences,
      scheduler: scheduler,
      clock: t.clock.call,
    );
  });

  tearDown(() async {
    await scheduler.dispose();
    await t.close();
  });

  test('P3-05 FR-ACT-08 set, change, remove and mark done', () async {
    final conf = await t.conference();
    final act = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      followUpText: 'Send brochure',
    );

    final first = DateTime.utc(2026, 11, 5, 9, 0);
    final status1 = await coordinator.setReminder(act.id, first);
    expect(status1, ReminderScheduleStatus.scheduled);
    expect(scheduler.scheduled, hasLength(1));
    expect(scheduler.scheduled.single.$1.followUpReminderUtc, first);
    expect(scheduler.scheduled.single.$2, isTrue);

    scheduler.clearLog();
    final second = DateTime.utc(2026, 11, 6, 9, 0);
    await coordinator.setReminder(act.id, second);
    expect(scheduler.scheduled, hasLength(1));
    expect(scheduler.scheduled.single.$1.followUpReminderUtc, second);

    scheduler.clearLog();
    await coordinator.markDone(act.id);
    expect(scheduler.cancelled, [act.id]);
    expect((await t.activities.get(act.id))!.followUpDone, isTrue);

    scheduler.clearLog();
    await coordinator.markDone(act.id, done: false);
    expect(scheduler.scheduled, hasLength(1));
    expect(scheduler.scheduled.single.$2, isFalse);

    scheduler.clearLog();
    await coordinator.removeReminder(act.id);
    expect(scheduler.cancelled, [act.id]);
    expect((await t.activities.get(act.id))!.followUpReminderUtc, isNull);
  });

  test('P3-05 FR-ACT-08 permission denied still saves reminder', () async {
    scheduler.scheduleResult = ReminderScheduleStatus.permissionDenied;
    final conf = await t.conference();
    final act = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      followUpText: 'Share link',
    );

    final when = DateTime.utc(2026, 11, 5, 9, 0);
    final status = await coordinator.setReminder(act.id, when);
    expect(status, ReminderScheduleStatus.permissionDenied);
    expect((await t.activities.get(act.id))!.followUpReminderUtc, when);
  });

  test('P3-05 FR-ACT-08 archive cancels and restore reschedules only future not-done', () async {
    final conf = await t.conference();
    final future = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      followUpText: 'Future follow-up',
      followUpReminderUtc: DateTime.utc(2026, 11, 6, 9, 0),
    );
    final past = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      followUpText: 'Past follow-up',
      followUpReminderUtc: DateTime.utc(2026, 11, 3, 9, 0),
    );
    final done = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      followUpText: 'Done follow-up',
      followUpReminderUtc: DateTime.utc(2026, 11, 7, 9, 0),
      followUpDone: true,
    );

    await coordinator.onConferenceArchived(conf.id);
    expect(scheduler.cancelled.toSet(), {future.id, past.id, done.id});

    scheduler.clearLog();
    await coordinator.onConferenceRestored(conf.id);
    expect(scheduler.scheduled.map((e) => e.$1.id), [future.id]);
    expect(scheduler.scheduled.single.$2, isFalse);
  });

  test(
    'P3-05 FR-ACT-08 delete cancels single and conference activity ids',
    () async {
      await coordinator.onActivityDeleted('a1');
      expect(scheduler.cancelled, ['a1']);

      scheduler.clearLog();
      await coordinator.onConferenceDeleted(['a2', 'a3']);
      expect(scheduler.cancelled, ['a2', 'a3']);
    },
  );

  test(
    'P3-05 FR-ACT-08 rescheduleAllPending skips past, done and archived',
    () async {
      final active = await t.conference(name: 'Samlytics Conference 2026');
      final archived = await t.conference(
        name: 'Samlytics Conference 2026 Old',
      );
      await t.conferences.archive(archived.id);

      final keep = await t.activities.create(
        conferenceId: active.id,
        typeId: builtinTypeId('business_conversation'),
        followUpText: 'Keep me',
        followUpReminderUtc: DateTime.utc(2026, 11, 5, 9, 0),
      );
      await t.activities.create(
        conferenceId: active.id,
        typeId: builtinTypeId('business_conversation'),
        followUpText: 'Overdue',
        followUpReminderUtc: DateTime.utc(2026, 11, 2, 9, 0),
      );
      await t.activities.create(
        conferenceId: active.id,
        typeId: builtinTypeId('business_conversation'),
        followUpText: 'Done',
        followUpReminderUtc: DateTime.utc(2026, 11, 8, 9, 0),
        followUpDone: true,
      );
      await t.activities.create(
        conferenceId: archived.id,
        typeId: builtinTypeId('business_conversation'),
        followUpText: 'Archived',
        followUpReminderUtc: DateTime.utc(2026, 11, 8, 9, 0),
      );

      final count = await coordinator.rescheduleAllPending();
      expect(scheduler.initialized, isTrue);
      expect(count, 1);
      expect(scheduler.scheduled.map((e) => e.$1.id), [keep.id]);
      expect(scheduler.scheduled.single.$2, isFalse);
    },
  );

  test('P3-05 FR-ACT-08 rescheduleAllPending does not restore reminders marked done mid-flight', () async {
    final conf = await t.conference(name: 'Samlytics Conference 2026');
    final act1 = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      followUpText: 'Follow up 1',
      followUpReminderUtc: DateTime.utc(2026, 11, 5, 9, 0),
    );
    final act2 = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      followUpText: 'Follow up 2',
      followUpReminderUtc: DateTime.utc(2026, 11, 6, 9, 0),
    );

    final firstStarted = Completer<String>();
    final releaseFirst = Completer<void>();
    var pausedOnce = false;
    scheduler.onSchedule = (activity) async {
      if (!pausedOnce) {
        pausedOnce = true;
        firstStarted.complete(activity.id);
        await releaseFirst.future;
      }
    };

    final rescheduleFuture = coordinator.rescheduleAllPending();
    final firstId = await firstStarted.future;

    final done1 = coordinator.markDone(act1.id);
    final done2 = coordinator.markDone(act2.id);

    releaseFirst.complete();
    await Future.wait([rescheduleFuture, done1, done2]);

    expect(scheduler.activeScheduledIds, isEmpty);
    final firstScheduleIndex = scheduler.events.indexOf('schedule:$firstId');
    final firstCancelIndex = scheduler.events.indexOf('cancel:$firstId');
    expect(firstScheduleIndex, greaterThanOrEqualTo(0));
    expect(firstCancelIndex, greaterThan(firstScheduleIndex));

    final otherId = firstId == act1.id ? act2.id : act1.id;
    final otherScheduleIndex = scheduler.events.indexOf('schedule:$otherId');
    if (otherScheduleIndex >= 0) {
      final otherCancelIndex = scheduler.events.indexOf('cancel:$otherId');
      expect(otherCancelIndex, greaterThan(otherScheduleIndex));
    }
  });

  test('P3-05 FR-ACT-08 rescheduleAllPending re-reads activity and conference archived state before scheduling', () async {
    final conf1 = await t.conference(name: 'Samlytics Conference 2026 A');
    final conf2 = await t.conference(name: 'Samlytics Conference 2026 B');
    final act1 = await t.activities.create(
      conferenceId: conf1.id,
      typeId: builtinTypeId('business_conversation'),
      followUpText: 'Follow up 1',
      followUpReminderUtc: DateTime.utc(2026, 11, 5, 9, 0),
    );
    final act2 = await t.activities.create(
      conferenceId: conf1.id,
      typeId: builtinTypeId('business_conversation'),
      followUpText: 'Follow up 2',
      followUpReminderUtc: DateTime.utc(2026, 11, 6, 9, 0),
    );
    final act3 = await t.activities.create(
      conferenceId: conf2.id,
      typeId: builtinTypeId('business_conversation'),
      followUpText: 'Follow up 3',
      followUpReminderUtc: DateTime.utc(2026, 11, 7, 9, 0),
    );

    final firstStarted = Completer<String>();
    final releaseFirst = Completer<void>();
    var pausedOnce = false;
    scheduler.onSchedule = (activity) async {
      if (!pausedOnce) {
        pausedOnce = true;
        firstStarted.complete(activity.id);
        await releaseFirst.future;
      }
    };

    final rescheduleFuture = coordinator.rescheduleAllPending();
    final firstId = await firstStarted.future;

    // Determine the other two activities deterministically regardless of
    // SQLite row order: delete one and archive the other's conference while
    // rescheduleAllPending is waiting on the first schedule call.
    final remaining = [act1, act2, act3].where((a) => a.id != firstId).toList();
    final toDelete = remaining.firstWhere((a) => a.conferenceId == conf1.id);
    final toArchive = remaining.firstWhere((a) => a.id != toDelete.id);

    await t.activities.delete(toDelete.id);
    await t.conferences.archive(toArchive.conferenceId);
    final deleteFuture = coordinator.onActivityDeleted(toDelete.id);
    final archiveFuture = coordinator.onConferenceArchived(
      toArchive.conferenceId,
    );

    releaseFirst.complete();
    final count = await rescheduleFuture;
    await Future.wait([deleteFuture, archiveFuture]);

    expect(count, 1);
    expect(scheduler.scheduled.map((e) => e.$1.id), [firstId]);
    expect(scheduler.events.contains('schedule:${toDelete.id}'), isFalse);
    expect(scheduler.events.contains('schedule:${toArchive.id}'), isFalse);
    expect(scheduler.activeScheduledIds, {firstId});
  });

  test('P3-05 FR-ACT-08 setReminder returns expired and cancels stale notification for past time', () async {
    final conf = await t.conference();
    final act = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      followUpText: 'Send brochure',
    );

    final future = DateTime.utc(2026, 11, 5, 9, 0);
    expect(
      await coordinator.setReminder(act.id, future),
      ReminderScheduleStatus.scheduled,
    );
    expect(scheduler.activeScheduledIds, {act.id});

    scheduler.clearLog();
    final past = DateTime.utc(2026, 11, 4, 9, 0);
    final status = await coordinator.setReminder(act.id, past);
    expect(status, ReminderScheduleStatus.expired);
    expect(scheduler.cancelled, [act.id]);
    expect(scheduler.activeScheduledIds, isEmpty);
  });

  test(
    'P3-05 FR-ACT-08 setReminder propagates expired status from scheduler',
    () async {
      final conf = await t.conference();
      final act = await t.activities.create(
        conferenceId: conf.id,
        typeId: builtinTypeId('business_conversation'),
        followUpText: 'Send brochure',
      );
      scheduler.scheduleResult = ReminderScheduleStatus.expired;

      final status = await coordinator.setReminder(
        act.id,
        DateTime.utc(2026, 11, 5, 9, 0),
      );
      expect(status, ReminderScheduleStatus.expired);
    },
  );

  test('P3-05 FR-ACT-08 syncActivityAfterEdit returns expired only when edited reminder is in the past', () async {
    final conf = await t.conference();
    final reminderTime = DateTime.utc(2026, 11, 4, 10, 5);
    final act = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      followUpText: 'Send brochure',
      followUpReminderUtc: reminderTime,
    );

    // Schedule while future so the reminder is known-scheduled.
    await coordinator.rescheduleAllPending();
    expect(scheduler.activeScheduledIds, {act.id});

    // Advance clock past reminder time (now - 1min).
    t.clock.set(DateTime.utc(2026, 11, 4, 10, 6));
    scheduler.clearLog();

    // Non-reminder edit leaves elapsed eligible reminder alone.
    final nonEditedStatus = await coordinator.syncActivityAfterEdit(
      act,
      requestPermission: false,
    );
    expect(nonEditedStatus, isNull);
    expect(scheduler.cancelled, isEmpty);
    expect(scheduler.activeScheduledIds, {act.id});

    // Explicit reminder edit with a past time cancels and returns expired.
    final editedStatus = await coordinator.syncActivityAfterEdit(
      act,
      requestPermission: true,
    );
    expect(editedStatus, ReminderScheduleStatus.expired);
    expect(scheduler.cancelled, [act.id]);
    expect(scheduler.activeScheduledIds, isEmpty);

    // Archiving a conference cancels an elapsed reminder even on non-edited sync.
    final archivedConf = await t.conference(
      name: 'Samlytics Conference 2026 Archived Elapsed',
    );
    final archivedAct = await t.activities.create(
      conferenceId: archivedConf.id,
      typeId: builtinTypeId('business_conversation'),
      followUpText: 'Follow up archived',
      followUpReminderUtc: DateTime.utc(2026, 11, 4, 10, 10),
    );
    await coordinator.rescheduleAllPending();
    expect(scheduler.activeScheduledIds, {archivedAct.id});

    t.clock.set(DateTime.utc(2026, 11, 4, 10, 11));
    await t.conferences.archive(archivedConf.id);
    scheduler.clearLog();
    final archivedStatus = await coordinator.syncActivityAfterEdit(
      archivedAct,
      requestPermission: false,
    );
    expect(archivedStatus, isNull);
    expect(scheduler.cancelled, [archivedAct.id]);
    expect(scheduler.activeScheduledIds, isEmpty);
  });

  test('P3-05 FR-ACT-08 setReminder returns savedWithoutAlert when conference is archived', () async {
    final conf = await t.conference();
    final act = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      followUpText: 'Send brochure',
    );
    await t.conferences.archive(conf.id);

    final when = DateTime.utc(2026, 11, 5, 9, 0);
    final status = await coordinator.setReminder(act.id, when);

    expect(status, ReminderScheduleStatus.savedWithoutAlert);
    expect((await t.activities.get(act.id))!.followUpReminderUtc, when);
    expect(scheduler.scheduled, isEmpty);
    expect(scheduler.cancelled, [act.id]);
  });

  test('P3-05 FR-ACT-08 setReminder returns savedWithoutAlert when conference is missing', () async {
    final conf = await t.conference();
    final act = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      followUpText: 'Send brochure',
    );
    final missingCoordinator = FollowUpReminderCoordinator(
      activities: t.activities,
      conferences: _MissingConferenceRepository(t.db),
      scheduler: scheduler,
      clock: t.clock.call,
    );

    final when = DateTime.utc(2026, 11, 5, 9, 0);
    final status = await missingCoordinator.setReminder(act.id, when);

    expect(status, ReminderScheduleStatus.savedWithoutAlert);
    expect((await t.activities.get(act.id))!.followUpReminderUtc, when);
    expect(scheduler.scheduled, isEmpty);
    expect(scheduler.cancelled, [act.id]);
  });

  test('P3-05 FR-ACT-08 setReminder returns savedWithoutAlert when activity is marked done', () async {
    final conf = await t.conference();
    final act = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      followUpText: 'Send brochure',
    );
    final doneCoordinator = FollowUpReminderCoordinator(
      activities: _DoneAfterSetActivityRepository(t.db),
      conferences: t.conferences,
      scheduler: scheduler,
      clock: t.clock.call,
    );

    final when = DateTime.utc(2026, 11, 5, 9, 0);
    final status = await doneCoordinator.setReminder(act.id, when);

    expect(status, ReminderScheduleStatus.savedWithoutAlert);
    expect((await t.activities.get(act.id))!.followUpReminderUtc, when);
    expect(scheduler.scheduled, isEmpty);
    expect(scheduler.cancelled, [act.id]);
  });

  test('P3-05 FR-ACT-08 setReminder returns savedWithoutAlert when follow-up action is missing or blank', () async {
    final conf = await t.conference();
    final nullAction = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      followUpText: null,
    );
    final blankAction = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      followUpText: '   ',
    );
    final when = DateTime.utc(2026, 11, 5, 9, 0);

    for (final act in [nullAction, blankAction]) {
      scheduler.clearLog();
      final status = await coordinator.setReminder(act.id, when);
      expect(status, ReminderScheduleStatus.savedWithoutAlert);
      expect((await t.activities.get(act.id))!.followUpReminderUtc, when);
      expect(scheduler.scheduled, isEmpty);
      expect(scheduler.cancelled, [act.id]);
    }
  });

  test('P3-05 FR-ACT-08 syncActivityAfterEdit returns savedWithoutAlert for archived or missing conference when requested', () async {
    final archivedConf = await t.conference(
      name: 'Samlytics Conference 2026 Archived',
    );
    final archivedAct = await t.activities.create(
      conferenceId: archivedConf.id,
      typeId: builtinTypeId('business_conversation'),
      followUpText: 'Send brochure',
      followUpReminderUtc: DateTime.utc(2026, 11, 5, 9, 0),
    );
    await t.conferences.archive(archivedConf.id);

    expect(
      await coordinator.syncActivityAfterEdit(
        archivedAct,
        requestPermission: true,
      ),
      ReminderScheduleStatus.savedWithoutAlert,
    );
    expect(scheduler.scheduled, isEmpty);
    expect(scheduler.cancelled, [archivedAct.id]);

    scheduler.clearLog();
    expect(
      await coordinator.syncActivityAfterEdit(
        archivedAct,
        requestPermission: false,
      ),
      isNull,
    );
    expect(scheduler.scheduled, isEmpty);
    expect(scheduler.cancelled, [archivedAct.id]);

    final activeConf = await t.conference(
      name: 'Samlytics Conference 2026 Active',
    );
    final activeAct = await t.activities.create(
      conferenceId: activeConf.id,
      typeId: builtinTypeId('business_conversation'),
      followUpText: 'Send notes',
      followUpReminderUtc: DateTime.utc(2026, 11, 5, 9, 0),
    );
    final missingCoordinator = FollowUpReminderCoordinator(
      activities: t.activities,
      conferences: _MissingConferenceRepository(t.db),
      scheduler: scheduler,
      clock: t.clock.call,
    );

    scheduler.clearLog();
    expect(
      await missingCoordinator.syncActivityAfterEdit(
        activeAct,
        requestPermission: true,
      ),
      ReminderScheduleStatus.savedWithoutAlert,
    );
    expect(scheduler.scheduled, isEmpty);
    expect(scheduler.cancelled, [activeAct.id]);

    scheduler.clearLog();
    expect(
      await missingCoordinator.syncActivityAfterEdit(
        activeAct,
        requestPermission: false,
      ),
      isNull,
    );
    expect(scheduler.scheduled, isEmpty);
    expect(scheduler.cancelled, [activeAct.id]);
  });

  test('P3-05 FR-ACT-08 syncActivityAfterEdit reschedules with updated privacy state in both directions', () async {
    final conf = await t.conference();
    final act = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      contactName: 'Sam Sample',
      followUpText: 'Send summary',
      followUpReminderUtc: DateTime.utc(2026, 11, 5, 9, 0),
    );

    await t.activities.update(
      act.id,
      const ActivitiesCompanion(isPrivate: Value(true)),
    );
    final updated = (await t.activities.get(act.id))!;
    await coordinator.syncActivityAfterEdit(updated, requestPermission: false);

    expect(scheduler.scheduled, hasLength(1));
    expect(scheduler.scheduled.single.$1.isPrivate, isTrue);
    expect(scheduler.scheduled.single.$2, isFalse);
    expect(
      followUpNotificationTitle(scheduler.scheduled.single.$1),
      'Follow-up reminder',
    );
    expect(
      followUpNotificationBody(scheduler.scheduled.single.$1),
      'You have a follow-up due. Open Attenlume to see it.',
    );

    scheduler.clearLog();
    await t.activities.update(
      act.id,
      const ActivitiesCompanion(isPrivate: Value(false)),
    );
    final reopened = (await t.activities.get(act.id))!;
    await coordinator.syncActivityAfterEdit(reopened, requestPermission: false);

    expect(scheduler.scheduled, hasLength(1));
    expect(scheduler.scheduled.single.$1.isPrivate, isFalse);
    expect(
      followUpNotificationTitle(scheduler.scheduled.single.$1),
      'Follow up: Sam Sample',
    );
    expect(
      followUpNotificationBody(scheduler.scheduled.single.$1),
      'Send summary',
    );
  });

  test('P3-05 FR-ACT-08 defaultMaxScheduledReminders caps iOS at 60 and Android at 400', () {
    expect(
      FollowUpReminderCoordinator.defaultMaxScheduledReminders(
        isIOS: true,
        isAndroid: false,
      ),
      60,
    );
    expect(
      FollowUpReminderCoordinator.defaultMaxScheduledReminders(
        isIOS: false,
        isAndroid: true,
      ),
      400,
    );
    expect(
      FollowUpReminderCoordinator.defaultMaxScheduledReminders(
        isIOS: false,
        isAndroid: false,
      ),
      isNull,
    );
  });

  test('P3-05 FR-ACT-08 iOS cap schedules exactly the 60 earliest of 70 reminders and cancels overflow', () async {
    final conf = await t.conference();
    final base = DateTime.utc(2026, 11, 5, 9, 0);
    final ordered = <Activity>[];
    // Insert in scrambled order so DB insertion order differs from reminder time.
    final indices = [for (var i = 0; i < 70; i++) ((i * 23) + 17) % 70];
    final byIndex = <int, Activity>{};
    for (final idx in indices) {
      byIndex[idx] = await t.activities.create(
        conferenceId: conf.id,
        typeId: builtinTypeId('business_conversation'),
        title: 'Chat $idx',
        followUpText: 'Follow up $idx',
        followUpReminderUtc: base.add(Duration(hours: idx + 1)),
      );
    }
    for (var i = 0; i < 70; i++) {
      ordered.add(byIndex[i]!);
    }

    final iosCoordinator = FollowUpReminderCoordinator(
      activities: t.activities,
      conferences: t.conferences,
      scheduler: scheduler,
      clock: t.clock.call,
      maxScheduledReminders:
          FollowUpReminderCoordinator.defaultMaxScheduledReminders(
            isIOS: true,
            isAndroid: false,
          ),
    );

    final count = await iosCoordinator.rescheduleAllPending();
    expect(count, 59);
    final earliest59 = ordered.take(59).map((a) => a.id).toSet();
    final latest11 = ordered.skip(59).map((a) => a.id).toSet();
    expect(scheduler.activeScheduledIds, earliest59);
    expect(scheduler.activeScheduledIds.intersection(latest11), isEmpty);
    expect(
      scheduler.activeTopUpUtc,
      ordered[0].followUpReminderUtc!.add(const Duration(minutes: 1)),
    );
    expect(scheduler.maxConcurrentScheduled, 60);
    expect((await t.activities.listPendingReminders()), hasLength(70));
  });

  test('P3-05 FR-ACT-08 marking earliest done replenishes the next waiting reminder within cap', () async {
    final conf = await t.conference();
    final base = DateTime.utc(2026, 11, 5, 9, 0);
    final ordered = <Activity>[];
    for (var i = 0; i < 70; i++) {
      ordered.add(
        await t.activities.create(
          conferenceId: conf.id,
          typeId: builtinTypeId('business_conversation'),
          title: 'Chat $i',
          followUpText: 'Follow up $i',
          followUpReminderUtc: base.add(Duration(hours: i + 1)),
        ),
      );
    }

    final iosCoordinator = FollowUpReminderCoordinator(
      activities: t.activities,
      conferences: t.conferences,
      scheduler: scheduler,
      clock: t.clock.call,
      maxScheduledReminders: 60,
    );

    await iosCoordinator.rescheduleAllPending();
    scheduler.clearLog();

    final earliest = ordered[0];
    final sixtieth = ordered[59];
    await iosCoordinator.markDone(earliest.id);

    expect(scheduler.cancelled, contains(earliest.id));
    expect(scheduler.scheduled.map((e) => e.$1.id), contains(sixtieth.id));
    final promotedCall = scheduler.scheduled.singleWhere(
      (e) => e.$1.id == sixtieth.id,
    );
    expect(promotedCall.$2, isFalse);
    expect(
      scheduler.activeScheduledIds,
      ordered.sublist(1, 60).map((a) => a.id).toSet(),
    );
    expect(
      scheduler.activeTopUpUtc,
      ordered[1].followUpReminderUtc!.add(const Duration(minutes: 1)),
    );
    expect(scheduler.maxConcurrentScheduled, 60);

    // Reopening the earliest cancels the 60th before rescheduling #1.
    scheduler.clearLog();
    await iosCoordinator.markDone(earliest.id, done: false);
    expect(
      scheduler.events.indexOf('cancel:${sixtieth.id}'),
      greaterThanOrEqualTo(0),
    );
    expect(
      scheduler.events.indexOf('cancel:${sixtieth.id}'),
      lessThan(scheduler.events.indexOf('schedule:${earliest.id}')),
    );
    expect(
      scheduler.activeScheduledIds,
      ordered.take(59).map((a) => a.id).toSet(),
    );
    expect(
      scheduler.activeTopUpUtc,
      earliest.followUpReminderUtc!.add(const Duration(minutes: 1)),
    );
    expect(scheduler.maxConcurrentScheduled, 60);
  });

  test('P3-05 FR-ACT-08 new earliest reminder displaces the latest within cap and later reminder reports queued', () async {
    final conf = await t.conference();
    final base = DateTime.utc(2026, 11, 5, 9, 0);
    final ordered = <Activity>[];
    for (var i = 0; i < 60; i++) {
      ordered.add(
        await t.activities.create(
          conferenceId: conf.id,
          typeId: builtinTypeId('business_conversation'),
          title: 'Chat $i',
          followUpText: 'Follow up $i',
          followUpReminderUtc: base.add(Duration(hours: i + 1)),
        ),
      );
    }

    final iosCoordinator = FollowUpReminderCoordinator(
      activities: t.activities,
      conferences: t.conferences,
      scheduler: scheduler,
      clock: t.clock.call,
      maxScheduledReminders: 60,
    );

    await iosCoordinator.rescheduleAllPending();
    expect(scheduler.activeScheduledIds, hasLength(60));
    expect(scheduler.activeTopUpUtc, isNull);

    // Adding a 61st reminder later than the 60th reserves one slot for the
    // top-up notification, cancels #60, and saves the new reminder as queued.
    final laterAct = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Later chat',
      followUpText: 'Follow up later',
    );
    final laterTime = base.add(const Duration(hours: 100));
    scheduler.clearLog();
    final laterStatus = await iosCoordinator.setReminder(
      laterAct.id,
      laterTime,
    );
    expect(laterStatus, ReminderScheduleStatus.queued);
    expect(
      (await t.activities.get(laterAct.id))!.followUpReminderUtc,
      laterTime,
    );
    expect(scheduler.activeScheduledIds.contains(laterAct.id), isFalse);
    expect(
      scheduler.activeScheduledIds,
      ordered.take(59).map((a) => a.id).toSet(),
    );
    expect(
      scheduler.activeTopUpUtc,
      ordered[0].followUpReminderUtc!.add(const Duration(minutes: 1)),
    );
    expect(scheduler.maxConcurrentScheduled, 60);

    // Adding a new earliest reminder cancels #59 before scheduling #0.
    final newEarliest = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Earliest chat',
      followUpText: 'Follow up first',
    );
    final earliestTime = base;
    final latestInWindow = ordered[58];
    scheduler.clearLog();
    final earliestStatus = await iosCoordinator.setReminder(
      newEarliest.id,
      earliestTime,
    );
    expect(earliestStatus, ReminderScheduleStatus.scheduled);
    expect(
      scheduler.events.indexOf('cancel:${latestInWindow.id}'),
      greaterThanOrEqualTo(0),
    );
    expect(
      scheduler.events.indexOf('cancel:${latestInWindow.id}'),
      lessThan(scheduler.events.indexOf('schedule:${newEarliest.id}')),
    );
    expect(scheduler.activeScheduledIds, {
      newEarliest.id,
      ...ordered.take(58).map((a) => a.id),
    });
    expect(
      scheduler.activeTopUpUtc,
      earliestTime.add(const Duration(minutes: 1)),
    );
    expect(scheduler.maxConcurrentScheduled, 60);
    expect(
      (await t.activities.get(latestInWindow.id))!.followUpReminderUtc,
      isNotNull,
    );
  });

  test('P3-05 FR-ACT-08 removing, deleting, archiving, restoring and pushing back replenish the scheduled window', () async {
    final confA = await t.conference(name: 'Samlytics Conference 2026 A');
    final confB = await t.conference(name: 'Samlytics Conference 2026 B');
    final base = DateTime.utc(2026, 11, 5, 9, 0);

    final a1 = await t.activities.create(
      conferenceId: confA.id,
      typeId: builtinTypeId('business_conversation'),
      followUpText: 'A1',
      followUpReminderUtc: base.add(const Duration(hours: 1)),
    );
    final a2 = await t.activities.create(
      conferenceId: confA.id,
      typeId: builtinTypeId('business_conversation'),
      followUpText: 'A2',
      followUpReminderUtc: base.add(const Duration(hours: 2)),
    );
    final b1 = await t.activities.create(
      conferenceId: confB.id,
      typeId: builtinTypeId('business_conversation'),
      followUpText: 'B1',
      followUpReminderUtc: base.add(const Duration(hours: 3)),
    );
    final b2 = await t.activities.create(
      conferenceId: confB.id,
      typeId: builtinTypeId('business_conversation'),
      followUpText: 'B2',
      followUpReminderUtc: base.add(const Duration(hours: 4)),
    );
    final b3 = await t.activities.create(
      conferenceId: confB.id,
      typeId: builtinTypeId('business_conversation'),
      followUpText: 'B3',
      followUpReminderUtc: base.add(const Duration(hours: 5)),
    );
    final b4 = await t.activities.create(
      conferenceId: confB.id,
      typeId: builtinTypeId('business_conversation'),
      followUpText: 'B4',
      followUpReminderUtc: base.add(const Duration(hours: 6)),
    );

    final capped = FollowUpReminderCoordinator(
      activities: t.activities,
      conferences: t.conferences,
      scheduler: scheduler,
      clock: t.clock.call,
      maxScheduledReminders: 3,
    );

    await capped.rescheduleAllPending();
    expect(scheduler.activeScheduledIds, {a1.id, a2.id});
    expect(
      scheduler.activeTopUpUtc,
      a1.followUpReminderUtc!.add(const Duration(minutes: 1)),
    );
    expect(scheduler.maxConcurrentScheduled, 3);

    // Remove a1 -> promotes b1, top-up moves to a2 + 1min.
    scheduler.clearLog();
    await capped.removeReminder(a1.id);
    expect(scheduler.activeScheduledIds, {a2.id, b1.id});
    expect(
      scheduler.activeTopUpUtc,
      a2.followUpReminderUtc!.add(const Duration(minutes: 1)),
    );
    expect(scheduler.maxConcurrentScheduled, 3);

    // Delete a2 -> promotes b2, top-up moves to b1 + 1min.
    scheduler.clearLog();
    await t.activities.delete(a2.id);
    await capped.onActivityDeleted(a2.id);
    expect(scheduler.activeScheduledIds, {b1.id, b2.id});
    expect(
      scheduler.activeTopUpUtc,
      b1.followUpReminderUtc!.add(const Duration(minutes: 1)),
    );
    expect(scheduler.maxConcurrentScheduled, 3);

    // Push b1 beyond b4 -> cancels b1, promotes b3, returns queued.
    scheduler.clearLog();
    final pushBackStatus = await capped.setReminder(
      b1.id,
      base.add(const Duration(hours: 20)),
    );
    expect(pushBackStatus, ReminderScheduleStatus.queued);
    expect(scheduler.activeScheduledIds, {b2.id, b3.id});
    expect(
      scheduler.activeTopUpUtc,
      b2.followUpReminderUtc!.add(const Duration(minutes: 1)),
    );
    expect(scheduler.maxConcurrentScheduled, 3);

    // Create earlier c1 in confA, archive confA -> promotes waiting b3.
    final c1 = await t.activities.create(
      conferenceId: confA.id,
      typeId: builtinTypeId('business_conversation'),
      followUpText: 'C1',
      followUpReminderUtc: base.add(const Duration(minutes: 30)),
    );
    await capped.rescheduleAllPending();
    expect(scheduler.activeScheduledIds, {c1.id, b2.id});
    expect(
      scheduler.activeTopUpUtc,
      c1.followUpReminderUtc!.add(const Duration(minutes: 1)),
    );
    expect(scheduler.maxConcurrentScheduled, 3);

    scheduler.clearLog();
    await t.conferences.archive(confA.id);
    await capped.onConferenceArchived(confA.id);
    expect(scheduler.activeScheduledIds, {b2.id, b3.id});
    expect(
      scheduler.activeTopUpUtc,
      b2.followUpReminderUtc!.add(const Duration(minutes: 1)),
    );
    expect(scheduler.maxConcurrentScheduled, 3);

    // Restore confA -> c1 displaces b3.
    scheduler.clearLog();
    await t.conferences.unarchive(confA.id);
    await capped.onConferenceRestored(confA.id);
    expect(scheduler.activeScheduledIds, {c1.id, b2.id});
    expect(
      scheduler.activeTopUpUtc,
      c1.followUpReminderUtc!.add(const Duration(minutes: 1)),
    );
    expect(scheduler.maxConcurrentScheduled, 3);

    // Delete confA -> cancels c1 and promotes b3 back into the window.
    scheduler.clearLog();
    await t.conferences.delete(confA.id);
    await capped.onConferenceDeleted([c1.id]);
    expect(scheduler.activeScheduledIds, {b2.id, b3.id});
    expect(
      scheduler.activeTopUpUtc,
      b2.followUpReminderUtc!.add(const Duration(minutes: 1)),
    );
    expect(scheduler.maxConcurrentScheduled, 3);

    // Remove b4 (3 eligible remain: b2, b3, b1) -> top-up cancelled before b1 scheduled.
    scheduler.clearLog();
    await capped.removeReminder(b4.id);
    expect(scheduler.activeTopUpUtc, isNull);
    expect(scheduler.activeScheduledIds, {b2.id, b3.id, b1.id});
    expect(
      scheduler.events.indexOf('cancelTopUp'),
      lessThan(scheduler.events.indexOf('schedule:${b1.id}')),
    );
    expect(scheduler.maxConcurrentScheduled, 3);
  });

  test('P3-05 FR-ACT-08 rescheduleAllPending cancels stale overflow notifications before scheduling earliest window', () async {
    final conf = await t.conference();
    final base = DateTime.utc(2026, 11, 5, 9, 0);
    final ordered = <Activity>[];
    for (var i = 0; i < 70; i++) {
      ordered.add(
        await t.activities.create(
          conferenceId: conf.id,
          typeId: builtinTypeId('business_conversation'),
          title: 'Chat $i',
          followUpText: 'Follow up $i',
          followUpReminderUtc: base.add(Duration(hours: i + 1)),
        ),
      );
    }

    // Simulate an upgrade where #5..#70 were left scheduled by an uncapped build.
    for (final item in ordered.skip(4)) {
      scheduler.activeScheduledIds.add(item.id);
    }

    final iosCoordinator = FollowUpReminderCoordinator(
      activities: t.activities,
      conferences: t.conferences,
      scheduler: scheduler,
      clock: t.clock.call,
      maxScheduledReminders: 60,
    );

    final count = await iosCoordinator.rescheduleAllPending();
    expect(count, 59);
    expect(
      scheduler.activeScheduledIds,
      ordered.take(59).map((a) => a.id).toSet(),
    );
    expect(
      scheduler.activeTopUpUtc,
      ordered[0].followUpReminderUtc!.add(const Duration(minutes: 1)),
    );
    expect(scheduler.maxConcurrentScheduled, 60);

    final firstScheduleIndex = scheduler.events.indexWhere(
      (e) => e.startsWith('schedule:'),
    );
    expect(firstScheduleIndex, greaterThanOrEqualTo(0));
    for (final overflow in ordered.skip(59)) {
      final cancelIndex = scheduler.events.indexOf('cancel:${overflow.id}');
      expect(cancelIndex, greaterThanOrEqualTo(0));
      expect(cancelIndex, lessThan(firstScheduleIndex));
    }
  });

  test('P3-05 FR-ACT-08 reconcile on resume leaves elapsed known-scheduled reminder alone while cancelling displaced future and marked-done reminders', () async {
    final conf = await t.conference();
    final elapsedAct = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Elapsed chat',
      followUpText: 'Call back',
      followUpReminderUtc: DateTime.utc(2026, 11, 4, 10, 5),
    );
    final future1 = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Future 1',
      followUpText: 'Send deck',
      followUpReminderUtc: DateTime.utc(2026, 11, 4, 11, 0),
    );
    await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Future 2',
      followUpText: 'Send quote',
      followUpReminderUtc: DateTime.utc(2026, 11, 4, 12, 0),
    );

    final capped = FollowUpReminderCoordinator(
      activities: t.activities,
      conferences: t.conferences,
      scheduler: scheduler,
      clock: t.clock.call,
      maxScheduledReminders: 2,
    );

    await capped.rescheduleAllPending();
    expect(scheduler.activeScheduledIds, {elapsedAct.id});
    // Earliest window reminder (elapsedAct) is at 10:05, so top-up is at
    // 10:05 + 1min = 10:06.
    expect(
      scheduler.activeTopUpUtc,
      elapsedAct.followUpReminderUtc!.add(const Duration(minutes: 1)),
    );
    expect(scheduler.maxConcurrentScheduled, lessThanOrEqualTo(2));

    // Advance clock to 10:06 so elapsedAct is at now - 1min and still known
    // scheduled (1 of 2 cap slots -> remainingCap = 1). Only future1 fits,
    // no top-up slot remains, and elapsedAct is left untouched.
    t.clock.set(DateTime.utc(2026, 11, 4, 10, 6));
    scheduler.clearLog();

    final count = await capped.rescheduleAllPending();
    expect(scheduler.cancelled, isNot(contains(elapsedAct.id)));
    expect(
      scheduler.scheduled.map((e) => e.$1.id),
      isNot(contains(elapsedAct.id)),
    );
    expect(count, 1);
    expect(scheduler.activeTopUpUtc, isNull);
    expect(scheduler.activeScheduledIds, {elapsedAct.id, future1.id});
    expect(scheduler.maxConcurrentScheduled, lessThanOrEqualTo(2));

    // Adding an earlier future reminder while remainingCap is still 1 cancels
    // future1 before scheduling future0 without cancelling elapsedAct.
    final future0 = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Future 0',
      followUpText: 'Quick email',
    );
    final future0Time = DateTime.utc(2026, 11, 4, 10, 30);
    scheduler.clearLog();
    final status = await capped.setReminder(future0.id, future0Time);
    expect(status, ReminderScheduleStatus.scheduled);
    expect(
      scheduler.events.indexOf('cancel:${future1.id}'),
      greaterThanOrEqualTo(0),
    );
    expect(
      scheduler.events.indexOf('cancel:${future1.id}'),
      lessThan(scheduler.events.indexOf('schedule:${future0.id}')),
    );
    expect(scheduler.cancelled, isNot(contains(elapsedAct.id)));
    expect(scheduler.activeScheduledIds, {elapsedAct.id, future0.id});
    expect(scheduler.activeTopUpUtc, isNull);
    expect(scheduler.maxConcurrentScheduled, lessThanOrEqualTo(2));

    // Marking elapsedAct done cancels it and frees its slot (remainingCap = 2),
    // reserving one slot for the top-up one minute after the earliest window
    // reminder (future0 at 10:30 + 1min = 10:31).
    scheduler.clearLog();
    await capped.markDone(elapsedAct.id);
    expect(scheduler.cancelled, contains(elapsedAct.id));
    expect(scheduler.activeScheduledIds, {future0.id});
    expect(
      scheduler.activeTopUpUtc,
      future0Time.add(const Duration(minutes: 1)),
    );
    expect(scheduler.maxConcurrentScheduled, lessThanOrEqualTo(2));
  });

  test('P3-05 FR-ACT-08 reconcile cancels elapsed known-scheduled reminder once it becomes ineligible', () async {
    final conf = await t.conference();
    final actA = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Chat A',
      followUpText: 'Follow up A',
      followUpReminderUtc: DateTime.utc(2026, 11, 4, 10, 5),
    );
    final actB = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Chat B',
      followUpText: 'Follow up B',
      followUpReminderUtc: DateTime.utc(2026, 11, 4, 10, 5),
    );

    await coordinator.rescheduleAllPending();
    expect(scheduler.activeScheduledIds, {actA.id, actB.id});

    // Advance clock to now + 1min so both reminders are elapsed.
    t.clock.set(DateTime.utc(2026, 11, 4, 10, 6));

    // Mark actA done directly in the repository (outside coordinator.markDone).
    await t.activities.markFollowUpDone(actA.id, done: true);
    scheduler.clearLog();
    await coordinator.rescheduleAllPending();
    expect(scheduler.cancelled, contains(actA.id));
    expect(scheduler.cancelled, isNot(contains(actB.id)));
    expect(scheduler.activeScheduledIds, {actB.id});

    // Clear actB's follow-up text and sync.
    await t.activities.update(
      actB.id,
      const ActivitiesCompanion(followUpText: Value(null)),
    );
    final updatedB = (await t.activities.get(actB.id))!;
    scheduler.clearLog();
    await coordinator.syncActivityAfterEdit(updatedB, requestPermission: false);
    expect(scheduler.cancelled, contains(actB.id));
    expect(scheduler.activeScheduledIds, isEmpty);
  });

  test('P3-05 FR-ACT-08 syncActivityAfterEdit cancels elapsed known-scheduled reminder when edited to private and leaves elapsed public untouched', () async {
    final conf = await t.conference();
    final actPrivate = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Public turning private',
      contactName: 'Sam Sample',
      followUpText: 'Send brochure',
      isPrivate: false,
      followUpReminderUtc: DateTime.utc(2026, 11, 4, 10, 5),
    );
    final actPublic = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Staying public',
      contactName: 'Alex Example',
      followUpText: 'Send slides',
      isPrivate: false,
      followUpReminderUtc: DateTime.utc(2026, 11, 4, 10, 5),
    );
    final actAlreadyPrivate = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Already private',
      contactName: 'Jordan Private',
      followUpText: 'Send notes',
      isPrivate: true,
      followUpReminderUtc: DateTime.utc(2026, 11, 4, 10, 5),
    );

    await coordinator.rescheduleAllPending();
    expect(scheduler.activeScheduledIds, {
      actPrivate.id,
      actPublic.id,
      actAlreadyPrivate.id,
    });

    // Advance clock past reminder time so all three are elapsed.
    t.clock.set(DateTime.utc(2026, 11, 4, 10, 6));
    scheduler.clearLog();

    // Editing notes on a public activity leaves its elapsed notification alone.
    await t.activities.update(
      actPublic.id,
      const ActivitiesCompanion(notesMd: Value('Updated notes')),
    );
    final updatedPublic = (await t.activities.get(actPublic.id))!;
    final publicStatus = await coordinator.syncActivityAfterEdit(
      updatedPublic,
      requestPermission: false,
    );
    expect(publicStatus, isNull);
    expect(scheduler.cancelled, isEmpty);
    expect(scheduler.activeScheduledIds, {
      actPrivate.id,
      actPublic.id,
      actAlreadyPrivate.id,
    });

    // Editing notes on an already-private activity leaves its elapsed notification alone.
    await t.activities.update(
      actAlreadyPrivate.id,
      const ActivitiesCompanion(notesMd: Value('Private notes updated')),
    );
    final updatedAlreadyPrivate = (await t.activities.get(
      actAlreadyPrivate.id,
    ))!;
    final alreadyPrivateStatus = await coordinator.syncActivityAfterEdit(
      updatedAlreadyPrivate,
      requestPermission: false,
    );
    expect(alreadyPrivateStatus, isNull);
    expect(scheduler.cancelled, isEmpty);
    expect(scheduler.activeScheduledIds, {
      actPrivate.id,
      actPublic.id,
      actAlreadyPrivate.id,
    });

    // Making a public activity private cancels its elapsed notification.
    await t.activities.update(
      actPrivate.id,
      const ActivitiesCompanion(isPrivate: Value(true)),
    );
    final updatedPrivate = (await t.activities.get(actPrivate.id))!;
    final privateStatus = await coordinator.syncActivityAfterEdit(
      updatedPrivate,
      requestPermission: false,
    );
    expect(privateStatus, isNull);
    expect(scheduler.cancelled, [actPrivate.id]);
    expect(scheduler.activeScheduledIds, {actPublic.id, actAlreadyPrivate.id});

    // Fresh coordinator after restart cancels an elapsed reminder when caller
    // passes previousIsPrivate: false, and leaves already-private untouched.
    final freshScheduler = FakeFollowUpReminderScheduler();
    addTearDown(freshScheduler.dispose);
    final freshCoordinator = FollowUpReminderCoordinator(
      activities: t.activities,
      conferences: t.conferences,
      scheduler: freshScheduler,
      clock: t.clock.call,
    );
    await freshCoordinator.syncActivityAfterEdit(
      updatedPrivate,
      requestPermission: false,
      previousIsPrivate: false,
    );
    expect(freshScheduler.cancelled, [actPrivate.id]);

    freshScheduler.clearLog();
    await freshCoordinator.syncActivityAfterEdit(
      updatedAlreadyPrivate,
      requestPermission: false,
      previousIsPrivate: true,
    );
    expect(freshScheduler.cancelled, isEmpty);
  });

  test('P3-05 FR-ACT-08 making a delivered public reminder private while '
      'moving it to the future clears the old alert before rescheduling '
      '(Codex review round 14)', () async {
    final conf = await t.conference();
    final act = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Public then private',
      contactName: 'Sam Sample',
      followUpText: 'Send brochure',
      isPrivate: false,
      followUpReminderUtc: DateTime.utc(2026, 11, 4, 10, 5),
    );
    await coordinator.rescheduleAllPending();
    // The public alert has fired.
    t.clock.set(DateTime.utc(2026, 11, 4, 10, 6));
    scheduler.clearLog();

    await t.activities.update(
      act.id,
      ActivitiesCompanion(
        isPrivate: const Value(true),
        followUpReminderUtc: Value(DateTime.utc(2026, 11, 5, 9)),
      ),
    );
    final updated = (await t.activities.get(act.id))!;
    await coordinator.syncActivityAfterEdit(
      updated,
      requestPermission: false,
      previousIsPrivate: false,
    );
    final cancelAt = scheduler.events.indexOf('cancel:${act.id}');
    final scheduleAt = scheduler.events.indexOf('schedule:${act.id}');
    expect(cancelAt, isNonNegative);
    expect(scheduleAt, greaterThan(cancelAt));
  });

  test('P3-05 FR-ACT-08 moving a delivered reminder to the future clears the '
      'old alert, while passive reconciliation leaves it (Codex review round '
      '17)', () async {
    final conf = await t.conference();
    final act = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Moved reminder',
      contactName: 'Sam Sample',
      followUpText: 'Send brochure',
      followUpReminderUtc: DateTime.utc(2026, 11, 4, 10, 5),
    );
    await coordinator.rescheduleAllPending();
    // The alert has fired and sits in the tray.
    t.clock.set(DateTime.utc(2026, 11, 4, 10, 6));
    scheduler.clearLog();

    final status = await coordinator.setReminder(
      act.id,
      DateTime.utc(2026, 11, 5, 9),
    );
    expect(status, ReminderScheduleStatus.scheduled);
    final cancelAt = scheduler.events.indexOf('cancel:${act.id}');
    final scheduleAt = scheduler.events.lastIndexOf('schedule:${act.id}');
    expect(cancelAt, isNonNegative);
    expect(scheduleAt, greaterThan(cancelAt));

    // A passive pass does not cancel what is already scheduled.
    scheduler.clearLog();
    await coordinator.rescheduleAllPending();
    expect(scheduler.events, isNot(contains('cancel:${act.id}')));
  });

  test('P3-05 FR-ACT-08 setting a later overflow reminder requests permission '
      'once when imported reminders fill the window', () async {
    final conf = await t.conference();
    final capped = FollowUpReminderCoordinator(
      activities: t.activities,
      conferences: t.conferences,
      scheduler: scheduler,
      clock: t.clock.call,
      maxScheduledReminders: 2,
    );
    scheduler.scheduleResult = ReminderScheduleStatus.permissionDenied;

    final imported1 = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Imported 1',
      followUpText: 'Follow up 1',
      followUpReminderUtc: DateTime.utc(2026, 11, 4, 11, 0),
    );
    await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Imported 2',
      followUpText: 'Follow up 2',
      followUpReminderUtc: DateTime.utc(2026, 11, 4, 12, 0),
    );
    final later = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Later user reminder',
      followUpText: 'Send proposal',
    );
    final later2 = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Second later reminder',
      followUpText: 'Send pricing',
    );

    await capped.onConferenceRestored(conf.id);
    expect(scheduler.permissionRequestCount, 0);
    expect(scheduler.scheduled.where((e) => e.$2), isEmpty);
    expect(scheduler.activeScheduledIds, isEmpty);

    // Case A: user refuses permission.
    scheduler.clearLog();
    scheduler.onRequestPermission = () async => false;
    final deniedStatus = await capped.setReminder(
      later.id,
      DateTime.utc(2026, 11, 4, 13, 0),
    );
    expect(deniedStatus, ReminderScheduleStatus.permissionDenied);
    expect(scheduler.permissionRequestCount, 1);
    expect(scheduler.scheduled.where((e) => e.$2), isEmpty);
    expect(scheduler.activeScheduledIds, isEmpty);

    // Case B: user grants permission; window reminder + top-up get scheduled.
    scheduler.clearLog();
    scheduler.onRequestPermission = () async => true;
    final grantedStatus = await capped.setReminder(
      later.id,
      DateTime.utc(2026, 11, 4, 14, 0),
    );
    expect(grantedStatus, ReminderScheduleStatus.queued);
    expect(scheduler.permissionRequestCount, 1);
    expect(scheduler.scheduled.where((e) => e.$2), isEmpty);
    expect(scheduler.activeScheduledIds, {imported1.id});
    expect(
      scheduler.activeTopUpUtc,
      imported1.followUpReminderUtc!.add(const Duration(minutes: 1)),
    );
    expect(scheduler.maxConcurrentScheduled, 2);

    // Case C: permission already granted; no second prompt.
    scheduler.clearLog();
    final alreadyGrantedStatus = await capped.setReminder(
      later2.id,
      DateTime.utc(2026, 11, 4, 15, 0),
    );
    expect(alreadyGrantedStatus, ReminderScheduleStatus.queued);
    expect(scheduler.permissionRequestCount, 0);
  });

  test('P3-05 FR-ACT-08 cold startup reconcile cancels persisted OS reminders '
      'for deleted, done, archived and cleared activities while keeping '
      'eligible ones scheduled', () async {
    final conf = await t.conference(name: 'Samlytics Conference 2026');
    final archivedConf = await t.conference(
      name: 'Samlytics Conference 2026 Archived',
    );
    await t.conferences.archive(archivedConf.id);

    final deletedAct = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Deleted chat',
      followUpText: 'Send brochure',
      followUpReminderUtc: DateTime.utc(2026, 11, 5, 8, 0),
    );
    await t.activities.delete(deletedAct.id);

    final doneAct = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Done chat',
      followUpText: 'Send summary',
      followUpReminderUtc: DateTime.utc(2026, 11, 5, 8, 30),
    );
    await t.activities.markFollowUpDone(doneAct.id, done: true);

    final archivedAct = await t.activities.create(
      conferenceId: archivedConf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Archived chat',
      followUpText: 'Send notes',
      followUpReminderUtc: DateTime.utc(2026, 11, 5, 8, 45),
    );

    final clearedAct = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Cleared chat',
      followUpText: 'Send slides',
      followUpReminderUtc: DateTime.utc(2026, 11, 5, 8, 50),
    );
    await t.activities.setFollowUpReminder(clearedAct.id, null);

    final eligibleAct = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Eligible chat',
      followUpText: 'Send deck',
      followUpReminderUtc: DateTime.utc(2026, 11, 5, 9, 0),
    );
    final newEligibleAct = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'New eligible chat',
      followUpText: 'Send quote',
      followUpReminderUtc: DateTime.utc(2026, 11, 5, 10, 0),
    );
    final overflowAct = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Overflow chat',
      followUpText: 'Send pricing',
      followUpReminderUtc: DateTime.utc(2026, 11, 5, 11, 0),
    );
    final overflowAct2 = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Overflow chat 2',
      followUpText: 'Send invoice',
      followUpReminderUtc: DateTime.utc(2026, 11, 5, 12, 0),
    );

    final freshScheduler = FakeFollowUpReminderScheduler();
    addTearDown(freshScheduler.dispose);
    freshScheduler.activeScheduledIds.addAll({
      deletedAct.id,
      doneAct.id,
      archivedAct.id,
      clearedAct.id,
      eligibleAct.id,
      overflowAct.id,
      overflowAct2.id,
    });
    final freshCoordinator = FollowUpReminderCoordinator(
      activities: t.activities,
      conferences: t.conferences,
      scheduler: freshScheduler,
      clock: t.clock.call,
      maxScheduledReminders: 3,
    );

    final count = await freshCoordinator.rescheduleAllPending();
    expect(count, 2);
    expect(freshScheduler.pendingActivityIdsCallCount, 1);

    final firstScheduleIndex = freshScheduler.events.indexWhere(
      (e) => e.startsWith('schedule:'),
    );
    expect(firstScheduleIndex, greaterThanOrEqualTo(0));
    for (final staleId in [
      deletedAct.id,
      doneAct.id,
      archivedAct.id,
      clearedAct.id,
      overflowAct.id,
      overflowAct2.id,
    ]) {
      expect(freshScheduler.cancelled, contains(staleId));
      final cancelIndex = freshScheduler.events.indexOf('cancel:$staleId');
      expect(cancelIndex, greaterThanOrEqualTo(0));
      expect(cancelIndex, lessThan(firstScheduleIndex));
    }

    expect(freshScheduler.cancelled, isNot(contains(eligibleAct.id)));
    expect(freshScheduler.activeScheduledIds, {
      eligibleAct.id,
      newEligibleAct.id,
    });
    expect(
      freshScheduler.activeTopUpUtc,
      eligibleAct.followUpReminderUtc!.add(const Duration(minutes: 1)),
    );
    expect(freshScheduler.maxConcurrentScheduled, 3);

    // Later passes read the OS list again (round 22) but seed nothing new,
    // so the eligible reminders stay scheduled.
    await freshCoordinator.rescheduleAllPending();
    expect(freshScheduler.pendingActivityIdsCallCount, 2);
    expect(freshScheduler.cancelled, isNot(contains(eligibleAct.id)));
    expect(freshScheduler.cancelled, isNot(contains(newEligibleAct.id)));
    expect(freshScheduler.activeScheduledIds, {
      eligibleAct.id,
      newEligibleAct.id,
    });
  });

  test('P3-05 FR-ACT-08 cold startup reconcile keeps existing behaviour when '
      'pendingActivityIds returns null or throws', () async {
    final conf = await t.conference();
    final act = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Eligible chat',
      followUpText: 'Send brochure',
      followUpReminderUtc: DateTime.utc(2026, 11, 5, 9, 0),
    );

    final nullScheduler = FakeFollowUpReminderScheduler(
      onPendingActivityIds: () async => null,
    );
    addTearDown(nullScheduler.dispose);
    final nullCoordinator = FollowUpReminderCoordinator(
      activities: t.activities,
      conferences: t.conferences,
      scheduler: nullScheduler,
      clock: t.clock.call,
    );
    expect(await nullCoordinator.rescheduleAllPending(), 1);
    expect(nullScheduler.activeScheduledIds, {act.id});

    final throwingScheduler = FakeFollowUpReminderScheduler(
      onPendingActivityIds: () async =>
          throw StateError('platform unavailable'),
    );
    addTearDown(throwingScheduler.dispose);
    final throwingCoordinator = FollowUpReminderCoordinator(
      activities: t.activities,
      conferences: t.conferences,
      scheduler: throwingScheduler,
      clock: t.clock.call,
    );
    expect(await throwingCoordinator.rescheduleAllPending(), 1);
    expect(throwingScheduler.activeScheduledIds, {act.id});
  });

  test('P3-05 FR-ACT-08 overflow reserves one cap slot for top-up at last '
      'window reminder time and cancels it once overflow clears', () async {
    final conf = await t.conference();
    final base = DateTime.utc(2026, 11, 5, 9, 0);
    final r1 = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'R1',
      followUpText: 'Follow up 1',
      followUpReminderUtc: base.add(const Duration(hours: 1)),
    );
    final r2 = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'R2',
      followUpText: 'Follow up 2',
      followUpReminderUtc: base.add(const Duration(hours: 2)),
    );
    final r3 = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'R3',
      followUpText: 'Follow up 3',
      followUpReminderUtc: base.add(const Duration(hours: 3)),
    );
    final r4 = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'R4',
      followUpText: 'Follow up 4',
      followUpReminderUtc: base.add(const Duration(hours: 4)),
    );
    final r5 = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'R5',
      followUpText: 'Follow up 5',
      followUpReminderUtc: base.add(const Duration(hours: 5)),
    );

    final capped = FollowUpReminderCoordinator(
      activities: t.activities,
      conferences: t.conferences,
      scheduler: scheduler,
      clock: t.clock.call,
      maxScheduledReminders: 3,
    );

    // 5 future reminders with cap 3 -> 2 reminders + 1 top-up one minute
    // after r1.
    final count = await capped.rescheduleAllPending();
    expect(count, 2);
    expect(scheduler.activeScheduledIds, {r1.id, r2.id});
    expect(
      scheduler.activeTopUpUtc,
      r1.followUpReminderUtc!.add(const Duration(minutes: 1)),
    );
    expect(scheduler.maxConcurrentScheduled, 3);

    // Mark r1 and r2 done so they are cancelled and 3 future reminders remain
    // (r3, r4, r5). Overflow clears: top-up is cancelled BEFORE r3 is
    // scheduled, and cap 3 is never exceeded.
    t.clock.set(base.add(const Duration(hours: 2, minutes: 1)));
    await t.activities.markFollowUpDone(r1.id, done: true);
    await t.activities.markFollowUpDone(r2.id, done: true);
    scheduler.clearLog();
    final afterCount = await capped.rescheduleAllPending();
    expect(afterCount, 3);
    expect(scheduler.activeTopUpUtc, isNull);
    expect(scheduler.activeScheduledIds, {r3.id, r4.id, r5.id});
    expect(scheduler.maxConcurrentScheduled, lessThanOrEqualTo(3));
    expect(
      scheduler.events.indexOf('cancelTopUp'),
      lessThan(scheduler.events.indexOf('schedule:${r3.id}')),
    );
  });

  test('P3-05 FR-ACT-08 elapsed known-scheduled reminders count against cap '
      'without being cancelled', () async {
    final conf = await t.conference();
    final e1 = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Elapsed 1',
      followUpText: 'Call back 1',
      followUpReminderUtc: DateTime.utc(2026, 11, 4, 10, 5),
    );
    final e2 = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Elapsed 2',
      followUpText: 'Call back 2',
      followUpReminderUtc: DateTime.utc(2026, 11, 4, 10, 10),
    );

    final capped = FollowUpReminderCoordinator(
      activities: t.activities,
      conferences: t.conferences,
      scheduler: scheduler,
      clock: t.clock.call,
      maxScheduledReminders: 4,
    );

    // Schedule e1 and e2 while future, then advance past both so they are
    // elapsed but still known scheduled.
    await capped.rescheduleAllPending();
    expect(scheduler.activeScheduledIds, {e1.id, e2.id});

    t.clock.set(DateTime.utc(2026, 11, 4, 10, 15));
    final f1 = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Future 1',
      followUpText: 'Follow up 1',
      followUpReminderUtc: DateTime.utc(2026, 11, 4, 11, 0),
    );
    final f2 = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Future 2',
      followUpText: 'Follow up 2',
      followUpReminderUtc: DateTime.utc(2026, 11, 4, 12, 0),
    );
    final f3 = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Future 3',
      followUpText: 'Follow up 3',
      followUpReminderUtc: DateTime.utc(2026, 11, 4, 13, 0),
    );
    final f4 = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Future 4',
      followUpText: 'Follow up 4',
      followUpReminderUtc: DateTime.utc(2026, 11, 4, 14, 0),
    );

    // In-memory known elapsed: 2 elapsed + 4 future with cap 4 -> remainingCap
    // is 2, so 1 future reminder + 1 top-up are scheduled; elapsed stay intact
    // and total outstanding never exceeds 4.
    scheduler.clearLog();
    final count = await capped.rescheduleAllPending();
    expect(scheduler.cancelled, isNot(contains(e1.id)));
    expect(scheduler.cancelled, isNot(contains(e2.id)));
    expect(count, 1);
    expect(scheduler.activeScheduledIds, {e1.id, e2.id, f1.id});
    expect(
      scheduler.activeTopUpUtc,
      f1.followUpReminderUtc!.add(const Duration(minutes: 1)),
    );
    expect(scheduler.maxConcurrentScheduled, 4);

    // Remove f3 and f4 so only 2 future reminders remain (exact fit with 2
    // elapsed): top-up is cancelled before f2 is scheduled, total is 4.
    await t.activities.setFollowUpReminder(f3.id, null);
    await t.activities.setFollowUpReminder(f4.id, null);
    scheduler.clearLog();
    final fitCount = await capped.rescheduleAllPending();
    expect(fitCount, 2);
    expect(scheduler.cancelled, isNot(contains(e1.id)));
    expect(scheduler.cancelled, isNot(contains(e2.id)));
    expect(scheduler.activeTopUpUtc, isNull);
    expect(scheduler.activeScheduledIds, {e1.id, e2.id, f1.id, f2.id});
    expect(
      scheduler.events.indexOf('cancelTopUp'),
      lessThan(scheduler.events.indexOf('schedule:${f2.id}')),
    );
    expect(scheduler.maxConcurrentScheduled, 4);

    // Cold-start seeding via pendingActivityIds(): e1, e2, f3, f4 seeded;
    // f1..f4 all eligible in DB -> e1 and e2 remain untouched and count
    // against cap 4; f3 and f4 are cancelled before f1 is scheduled; total
    // outstanding never exceeds 4.
    await t.activities.setFollowUpReminder(
      f3.id,
      DateTime.utc(2026, 11, 4, 13, 0),
    );
    await t.activities.setFollowUpReminder(
      f4.id,
      DateTime.utc(2026, 11, 4, 14, 0),
    );
    final coldScheduler = FakeFollowUpReminderScheduler();
    addTearDown(coldScheduler.dispose);
    coldScheduler.activeScheduledIds.addAll({e1.id, e2.id, f3.id, f4.id});
    coldScheduler.clearLog();
    final coldCoordinator = FollowUpReminderCoordinator(
      activities: t.activities,
      conferences: t.conferences,
      scheduler: coldScheduler,
      clock: t.clock.call,
      maxScheduledReminders: 4,
    );
    final coldCount = await coldCoordinator.rescheduleAllPending();
    expect(coldCount, 1);
    expect(coldScheduler.pendingActivityIdsCallCount, 1);
    expect(coldScheduler.cancelled, isNot(contains(e1.id)));
    expect(coldScheduler.cancelled, isNot(contains(e2.id)));
    final firstScheduleIdx = coldScheduler.events.indexWhere(
      (e) => e.startsWith('schedule:'),
    );
    expect(firstScheduleIdx, greaterThanOrEqualTo(0));
    expect(
      coldScheduler.events.indexOf('cancel:${f3.id}'),
      lessThan(firstScheduleIdx),
    );
    expect(
      coldScheduler.events.indexOf('cancel:${f4.id}'),
      lessThan(firstScheduleIdx),
    );
    expect(coldScheduler.activeScheduledIds, {e1.id, e2.id, f1.id});
    expect(
      coldScheduler.activeTopUpUtc,
      f1.followUpReminderUtc!.add(const Duration(minutes: 1)),
    );
    expect(coldScheduler.maxConcurrentScheduled, lessThanOrEqualTo(4));

    // 3 elapsed known scheduled with cap 4 -> remainingCap = 1: 1 future, no
    // top-up slot (total stays 4).
    final e3 = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Elapsed 3',
      followUpText: 'Call back 3',
      followUpReminderUtc: DateTime.utc(2026, 11, 4, 10, 12),
    );
    final threeElapsedScheduler = FakeFollowUpReminderScheduler();
    addTearDown(threeElapsedScheduler.dispose);
    threeElapsedScheduler.activeScheduledIds.addAll({e1.id, e2.id, e3.id});
    threeElapsedScheduler.clearLog();
    final threeElapsedCoordinator = FollowUpReminderCoordinator(
      activities: t.activities,
      conferences: t.conferences,
      scheduler: threeElapsedScheduler,
      clock: t.clock.call,
      maxScheduledReminders: 4,
    );
    final threeCount = await threeElapsedCoordinator.rescheduleAllPending();
    expect(threeCount, 1);
    expect(
      threeElapsedScheduler.cancelled,
      unorderedEquals([f2.id, f3.id, f4.id]),
    );
    expect(threeElapsedScheduler.activeScheduledIds, {
      e1.id,
      e2.id,
      e3.id,
      f1.id,
    });
    expect(threeElapsedScheduler.activeTopUpUtc, isNull);
    expect(threeElapsedScheduler.maxConcurrentScheduled, 4);

    // 4 elapsed known scheduled with cap 4 -> remainingCap = 0: 0 future, no
    // top-up, and setReminder returns queued without cancelling elapsed.
    final e4 = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Elapsed 4',
      followUpText: 'Call back 4',
      followUpReminderUtc: DateTime.utc(2026, 11, 4, 10, 14),
    );
    final fourElapsedScheduler = FakeFollowUpReminderScheduler();
    addTearDown(fourElapsedScheduler.dispose);
    fourElapsedScheduler.activeScheduledIds.addAll({
      e1.id,
      e2.id,
      e3.id,
      e4.id,
    });
    fourElapsedScheduler.clearLog();
    final fourElapsedCoordinator = FollowUpReminderCoordinator(
      activities: t.activities,
      conferences: t.conferences,
      scheduler: fourElapsedScheduler,
      clock: t.clock.call,
      maxScheduledReminders: 4,
    );
    final fourCount = await fourElapsedCoordinator.rescheduleAllPending();
    expect(fourCount, 0);
    expect(
      fourElapsedScheduler.cancelled,
      unorderedEquals([f1.id, f2.id, f3.id, f4.id]),
    );
    expect(fourElapsedScheduler.activeScheduledIds, {
      e1.id,
      e2.id,
      e3.id,
      e4.id,
    });
    expect(fourElapsedScheduler.activeTopUpUtc, isNull);
    expect(fourElapsedScheduler.maxConcurrentScheduled, 4);

    final newFuture = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Queued while full',
      followUpText: 'Follow up queued',
    );
    fourElapsedScheduler.clearLog();
    final queuedStatus = await fourElapsedCoordinator.setReminder(
      newFuture.id,
      DateTime.utc(2026, 11, 4, 15, 0),
    );
    expect(queuedStatus, ReminderScheduleStatus.queued);
    expect(fourElapsedScheduler.cancelled, [newFuture.id]);
    expect(fourElapsedScheduler.activeScheduledIds, {
      e1.id,
      e2.id,
      e3.id,
      e4.id,
    });
    expect(fourElapsedScheduler.maxConcurrentScheduled, 4);
  });

  test('P3-05 FR-ACT-08 a fired reminder the OS no longer holds frees its slot '
      'within the same session (Codex review round 22)', () async {
    final conf = await t.conference();
    final capped = FollowUpReminderCoordinator(
      activities: t.activities,
      conferences: t.conferences,
      scheduler: scheduler,
      clock: t.clock.call,
      maxScheduledReminders: 2,
    );
    final fired = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Fired',
      followUpText: 'Call back',
      followUpReminderUtc: DateTime.utc(2026, 11, 4, 10, 5),
    );
    final later1 = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Later 1',
      followUpText: 'Send deck',
      followUpReminderUtc: DateTime.utc(2026, 11, 6, 9),
    );
    final later2 = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Later 2',
      followUpText: 'Send pricing',
      followUpReminderUtc: DateTime.utc(2026, 11, 7, 9),
    );
    await capped.rescheduleAllPending();
    expect(scheduler.activeScheduledIds, contains(fired.id));

    // The reminder fires; the OS no longer holds it, but the follow-up is
    // still open and the app process stays alive.
    t.clock.set(DateTime.utc(2026, 11, 4, 10, 6));
    scheduler.activeScheduledIds.remove(fired.id);

    await capped.rescheduleAllPending();
    expect(scheduler.activeScheduledIds, containsAll({later1.id, later2.id}));
    expect(scheduler.cancelled, isNot(contains(fired.id)));
  });

  test('P3-05 FR-ACT-08 a stale OS reminder missed by a failed first read is '
      'cancelled on a later pass (Codex review round 26)', () async {
    final conf = await t.conference();
    final gone = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Deleted before restart',
      followUpText: 'Call back',
      followUpReminderUtc: DateTime.utc(2026, 11, 5, 9),
    );
    await t.activities.delete(gone.id);

    var failRead = true;
    final freshScheduler = FakeFollowUpReminderScheduler();
    addTearDown(freshScheduler.dispose);
    freshScheduler.activeScheduledIds.add(gone.id);
    freshScheduler.onPendingActivityIds = () async {
      if (failRead) throw StateError('transient');
      return Set<String>.of(freshScheduler.activeScheduledIds);
    };
    final freshCoordinator = FollowUpReminderCoordinator(
      activities: t.activities,
      conferences: t.conferences,
      scheduler: freshScheduler,
      clock: t.clock.call,
    );

    await freshCoordinator.rescheduleAllPending();
    expect(freshScheduler.cancelled, isNot(contains(gone.id)));

    failRead = false;
    await freshCoordinator.rescheduleAllPending();
    expect(freshScheduler.cancelled, contains(gone.id));
  });

  test('P3-05 FR-ACT-08 top-up fires one minute after earliest window '
      'reminder and advances when that reminder fires (Codex review round '
      '27)', () async {
    final conf = await t.conference();
    final r1 = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'R1',
      followUpText: 'Follow up 1',
      followUpReminderUtc: DateTime.utc(2026, 11, 5, 9, 0),
    );
    final r2 = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'R2',
      followUpText: 'Follow up 2',
      followUpReminderUtc: DateTime.utc(2026, 11, 5, 10, 0),
    );
    final r3 = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'R3',
      followUpText: 'Follow up 3',
      followUpReminderUtc: DateTime.utc(2026, 11, 5, 12, 0),
    );
    await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'R4',
      followUpText: 'Follow up 4',
      followUpReminderUtc: DateTime.utc(2026, 11, 5, 12, 0),
    );
    await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'R5',
      followUpText: 'Follow up 5',
      followUpReminderUtc: DateTime.utc(2026, 11, 5, 12, 0),
    );

    final capped = FollowUpReminderCoordinator(
      activities: t.activities,
      conferences: t.conferences,
      scheduler: scheduler,
      clock: t.clock.call,
      maxScheduledReminders: 3,
    );

    await capped.rescheduleAllPending();
    expect(scheduler.activeScheduledIds, {r1.id, r2.id});
    expect(
      scheduler.activeTopUpUtc,
      r1.followUpReminderUtc!.add(const Duration(minutes: 1)),
    );
    expect(scheduler.maxConcurrentScheduled, 3);

    // After the 09:00 reminder fires and the OS no longer holds it as pending,
    // reconciling promotes one waiting reminder and moves the top-up to 10:01.
    t.clock.set(DateTime.utc(2026, 11, 5, 9, 2));
    scheduler.activeScheduledIds.remove(r1.id);
    scheduler.clearLog();

    await capped.rescheduleAllPending();
    expect(scheduler.activeScheduledIds, {r2.id, r3.id});
    expect(
      scheduler.activeTopUpUtc,
      r2.followUpReminderUtc!.add(const Duration(minutes: 1)),
    );
    expect(scheduler.cancelled, isNot(contains(r1.id)));
    expect(scheduler.maxConcurrentScheduled, 3);
  });

  test('P3-05 FR-ACT-08 cold launch after a fired top-up schedules the next '
      'top-up after the earliest window reminder rather than one minute from '
      'now (Codex review round 27)', () async {
    final conf = await t.conference();
    final w1 = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'W1',
      followUpText: 'Follow up 1',
      followUpReminderUtc: DateTime.utc(2026, 11, 5, 11, 30),
    );
    final w2 = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'W2',
      followUpText: 'Follow up 2',
      followUpReminderUtc: DateTime.utc(2026, 11, 5, 12, 0),
    );
    await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'O1',
      followUpText: 'Follow up 3',
      followUpReminderUtc: DateTime.utc(2026, 11, 5, 12, 0),
    );
    await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'O2',
      followUpText: 'Follow up 4',
      followUpReminderUtc: DateTime.utc(2026, 11, 5, 12, 0),
    );

    final freshScheduler = FakeFollowUpReminderScheduler();
    addTearDown(freshScheduler.dispose);
    freshScheduler.activeScheduledIds.addAll({w1.id, w2.id});
    final freshCoordinator = FollowUpReminderCoordinator(
      activities: t.activities,
      conferences: t.conferences,
      scheduler: freshScheduler,
      clock: t.clock.call,
      maxScheduledReminders: 3,
    );

    // Cold launch just after a fired 11:00 top-up with the same window pending.
    final coldLaunchNow = DateTime.utc(2026, 11, 5, 11, 0, 30);
    t.clock.set(coldLaunchNow);
    await freshCoordinator.rescheduleAllPending();

    expect(freshScheduler.activeScheduledIds, {w1.id, w2.id});
    expect(
      freshScheduler.activeTopUpUtc,
      w1.followUpReminderUtc!.add(const Duration(minutes: 1)),
    );
    expect(
      freshScheduler.activeTopUpUtc,
      isNot(coldLaunchNow.add(const Duration(minutes: 1))),
    );
    expect(freshScheduler.maxConcurrentScheduled, 3);

    // When the earliest window reminder crosses into the past while scheduling
    // is in flight, the top-up clamps to one minute from now.
    final clampScheduler = FakeFollowUpReminderScheduler();
    addTearDown(clampScheduler.dispose);
    final clampNowAfter = DateTime.utc(2026, 11, 5, 11, 30, 10);
    clampScheduler.onSchedule = (activity) async {
      if (activity.id == w2.id) {
        t.clock.set(clampNowAfter);
      }
    };
    final clampCoordinator = FollowUpReminderCoordinator(
      activities: t.activities,
      conferences: t.conferences,
      scheduler: clampScheduler,
      clock: t.clock.call,
      maxScheduledReminders: 3,
    );

    t.clock.set(DateTime.utc(2026, 11, 5, 11, 29, 50));
    await clampCoordinator.rescheduleAllPending();
    expect(
      clampScheduler.activeTopUpUtc,
      clampNowAfter.add(const Duration(minutes: 1)),
    );
  });

  test('P3-05 FR-ACT-08 reminders sharing one time schedule top-up one '
      'minute after and do not cycle after firing (Codex review round '
      '27)', () async {
    final conf = await t.conference();
    final sharedTime = DateTime.utc(2026, 11, 5, 9, 0);
    final shared = <Activity>[];
    for (var i = 0; i < 5; i++) {
      shared.add(
        await t.activities.create(
          conferenceId: conf.id,
          typeId: builtinTypeId('business_conversation'),
          title: 'Shared $i',
          followUpText: 'Follow up $i',
          followUpReminderUtc: sharedTime,
        ),
      );
    }
    final capped = FollowUpReminderCoordinator(
      activities: t.activities,
      conferences: t.conferences,
      scheduler: scheduler,
      clock: t.clock.call,
      maxScheduledReminders: 3,
    );
    await capped.rescheduleAllPending();
    expect(scheduler.activeScheduledIds, {shared[0].id, shared[1].id});
    expect(
      scheduler.activeTopUpUtc,
      sharedTime.add(const Duration(minutes: 1)),
    );
    expect(scheduler.maxConcurrentScheduled, 3);

    // The 09:01 prompt fires and the user opens the app: all reminders have
    // now elapsed, so no 09:02 or repeating top-up is scheduled.
    t.clock.set(DateTime.utc(2026, 11, 5, 9, 1, 30));
    await capped.rescheduleAllPending();
    expect(scheduler.activeTopUpUtc, isNull);

    // After the delivered reminders leave the OS pending list, still no cycle.
    scheduler.activeScheduledIds.remove(shared[0].id);
    scheduler.activeScheduledIds.remove(shared[1].id);
    t.clock.set(DateTime.utc(2026, 11, 5, 9, 5));
    await capped.rescheduleAllPending();
    expect(scheduler.activeTopUpUtc, isNull);

    // Future waiting reminders behind a future window reminder arm a top-up
    // for one minute after that new earliest window reminder.
    final f1 = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Future 1',
      followUpText: 'Follow up F1',
      followUpReminderUtc: DateTime.utc(2026, 11, 5, 10, 0),
    );
    final f2 = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Future 2',
      followUpText: 'Follow up F2',
      followUpReminderUtc: DateTime.utc(2026, 11, 5, 11, 0),
    );
    await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Future 3',
      followUpText: 'Follow up F3',
      followUpReminderUtc: DateTime.utc(2026, 11, 5, 12, 0),
    );
    await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Future 4',
      followUpText: 'Follow up F4',
      followUpReminderUtc: DateTime.utc(2026, 11, 5, 13, 0),
    );
    await capped.rescheduleAllPending();
    expect(scheduler.activeScheduledIds, {f1.id, f2.id});
    expect(
      scheduler.activeTopUpUtc,
      f1.followUpReminderUtc!.add(const Duration(minutes: 1)),
    );
    expect(scheduler.maxConcurrentScheduled, 3);
  });
}
