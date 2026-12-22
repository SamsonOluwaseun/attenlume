import 'dart:async';

import 'package:attenlume/domain/models/activity.dart';
import 'package:attenlume/domain/services/follow_up_reminder.dart';
import 'package:attenlume/domain/services/follow_up_reminder_coordinator.dart';
import 'package:attenlume/domain/services/follow_up_reminder_scheduler.dart';
import 'package:flutter_test/flutter_test.dart';

import '../fixtures/fixtures.dart';

class FakeFollowUpReminderScheduler implements FollowUpReminderScheduler {
  FakeFollowUpReminderScheduler({
    this.scheduleResult = ReminderScheduleStatus.scheduled,
  });

  ReminderScheduleStatus scheduleResult;
  bool initialized = false;
  final scheduled = <(Activity, bool)>[];
  final cancelled = <String>[];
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
    scheduled.add((activity, requestPermission));
    return scheduleResult;
  }

  @override
  Future<void> cancel(String activityId) async {
    cancelled.add(activityId);
  }

  void clearLog() {
    scheduled.clear();
    cancelled.clear();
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
}
