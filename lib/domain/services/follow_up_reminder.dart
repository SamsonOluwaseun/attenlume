/// Pure Dart follow-up reminder scheduling math, sorting, formatting, and
/// notification payload helpers (P3-05, FR-ACT-08).
library;

import 'dart:convert';

import 'package:timezone/timezone.dart' as tz;

import '../models/activity.dart';
import '../models/conference.dart';
import 'activity_title.dart';

/// Quick reminder presets offered when setting a follow-up reminder.
enum FollowUpReminderPreset {
  tomorrow9am('Tomorrow 9:00'),
  inThreeDays9am('In 3 days (9:00)'),
  nextWeekMonday9am('Next week (Monday 9:00)');

  const FollowUpReminderPreset(this.label);
  final String label;
}

/// Which group a pending follow-up belongs to on the conference home screen.
enum FollowUpBucket { due, upcoming, noReminder }

/// The conversation referenced by a tapped follow-up reminder notification.
class FollowUpNotificationTap {
  const FollowUpNotificationTap({
    required this.conferenceId,
    required this.activityId,
  });

  final String conferenceId;
  final String activityId;

  @override
  bool operator ==(Object other) =>
      other is FollowUpNotificationTap &&
      other.conferenceId == conferenceId &&
      other.activityId == activityId;

  @override
  int get hashCode => Object.hash(conferenceId, activityId);

  @override
  String toString() =>
      'FollowUpNotificationTap(conferenceId: $conferenceId, activityId: $activityId)';
}

tz.Location _resolveLocation(String timezone) {
  ensureTimeZonesLoaded();
  try {
    return tz.getLocation(timezone);
  } on tz.LocationNotFoundException {
    return tz.UTC;
  }
}

/// Computes the UTC instant for [preset] relative to [nowUtc] in the local
/// IANA [timezone], preserving local 09:00 across DST changes (e.g.
/// Europe/London in late March).
DateTime computeFollowUpPresetUtc({
  required FollowUpReminderPreset preset,
  required DateTime nowUtc,
  required String timezone,
}) {
  final location = _resolveLocation(timezone);
  final nowLocal = tz.TZDateTime.from(nowUtc.toUtc(), location);
  final int daysAhead;
  switch (preset) {
    case FollowUpReminderPreset.tomorrow9am:
      daysAhead = 1;
    case FollowUpReminderPreset.inThreeDays9am:
      daysAhead = 3;
    case FollowUpReminderPreset.nextWeekMonday9am:
      // Monday -> +7, Tuesday -> +6, ..., Sunday -> +1.
      daysAhead = 8 - nowLocal.weekday;
  }
  return tz.TZDateTime(
    location,
    nowLocal.year,
    nowLocal.month,
    nowLocal.day + daysAhead,
    9,
    0,
  ).toUtc();
}

/// Converts a local wall-clock date/time in [timezone] to UTC.
///
/// Returns `null` when the wall-clock time does not exist because clocks spring
/// forward (for example `01:30` in `Europe/London` on 28 March 2027). Ambiguous
/// autumn fall-back times (which occur twice) remain accepted.
DateTime? localDateTimeToUtc({
  required int year,
  required int month,
  required int day,
  required int hour,
  required int minute,
  required String timezone,
}) {
  final location = _resolveLocation(timezone);
  final utc = tz.TZDateTime(location, year, month, day, hour, minute).toUtc();
  final roundTripped = tz.TZDateTime.from(utc, location);
  if (roundTripped.year != year ||
      roundTripped.month != month ||
      roundTripped.day != day ||
      roundTripped.hour != hour ||
      roundTripped.minute != minute) {
    return null;
  }
  return utc;
}

/// Plain British English message shown when the user picks a wall-clock time
/// skipped by a spring-forward daylight saving transition.
const followUpNonexistentLocalTimeMessage =
    'That time does not exist on that day because the clocks go forward. '
    'Please choose another time.';

/// Converts a UTC instant to wall-clock date/time in [timezone], using the
/// same IANA lookup and UTC fallback as [localDateTimeToUtc].
tz.TZDateTime utcToLocalDateTime(DateTime utc, {required String timezone}) {
  final location = _resolveLocation(timezone);
  return tz.TZDateTime.from(utc.toUtc(), location);
}

/// Inclusive lower bound for follow-up reminder notification IDs, well clear
/// of `RecordingForegroundService.NOTIFICATION_ID` (1001) and
/// [followUpTopUpNotificationId] (99999).
const int followUpNotificationIdMin = 100000;

/// Number of IDs in the follow-up reminder notification ID range (30-bit span).
const int followUpNotificationIdSpan = 0x40000000;

/// Inclusive upper bound for follow-up reminder notification IDs.
const int followUpNotificationIdMax =
    followUpNotificationIdMin + followUpNotificationIdSpan - 1;

/// True when [id] lies inside the follow-up reminder notification ID range
/// (and therefore cannot collide with `1001` or [followUpTopUpNotificationId]).
bool isFollowUpNotificationId(int id) =>
    id >= followUpNotificationIdMin && id <= followUpNotificationIdMax;

/// An existing OS notification's ID and optional payload.
typedef FollowUpNotificationEntry = ({int id, String? payload});

/// Deterministic non-negative 32-bit notification ID for [activityId], offset
/// well clear of `RecordingForegroundService.NOTIFICATION_ID` (1001).
int followUpNotificationId(String activityId) {
  // FNV-1a 32-bit hash.
  var hash = 0x811c9dc5;
  for (final unit in activityId.codeUnits) {
    hash ^= unit;
    hash = (hash * 0x01000193) & 0xFFFFFFFF;
  }
  return followUpNotificationIdMin + (hash & 0x3FFFFFFF);
}

/// Resolves a collision-free follow-up notification ID for [activityId]
/// against [existing] pending and active OS notifications.
///
/// Reuses an existing ID inside the follow-up range whose payload belongs to
/// [activityId] (provided no other activity shares that ID). Otherwise starts
/// from [startId] (when valid) or [followUpNotificationId] and probes upwards,
/// wrapping inside `[followUpNotificationIdMin, followUpNotificationIdMax]`,
/// until finding an ID not held by a different activity.
int resolveFollowUpNotificationId(
  String activityId,
  Iterable<FollowUpNotificationEntry> existing, {
  int? startId,
}) {
  final ownIds = <int>[];
  final otherActivityIds = <int>{};
  for (final entry in existing) {
    final tap = decodeFollowUpPayload(entry.payload);
    if (tap == null) continue;
    if (tap.activityId == activityId) {
      if (isFollowUpNotificationId(entry.id)) {
        ownIds.add(entry.id);
      }
    } else {
      otherActivityIds.add(entry.id);
    }
  }

  for (final id in ownIds) {
    if (!otherActivityIds.contains(id)) return id;
  }

  final baseId = (startId != null && isFollowUpNotificationId(startId))
      ? startId
      : followUpNotificationId(activityId);
  var candidate = baseId;
  while (otherActivityIds.contains(candidate) ||
      !isFollowUpNotificationId(candidate)) {
    candidate = candidate >= followUpNotificationIdMax
        ? followUpNotificationIdMin
        : candidate + 1;
    if (candidate == baseId) return baseId;
  }
  return candidate;
}

/// Returns the notification IDs to cancel for [activityId] given [existing]
/// pending and active OS notifications.
///
/// Includes every follow-up-range notification whose payload names
/// [activityId], plus [followUpNotificationId] only when no different
/// activity's notification holds that hash ID.
List<int> resolveFollowUpCancelIds(
  String activityId,
  Iterable<FollowUpNotificationEntry> existing,
) {
  final idsToCancel = <int>{};
  final otherActivityIds = <int>{};
  for (final entry in existing) {
    final tap = decodeFollowUpPayload(entry.payload);
    if (tap == null) continue;
    if (tap.activityId == activityId) {
      if (isFollowUpNotificationId(entry.id)) {
        idsToCancel.add(entry.id);
      }
    } else {
      otherActivityIds.add(entry.id);
    }
  }

  final hashId = followUpNotificationId(activityId);
  if (!otherActivityIds.contains(hashId)) {
    idsToCancel.add(hashId);
  }
  return idsToCancel.toList();
}

/// Fixed notification ID for the single "top-up" notification scheduled when
/// future reminders exceed the platform cap. Strictly below the 100000+ range
/// of [followUpNotificationId] and well clear of
/// `RecordingForegroundService.NOTIFICATION_ID` (1001).
const int followUpTopUpNotificationId = 99999;

/// Generic, private-safe title for the overflow top-up notification.
const followUpTopUpNotificationTitle = 'Attenlume';

/// Generic, private-safe body for the overflow top-up notification.
const followUpTopUpNotificationBody =
    'You have more follow-up reminders waiting. Open Attenlume so they can be '
    'scheduled.';

const _followUpTopUpPayloadType = 'follow_up_top_up';

/// Encodes the payload for the overflow top-up notification. Tapping it opens
/// the app without navigating to a specific activity.
String encodeFollowUpTopUpPayload() =>
    jsonEncode({'type': _followUpTopUpPayloadType});

/// True when [payload] belongs to the overflow top-up notification.
bool isFollowUpTopUpPayload(String? payload) {
  if (payload == null || payload.isEmpty) return false;
  try {
    final decoded = jsonDecode(payload);
    return decoded is Map<String, dynamic> &&
        decoded['type'] == _followUpTopUpPayloadType;
  } on FormatException {
    return false;
  }
}

/// Generic notification title used for private activities so sensitive
/// details stay off the lock screen.
const privateFollowUpNotificationTitle = 'Follow-up reminder';

/// Generic notification body used for private activities so sensitive
/// details stay off the lock screen.
const privateFollowUpNotificationBody =
    'You have a follow-up due. Open Attenlume to see it.';

/// Title shown in the reminder notification: generic text for private
/// activities, otherwise the contact name when present or the activity title.
String followUpNotificationTitle(Activity activity) {
  if (activity.isPrivate) return privateFollowUpNotificationTitle;
  final contact = activity.contactName?.trim() ?? '';
  final target = contact.isNotEmpty ? contact : activity.title.trim();
  return 'Follow up: $target';
}

/// Body shown in the reminder notification: generic text for private
/// activities, otherwise the follow-up action text.
String followUpNotificationBody(Activity activity) {
  if (activity.isPrivate) return privateFollowUpNotificationBody;
  return (activity.followUpText ?? '').trim();
}

/// True when [activity] has a non-blank follow-up action.
bool hasFollowUpAction(Activity activity) =>
    (activity.followUpText ?? '').trim().isNotEmpty;

/// Plain British English explanation shown when a reminder is saved without
/// scheduling an alert because the activity is not eligible for one.
String followUpSavedWithoutAlertMessage({
  required Conference? conference,
  Activity? activity,
}) {
  if (conference == null) {
    return 'Reminder saved, but no alert will be shown because the conference '
        'could not be found.';
  }
  if (conference.isArchived) {
    return 'Reminder saved, but no alert will be shown because the conference '
        'is archived.';
  }
  if (activity != null && activity.followUpDone) {
    return 'Reminder saved, but no alert will be shown because this follow-up '
        'is marked done.';
  }
  if (activity != null && !hasFollowUpAction(activity)) {
    return 'Reminder saved, but no alert will be shown because there is no '
        'follow-up action.';
  }
  return 'Reminder saved, but no alert will be shown.';
}

/// Plain British English message shown when a reminder is saved outside the
/// platform's pending notification cap and will be scheduled when Attenlume
/// is reopened.
const followUpQueuedReminderMessage =
    'Saved. This phone can only hold a limited number of reminders at once, '
    'so this one will be scheduled the next time you open Attenlume.';

/// Classifies [activity] into due/overdue, upcoming, or no reminder.
FollowUpBucket followUpBucketFor(Activity activity, DateTime nowUtc) {
  final reminder = activity.followUpReminderUtc;
  if (reminder == null) return FollowUpBucket.noReminder;
  final now = nowUtc.toUtc();
  return !reminder.toUtc().isAfter(now)
      ? FollowUpBucket.due
      : FollowUpBucket.upcoming;
}

/// Filters to pending follow-ups (non-blank follow-up action and not done) and
/// orders them: due or overdue first (earliest first), then upcoming (soonest
/// first), then without a reminder (chronological).
List<ActivitySummary> sortPendingFollowUps(
  List<ActivitySummary> summaries,
  DateTime nowUtc,
) {
  final now = nowUtc.toUtc();
  final pending = summaries
      .where((s) => hasFollowUpAction(s.activity) && !s.activity.followUpDone)
      .toList();

  int bucketRank(Activity a) => switch (followUpBucketFor(a, now)) {
    FollowUpBucket.due => 0,
    FollowUpBucket.upcoming => 1,
    FollowUpBucket.noReminder => 2,
  };

  DateTime chronologicalOf(Activity a) =>
      (a.actualStart ?? a.plannedStart ?? a.createdAt).toUtc();

  pending.sort((x, y) {
    final ax = x.activity;
    final ay = y.activity;
    final byBucket = bucketRank(ax).compareTo(bucketRank(ay));
    if (byBucket != 0) return byBucket;
    if (ax.followUpReminderUtc != null && ay.followUpReminderUtc != null) {
      final byReminder = ax.followUpReminderUtc!.toUtc().compareTo(
        ay.followUpReminderUtc!.toUtc(),
      );
      if (byReminder != 0) return byReminder;
    } else {
      final byTime = chronologicalOf(ax).compareTo(chronologicalOf(ay));
      if (byTime != 0) return byTime;
    }
    final byCreated = ax.createdAt.toUtc().compareTo(ay.createdAt.toUtc());
    if (byCreated != 0) return byCreated;
    return ax.id.compareTo(ay.id);
  });

  return pending;
}

const _weekdaysShort = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
const _monthsShort = [
  'Jan',
  'Feb',
  'Mar',
  'Apr',
  'May',
  'Jun',
  'Jul',
  'Aug',
  'Sep',
  'Oct',
  'Nov',
  'Dec',
];

/// Formats [reminderUtc] in local [timezone] in UK English, e.g.
/// "Today, 09:00", "Tomorrow, 09:00", "Mon 2 Nov, 09:00", or
/// "2 Nov 2027, 09:00" when in a different year from [nowUtc].
String formatFollowUpReminderTime(
  DateTime reminderUtc, {
  required DateTime nowUtc,
  required String timezone,
}) {
  final location = _resolveLocation(timezone);
  final local = tz.TZDateTime.from(reminderUtc.toUtc(), location);
  final nowLocal = tz.TZDateTime.from(nowUtc.toUtc(), location);

  String two(int n) => n.toString().padLeft(2, '0');
  final time = '${two(local.hour)}:${two(local.minute)}';

  final targetDay = DateTime.utc(local.year, local.month, local.day);
  final today = DateTime.utc(nowLocal.year, nowLocal.month, nowLocal.day);
  final diffDays = targetDay.difference(today).inDays;

  if (diffDays == 0) return 'Today, $time';
  if (diffDays == 1) return 'Tomorrow, $time';

  final month = _monthsShort[local.month - 1];
  if (local.year != nowLocal.year) {
    return '${local.day} $month ${local.year}, $time';
  }
  final weekday = _weekdaysShort[local.weekday - 1];
  return '$weekday ${local.day} $month, $time';
}

/// Encodes a notification payload identifying the conversation to open on tap.
String encodeFollowUpPayload({
  required String conferenceId,
  required String activityId,
}) => jsonEncode({'conferenceId': conferenceId, 'activityId': activityId});

/// Decodes a notification payload produced by [encodeFollowUpPayload].
FollowUpNotificationTap? decodeFollowUpPayload(String? payload) {
  if (payload == null || payload.isEmpty) return null;
  try {
    final decoded = jsonDecode(payload);
    if (decoded is! Map<String, dynamic>) return null;
    final conferenceId = decoded['conferenceId'];
    final activityId = decoded['activityId'];
    if (conferenceId is! String ||
        conferenceId.isEmpty ||
        activityId is! String ||
        activityId.isEmpty) {
      return null;
    }
    return FollowUpNotificationTap(
      conferenceId: conferenceId,
      activityId: activityId,
    );
  } on FormatException {
    return null;
  }
}
