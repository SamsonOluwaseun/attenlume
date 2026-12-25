import 'package:flutter_test/flutter_test.dart';

import '../../fixtures/fixtures.dart';

void main() {
  late TestData t;

  setUp(() => t = TestData());
  tearDown(() => t.close());

  test('P3-05 FR-ACT-08 set, change, remove, mark done and reopen', () async {
    final conf = await t.conference();
    final act = await t.activities.create(
      conferenceId: conf.id,
      typeId: builtinTypeId('business_conversation'),
      title: 'Coffee chat',
      followUpText: 'Email slides',
    );
    expect(act.followUpReminderUtc, isNull);
    expect(act.followUpDone, isFalse);

    final first = DateTime.utc(2026, 11, 5, 9, 0);
    await t.activities.setFollowUpReminder(act.id, first);
    var saved = (await t.activities.get(act.id))!;
    expect(saved.followUpReminderUtc, first);
    expect(saved.followUpDone, isFalse);

    final second = DateTime.utc(2026, 11, 7, 9, 0);
    await t.activities.setFollowUpReminder(act.id, second);
    saved = (await t.activities.get(act.id))!;
    expect(saved.followUpReminderUtc, second);

    await t.activities.markFollowUpDone(act.id);
    saved = (await t.activities.get(act.id))!;
    expect(saved.followUpDone, isTrue);

    await t.activities.markFollowUpDone(act.id, done: false);
    saved = (await t.activities.get(act.id))!;
    expect(saved.followUpDone, isFalse);

    // Setting a new reminder clears done.
    await t.activities.markFollowUpDone(act.id);
    await t.activities.setFollowUpReminder(act.id, first);
    saved = (await t.activities.get(act.id))!;
    expect(saved.followUpDone, isFalse);
    expect(saved.followUpReminderUtc, first);

    await t.activities.setFollowUpReminder(act.id, null);
    saved = (await t.activities.get(act.id))!;
    expect(saved.followUpReminderUtc, isNull);
  });

  test(
    'P3-05 FR-ACT-08 listPendingReminders excludes done, blank and archived',
    () async {
      final active = await t.conference(name: 'Samlytics Conference 2026');
      final archived = await t.conference(
        name: 'Samlytics Conference 2026 Old',
      );
      await t.conferences.archive(archived.id);

      final reminder = DateTime.utc(2026, 11, 10, 9, 0);
      final keep = await t.activities.create(
        conferenceId: active.id,
        typeId: builtinTypeId('business_conversation'),
        followUpText: 'Send proposal',
        followUpReminderUtc: reminder,
      );
      await t.activities.create(
        conferenceId: active.id,
        typeId: builtinTypeId('business_conversation'),
        followUpText: 'Already completed',
        followUpReminderUtc: reminder,
        followUpDone: true,
      );
      await t.activities.create(
        conferenceId: active.id,
        typeId: builtinTypeId('business_conversation'),
        followUpText: '   ',
        followUpReminderUtc: reminder,
      );
      await t.activities.create(
        conferenceId: active.id,
        typeId: builtinTypeId('business_conversation'),
        followUpText: 'No reminder yet',
      );
      await t.activities.create(
        conferenceId: archived.id,
        typeId: builtinTypeId('business_conversation'),
        followUpText: 'In archived conference',
        followUpReminderUtc: reminder,
      );

      final pending = await t.activities.listPendingReminders();
      expect(pending.map((a) => a.id), [keep.id]);

      final inArchived = await t.activities
          .listWithFollowUpReminderForConference(archived.id);
      expect(inArchived, hasLength(1));
    },
  );

  test(
    'P3-05 FR-ACT-08 listPendingReminders orders earliest reminder first',
    () async {
      final conf = await t.conference();
      final third = await t.activities.create(
        conferenceId: conf.id,
        typeId: builtinTypeId('business_conversation'),
        followUpText: 'Third',
        followUpReminderUtc: DateTime.utc(2026, 11, 12, 9, 0),
      );
      final first = await t.activities.create(
        conferenceId: conf.id,
        typeId: builtinTypeId('business_conversation'),
        followUpText: 'First',
        followUpReminderUtc: DateTime.utc(2026, 11, 10, 9, 0),
      );
      final second = await t.activities.create(
        conferenceId: conf.id,
        typeId: builtinTypeId('business_conversation'),
        followUpText: 'Second',
        followUpReminderUtc: DateTime.utc(2026, 11, 11, 9, 0),
      );

      final pending = await t.activities.listPendingReminders();
      expect(pending.map((a) => a.id).toList(), [
        first.id,
        second.id,
        third.id,
      ]);
    },
  );
}
