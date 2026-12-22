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
  });

  ReminderScheduleStatus scheduleResult;
  bool initialized = false;
  final scheduled = <(Activity, bool)>[];
  final cancelled = <String>[];
  final events = <String>[];
  final activeScheduledIds = <String>{};
  Future<void> Function(Activity activity)? onSchedule;
  final _taps = StreamController<FollowUpNotificationTap>.broadcast();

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
    activeScheduledIds.add(activity.id);
    return scheduleResult;
  }

  @override
  Future<void> cancel(String activityId) async {
    cancelled.add(activityId);
    events.add('cancel:$activityId');
    activeScheduledIds.remove(activityId);
  }

  void clearLog() {
    scheduled.clear();
    cancelled.clear();
    events.clear();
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
    final act = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      followUpText: 'Send brochure',
      followUpReminderUtc: DateTime.utc(2026, 11, 4, 9, 0),
    );

    final editedStatus = await coordinator.syncActivityAfterEdit(
      act,
      requestPermission: true,
    );
    expect(editedStatus, ReminderScheduleStatus.expired);
    expect(scheduler.cancelled, [act.id]);

    scheduler.clearLog();
    final nonEditedStatus = await coordinator.syncActivityAfterEdit(
      act,
      requestPermission: false,
    );
    expect(nonEditedStatus, isNull);
    expect(scheduler.cancelled, [act.id]);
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
}
