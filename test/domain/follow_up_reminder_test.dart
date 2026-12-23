import 'package:attenlume/data/local_database/builtin_activity_types.dart';
import 'package:attenlume/domain/models/activity.dart';
import 'package:attenlume/domain/models/conference.dart';
import 'package:attenlume/domain/models/enums.dart';
import 'package:attenlume/domain/services/follow_up_reminder.dart';
import 'package:flutter_test/flutter_test.dart';

ActivitySummary _summary(
  String id, {
  String title = 'Conversation',
  String? contactName,
  String? followUpText = 'Follow up',
  DateTime? reminderUtc,
  bool done = false,
  bool isPrivate = false,
  DateTime? createdAt,
}) {
  final at = createdAt ?? DateTime.utc(2026, 3, 27, 10, 0);
  final typeDef = builtinActivityTypes.firstWhere(
    (t) => t.key == 'business_conversation',
  );
  final type = ActivityType(
    id: typeDef.id,
    key: typeDef.key,
    label: typeDef.label,
    icon: typeDef.icon,
    isBuiltin: true,
    sortOrder: 0,
    createdAt: at,
    updatedAt: at,
  );
  return ActivitySummary(
    activity: Activity(
      id: id,
      conferenceId: 'conf-1',
      typeId: type.id,
      title: title,
      speakerNames: const [],
      tags: const [],
      status: ActivityStatus.completed,
      recordingPermissionStatus: RecordingPermissionStatus.participantAware,
      isPrivate: isPrivate,
      contactName: contactName,
      followUpText: followUpText,
      followUpReminderUtc: reminderUtc,
      followUpDone: done,
      createdAt: at,
      updatedAt: at,
    ),
    type: type,
    effectiveProfile: RecordingProfile.balanced,
    statusPillStatus: StatusPillStatus.saved,
    duration: Duration.zero,
    photoCount: 0,
    bookmarkCount: 0,
  );
}

void main() {
  group('P3-05 FR-ACT-08 preset times in local timezone and across DST', () {
    test(
      'P3-05 Tomorrow 9:00 crosses Europe/London spring forward (late March)',
      () {
        // Saturday 28 March 2026, 15:00 GMT.
        final nowUtc = DateTime.utc(2026, 3, 28, 15, 0);
        final tomorrow = computeFollowUpPresetUtc(
          preset: FollowUpReminderPreset.tomorrow9am,
          nowUtc: nowUtc,
          timezone: 'Europe/London',
        );
        // Sunday 29 March 2026 09:00 BST == 08:00 UTC.
        expect(tomorrow, DateTime.utc(2026, 3, 29, 8, 0));
      },
    );

    test('P3-05 In 3 days (9:00) crosses Europe/London spring forward', () {
      // Friday 27 March 2026, 14:30 GMT.
      final nowUtc = DateTime.utc(2026, 3, 27, 14, 30);
      final inThree = computeFollowUpPresetUtc(
        preset: FollowUpReminderPreset.inThreeDays9am,
        nowUtc: nowUtc,
        timezone: 'Europe/London',
      );
      // Monday 30 March 2026 09:00 BST == 08:00 UTC.
      expect(inThree, DateTime.utc(2026, 3, 30, 8, 0));
    });

    test(
      'P3-05 Next week (Monday 9:00) from Monday jumps 7 days and crosses DST',
      () {
        // Monday 23 March 2026, 10:00 GMT.
        final nowUtc = DateTime.utc(2026, 3, 23, 10, 0);
        final nextMon = computeFollowUpPresetUtc(
          preset: FollowUpReminderPreset.nextWeekMonday9am,
          nowUtc: nowUtc,
          timezone: 'Europe/London',
        );
        // Monday 30 March 2026 09:00 BST == 08:00 UTC.
        expect(nextMon, DateTime.utc(2026, 3, 30, 8, 0));
      },
    );

    test('P3-05 Next week (Monday 9:00) from Sunday picks the next day', () {
      // Sunday 29 March 2026, 18:00 BST (17:00 UTC).
      final nowUtc = DateTime.utc(2026, 3, 29, 17, 0);
      final nextMon = computeFollowUpPresetUtc(
        preset: FollowUpReminderPreset.nextWeekMonday9am,
        nowUtc: nowUtc,
        timezone: 'Europe/London',
      );
      // Monday 30 March 2026 09:00 BST == 08:00 UTC.
      expect(nextMon, DateTime.utc(2026, 3, 30, 8, 0));
    });

    test('P3-05 FR-ACT-08 utcToLocalDateTime and localDateTimeToUtc round-trip exact instants', () {
      final instant = DateTime.utc(2026, 11, 5, 14, 30);
      for (final tzName in [
        'Asia/Tokyo',
        'Pacific/Honolulu',
        'Europe/London',
        'Invalid/Zone',
      ]) {
        final local = utcToLocalDateTime(instant, timezone: tzName);
        final roundTripped = localDateTimeToUtc(
          year: local.year,
          month: local.month,
          day: local.day,
          hour: local.hour,
          minute: local.minute,
          timezone: tzName,
        );
        expect(roundTripped, instant, reason: 'timezone=$tzName');
      }
    });

    test('P3-05 FR-ACT-08 localDateTimeToUtc rejects nonexistent spring-forward time and accepts ambiguous autumn time', () {
      // Europe/London springs forward from 01:00 GMT to 02:00 BST on
      // Sunday 28 March 2027.
      expect(
        localDateTimeToUtc(
          year: 2027,
          month: 3,
          day: 28,
          hour: 1,
          minute: 30,
          timezone: 'Europe/London',
        ),
        isNull,
      );
      expect(
        localDateTimeToUtc(
          year: 2027,
          month: 3,
          day: 28,
          hour: 1,
          minute: 0,
          timezone: 'Europe/London',
        ),
        isNull,
      );
      expect(
        localDateTimeToUtc(
          year: 2027,
          month: 3,
          day: 28,
          hour: 0,
          minute: 59,
          timezone: 'Europe/London',
        ),
        DateTime.utc(2027, 3, 28, 0, 59),
      );
      expect(
        localDateTimeToUtc(
          year: 2027,
          month: 3,
          day: 28,
          hour: 2,
          minute: 0,
          timezone: 'Europe/London',
        ),
        DateTime.utc(2027, 3, 28, 1, 0),
      );

      // Ambiguous autumn fall-back time on Sunday 31 October 2027 stays accepted.
      final autumnUtc = localDateTimeToUtc(
        year: 2027,
        month: 10,
        day: 31,
        hour: 1,
        minute: 30,
        timezone: 'Europe/London',
      );
      expect(autumnUtc, isNotNull);
      final autumnLocal = utcToLocalDateTime(
        autumnUtc!,
        timezone: 'Europe/London',
      );
      expect(autumnLocal.year, 2027);
      expect(autumnLocal.month, 10);
      expect(autumnLocal.day, 31);
      expect(autumnLocal.hour, 1);
      expect(autumnLocal.minute, 30);
    });
  });

  group('P3-05 FR-ACT-08 notification title, id, payload and sorting', () {
    test(
      'P3-05 title prefers contact name and falls back to activity title',
      () {
        final withContact = _summary(
          'a1',
          title: 'Conversation 1, 10:00',
          contactName: 'Sam Sample',
        ).activity;
        expect(followUpNotificationTitle(withContact), 'Follow up: Sam Sample');

        final withoutContact = _summary(
          'a2',
          title: 'Exhibit chat',
          contactName: '   ',
        ).activity;
        expect(
          followUpNotificationTitle(withoutContact),
          'Follow up: Exhibit chat',
        );
      },
    );

    test('P3-05 FR-ACT-08 private activity uses generic notification title and body', () {
      final privateAct = _summary(
        'priv-1',
        title: 'Confidential deal',
        contactName: 'Dr Morgan Private',
        followUpText: 'Send signed NDA draft',
        isPrivate: true,
      ).activity;
      final title = followUpNotificationTitle(privateAct);
      final body = followUpNotificationBody(privateAct);
      expect(title, 'Follow-up reminder');
      expect(body, 'You have a follow-up due. Open Attenlume to see it.');
      for (final text in [title, body]) {
        expect(text, isNot(contains('Dr Morgan Private')));
        expect(text, isNot(contains('Confidential deal')));
        expect(text, isNot(contains('Send signed NDA draft')));
        expect(text, isNot(contains('\u2014')));
      }
      final encoded = encodeFollowUpPayload(
        conferenceId: privateAct.conferenceId,
        activityId: privateAct.id,
      );
      expect(
        decodeFollowUpPayload(encoded),
        FollowUpNotificationTap(
          conferenceId: privateAct.conferenceId,
          activityId: privateAct.id,
        ),
      );

      final publicAct = _summary(
        'pub-1',
        title: 'Confidential deal',
        contactName: 'Dr Morgan Private',
        followUpText: 'Send signed NDA draft',
        isPrivate: false,
      ).activity;
      expect(
        followUpNotificationTitle(publicAct),
        'Follow up: Dr Morgan Private',
      );
      expect(followUpNotificationBody(publicAct), 'Send signed NDA draft');
    });

    test(
      'P3-05 notification id is deterministic and avoids foreground id 1001',
      () {
        final id1 = followUpNotificationId('act-1');
        final id2 = followUpNotificationId('act-1');
        final id3 = followUpNotificationId('act-2');
        expect(id1, id2);
        expect(id1, isNot(equals(id3)));
        expect(id1, greaterThanOrEqualTo(100000));
      },
    );

    test('P3-05 FR-ACT-08 resolveFollowUpNotificationId probes past colliding '
        'activities, reuses existing id, and wraps within follow-up range', () {
      const collidingA = '12345678-1234-4234-8123-037bf588cc2c';
      const collidingB = '12345678-1234-4234-8123-c240ef55bc41';
      final payloadA = encodeFollowUpPayload(
        conferenceId: 'conf-1',
        activityId: collidingA,
      );
      final payloadB = encodeFollowUpPayload(
        conferenceId: 'conf-1',
        activityId: collidingB,
      );

      expect(followUpNotificationId(collidingA), 497348796);
      expect(followUpNotificationId(collidingB), 497348796);

      // Empty list uses hash id.
      expect(resolveFollowUpNotificationId(collidingA, const []), 497348796);

      // First activity holds hash id: second probes upwards.
      expect(
        resolveFollowUpNotificationId(collidingB, [
          (id: 497348796, payload: payloadA),
        ]),
        497348797,
      );

      // Both hold distinct ids: each reuses its own existing id.
      final both = [
        (id: 497348796, payload: payloadA),
        (id: 497348797, payload: payloadB),
      ];
      expect(resolveFollowUpNotificationId(collidingA, both), 497348796);
      expect(resolveFollowUpNotificationId(collidingB, both), 497348797);

      // Only second holds probed id: still reuses it.
      expect(
        resolveFollowUpNotificationId(collidingB, [
          (id: 497348797, payload: payloadB),
        ]),
        497348797,
      );

      // Multiple consecutive collisions probe until free.
      final payloadC = encodeFollowUpPayload(
        conferenceId: 'conf-1',
        activityId: 'other-c',
      );
      expect(
        resolveFollowUpNotificationId(collidingB, [
          (id: 497348796, payload: payloadA),
          (id: 497348797, payload: payloadC),
        ]),
        497348798,
      );

      // Wrap-around stays inside follow-up range, never hitting 99999 or 1001.
      final wrapped = resolveFollowUpNotificationId(collidingB, [
        (id: followUpNotificationIdMax, payload: payloadA),
      ], startId: followUpNotificationIdMax);
      expect(wrapped, followUpNotificationIdMin);
      expect(wrapped, isNot(followUpTopUpNotificationId));
      expect(wrapped, isNot(1001));

      // Reserved ids with matching payload are never reused.
      expect(
        resolveFollowUpNotificationId(collidingA, [
          (id: 1001, payload: payloadA),
          (id: followUpTopUpNotificationId, payload: payloadA),
        ]),
        497348796,
      );

      // Null, malformed, and top-up payloads are ignored.
      expect(
        resolveFollowUpNotificationId(collidingA, [
          const (id: 497348796, payload: null),
          const (id: 497348796, payload: 'not-json'),
          (id: 497348796, payload: encodeFollowUpTopUpPayload()),
        ]),
        497348796,
      );
    });

    test('P3-05 FR-ACT-08 resolveFollowUpCancelIds cancels matching payloads '
        'and protects colliding hash ids', () {
      const collidingA = '12345678-1234-4234-8123-037bf588cc2c';
      const collidingB = '12345678-1234-4234-8123-c240ef55bc41';
      final payloadA = encodeFollowUpPayload(
        conferenceId: 'conf-1',
        activityId: collidingA,
      );
      final payloadB = encodeFollowUpPayload(
        conferenceId: 'conf-1',
        activityId: collidingB,
      );

      // Empty list cancels hash id.
      expect(resolveFollowUpCancelIds(collidingA, const []), [497348796]);

      // First holds hash id, second holds probed id.
      final both = [
        (id: 497348796, payload: payloadA),
        (id: 497348797, payload: payloadB),
      ];
      expect(resolveFollowUpCancelIds(collidingA, both), [497348796]);
      expect(resolveFollowUpCancelIds(collidingB, both), [497348797]);

      // Only first holds hash id: cancelling second cancels nothing.
      expect(
        resolveFollowUpCancelIds(collidingB, [
          (id: 497348796, payload: payloadA),
        ]),
        isEmpty,
      );

      // Only second holds probed id: cancelling second cancels both its probed
      // id and the unheld hash id.
      expect(
        resolveFollowUpCancelIds(collidingB, [
          (id: 497348797, payload: payloadB),
        ]),
        unorderedEquals([497348797, 497348796]),
      );

      // Multiple notifications (e.g. pending and active) for the same activity
      // are all cancelled.
      expect(
        resolveFollowUpCancelIds(collidingA, [
          (id: 497348796, payload: payloadA),
          (id: 497348800, payload: payloadA),
          (id: 497348797, payload: payloadB),
        ]),
        unorderedEquals([497348796, 497348800]),
      );

      // Reserved ids with matching payload are never cancelled.
      expect(
        resolveFollowUpCancelIds(collidingA, [
          (id: 1001, payload: payloadA),
          (id: followUpTopUpNotificationId, payload: payloadA),
        ]),
        [497348796],
      );
    });

    test('P3-05 payload round-trips and rejects malformed input', () {
      final encoded = encodeFollowUpPayload(
        conferenceId: 'c1',
        activityId: 'a1',
      );
      expect(
        decodeFollowUpPayload(encoded),
        const FollowUpNotificationTap(conferenceId: 'c1', activityId: 'a1'),
      );
      expect(decodeFollowUpPayload('not json'), isNull);
      expect(decodeFollowUpPayload('{}'), isNull);
    });

    test(
      'P3-05 sortPendingFollowUps orders due, upcoming, then no reminder',
      () {
        final now = DateTime.utc(2026, 11, 4, 12, 0);
        final items = [
          _summary(
            'no-rem',
            reminderUtc: null,
            createdAt: DateTime.utc(2026, 11, 4, 9, 0),
          ),
          _summary(
            'upcoming-late',
            reminderUtc: DateTime.utc(2026, 11, 6, 9, 0),
          ),
          _summary(
            'done',
            reminderUtc: DateTime.utc(2026, 11, 4, 8, 0),
            done: true,
          ),
          _summary(
            'blank',
            followUpText: '   ',
            reminderUtc: DateTime.utc(2026, 11, 4, 8, 0),
          ),
          _summary('due-now', reminderUtc: now),
          _summary(
            'overdue-earliest',
            reminderUtc: DateTime.utc(2026, 11, 3, 9, 0),
          ),
          _summary(
            'upcoming-soon',
            reminderUtc: DateTime.utc(2026, 11, 5, 9, 0),
          ),
        ];

        final sorted = sortPendingFollowUps(items, now);
        expect(sorted.map((s) => s.activity.id).toList(), [
          'overdue-earliest',
          'due-now',
          'upcoming-soon',
          'upcoming-late',
          'no-rem',
        ]);
      },
    );

    test('P3-05 FR-ACT-08 top-up notification id, copy, payload and queued message are private-safe and honest', () {
      expect(followUpTopUpNotificationId, isNot(1001));
      expect(followUpTopUpNotificationId, lessThan(100000));
      expect(
        followUpTopUpNotificationId,
        isNot(followUpNotificationId('act-1')),
      );

      final topUpPayload = encodeFollowUpTopUpPayload();
      expect(isFollowUpTopUpPayload(topUpPayload), isTrue);
      expect(decodeFollowUpPayload(topUpPayload), isNull);

      final activityPayload = encodeFollowUpPayload(
        conferenceId: 'conf-1',
        activityId: 'act-1',
      );
      expect(isFollowUpTopUpPayload(activityPayload), isFalse);
      expect(isFollowUpTopUpPayload(null), isFalse);
      expect(isFollowUpTopUpPayload(''), isFalse);
      expect(isFollowUpTopUpPayload('not json'), isFalse);

      expect(
        followUpQueuedReminderMessage,
        contains('next time you open Attenlume'),
      );
      expect(
        followUpQueuedReminderMessage,
        isNot(contains('closer to the time')),
      );
      for (final text in [
        followUpTopUpNotificationTitle,
        followUpTopUpNotificationBody,
        followUpQueuedReminderMessage,
        followUpNonexistentLocalTimeMessage,
      ]) {
        expect(text, isNot(contains('\u2014')));
      }
    });

    test('P3-05 FR-ACT-08 followUpSavedWithoutAlertMessage explains each reason in plain British English', () {
      final at = DateTime.utc(2026, 11, 4, 10, 0);
      Conference makeConf({bool archived = false}) => Conference(
        id: 'conf-1',
        name: 'Samlytics Conference 2026',
        timezone: 'Europe/London',
        requestedOutputs: const [],
        defaultRecordingProfile: RecordingProfile.balanced,
        archivedAt: archived ? at : null,
        createdAt: at,
        updatedAt: at,
      );

      final missing = followUpSavedWithoutAlertMessage(conference: null);
      final archived = followUpSavedWithoutAlertMessage(
        conference: makeConf(archived: true),
      );
      final done = followUpSavedWithoutAlertMessage(
        conference: makeConf(),
        activity: _summary('a1', done: true).activity,
      );
      final noActionNull = followUpSavedWithoutAlertMessage(
        conference: makeConf(),
        activity: _summary('a2', followUpText: null).activity,
      );
      final noActionBlank = followUpSavedWithoutAlertMessage(
        conference: makeConf(),
        activity: _summary('a3', followUpText: '   ').activity,
      );
      final fallback = followUpSavedWithoutAlertMessage(
        conference: makeConf(),
        activity: _summary('a4').activity,
      );

      expect(missing, contains('conference could not be found'));
      expect(archived, contains('the conference is archived'));
      expect(done, contains('marked done'));
      expect(noActionNull, contains('no follow-up action'));
      expect(noActionBlank, contains('no follow-up action'));
      expect(fallback, 'Reminder saved, but no alert will be shown.');

      for (final message in [
        missing,
        archived,
        done,
        noActionNull,
        noActionBlank,
        fallback,
      ]) {
        expect(message, contains('Reminder saved, but no alert'));
        expect(message, isNot(contains('\u2014')));
      }
    });
  });
}
