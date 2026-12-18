import 'package:drift/drift.dart';

import '../../domain/models/conference.dart';
import '../../domain/models/enums.dart';
import '../local_database/app_database.dart';
import 'repository_support.dart';
import 'settings_repository.dart';

/// Conference and goal storage (BUILD_GUIDE 9.3 `ConferenceRepository`)
/// [P0-09].
///
/// Deleting here removes database rows only. Removing media files is a
/// separate, user-confirmed step (NFR-07, FR-CONF-08).
class ConferenceRepository {
  ConferenceRepository(
    this._db, {
    this._clock = systemUtcClock,
    this._newId = uuidV4,
  }) : _settings = SettingsRepository(_db);

  final AppDatabase _db;
  final UtcClock _clock;
  final IdGenerator _newId;
  final SettingsRepository _settings;

  /// Creates a conference. Only [name] and [timezone] are needed
  /// (FR-CONF-01, FR-CONF-02).
  ///
  /// The recording profile is copied from the global default unless given
  /// (FR-QUAL-02).
  Future<Conference> create({
    required String name,
    required String timezone,
    String? description,
    String? venue,
    DateTime? startDate,
    DateTime? endDate,
    RoleType? roleType,
    String? roleText,
    List<RequestedOutput> requestedOutputs = const [],
    RecordingProfile? defaultRecordingProfile,
    DateTime? policyAcknowledgedAt,
  }) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError.value(name, 'name', 'A conference needs a name');
    }
    final profile =
        defaultRecordingProfile ??
        await _settings.globalDefaultRecordingProfile();
    final now = _clock();
    final id = _newId();
    await _db
        .into(_db.conferences)
        .insert(
          ConferencesCompanion.insert(
            id: id,
            name: trimmed,
            description: Value(description),
            venue: Value(venue),
            startDate: Value(startDate),
            endDate: Value(endDate),
            timezone: timezone,
            roleType: Value(roleType),
            roleText: Value(roleText),
            requestedOutputs: requestedOutputs,
            defaultRecordingProfile: profile,
            policyAcknowledgedAt: Value(policyAcknowledgedAt),
            createdAt: now,
            updatedAt: now,
          ),
        );
    return (await get(id))!;
  }

  Future<Conference?> get(String id) => (_db.select(
    _db.conferences,
  )..where((c) => c.id.equals(id))).getSingleOrNull();

  /// All conferences, newest start date first (FR-CONF-08).
  Future<List<Conference>> getAll({bool includeArchived = false}) {
    final query = _db.select(_db.conferences);
    if (!includeArchived) query.where((c) => c.archivedAt.isNull());
    query.orderBy([
      (c) => OrderingTerm(
        expression: c.startDate,
        mode: OrderingMode.desc,
        nulls: NullsOrder.last,
      ),
      (c) => OrderingTerm.desc(c.createdAt),
    ]);
    return query.get();
  }

  /// Recent conferences, newest first (FR-CONF-01).
  Future<List<Conference>> getRecent({
    int limit = 5,
    bool includeArchived = false,
  }) {
    final query = _db.select(_db.conferences);
    if (!includeArchived) query.where((c) => c.archivedAt.isNull());
    query.orderBy([
      (c) => OrderingTerm(
        expression: c.startDate,
        mode: OrderingMode.desc,
        nulls: NullsOrder.last,
      ),
      (c) => OrderingTerm.desc(c.createdAt),
    ]);
    query.limit(limit);
    return query.get();
  }

  /// Conferences, newest start date first. Archived ones are hidden unless
  /// [includeArchived] (NFR-02 keeps them accessible).
  Stream<List<Conference>> watchAll({bool includeArchived = false}) {
    final query = _db.select(_db.conferences);
    if (!includeArchived) query.where((c) => c.archivedAt.isNull());
    query.orderBy([
      (c) => OrderingTerm(
        expression: c.startDate,
        mode: OrderingMode.desc,
        nulls: NullsOrder.last,
      ),
      (c) => OrderingTerm.desc(c.createdAt),
    ]);
    return query.watch();
  }

  /// Applies [changes] and stamps `updated_at` (FR-CONF-08: edit any field).
  ///
  /// Use [changeDefaultRecordingProfile] for the profile.
  Future<void> update(String id, ConferencesCompanion changes) async {
    if (changes.defaultRecordingProfile.present) {
      throw ArgumentError('Use changeDefaultRecordingProfile');
    }
    await (_db.update(_db.conferences)..where((c) => c.id.equals(id))).write(
      changes.copyWith(id: const Value.absent(), updatedAt: Value(_clock())),
    );
  }

  /// Changes the conference default for new activities only (FR-QUAL-03).
  ///
  /// Existing activities that inherited the old default are pinned to it.
  /// With [includeUnrecordedActivities] (after the user confirms a bulk
  /// change), inheriting activities with no segments follow the new default
  /// instead. Explicit activity overrides are never touched.
  Future<void> changeDefaultRecordingProfile(
    String id,
    RecordingProfile profile, {
    bool includeUnrecordedActivities = false,
  }) => _db.transaction(() async {
    final conference = await get(id);
    if (conference == null) throw StateError('No conference $id');
    final old = conference.defaultRecordingProfile;
    if (old == profile) return;
    final now = _clock();

    final inheriting =
        await (_db.select(_db.activities)..where(
              (a) =>
                  a.conferenceId.equals(id) &
                  a.recordingProfileOverride.isNull(),
            ))
            .get();
    for (final activity in inheriting) {
      if (includeUnrecordedActivities && !await _hasSegments(activity.id)) {
        continue;
      }
      await (_db.update(
        _db.activities,
      )..where((a) => a.id.equals(activity.id))).write(
        ActivitiesCompanion(
          recordingProfileOverride: Value(old),
          updatedAt: Value(now),
        ),
      );
    }
    await (_db.update(_db.conferences)..where((c) => c.id.equals(id))).write(
      ConferencesCompanion(
        defaultRecordingProfile: Value(profile),
        updatedAt: Value(now),
      ),
    );
  });

  /// Activities that follow the conference default and have no segments
  /// yet: the ones a bulk profile change would move (FR-QUAL-03) [P1-09].
  Future<int> countUnrecordedInheritingActivities(String id) async {
    final inheriting =
        await (_db.select(_db.activities)..where(
              (a) =>
                  a.conferenceId.equals(id) &
                  a.recordingProfileOverride.isNull(),
            ))
            .get();
    var count = 0;
    for (final activity in inheriting) {
      if (!await _hasSegments(activity.id)) count++;
    }
    return count;
  }

  Future<bool> _hasSegments(String activityId) async {
    final row =
        await (_db.selectOnly(_db.recordingSegments)
              ..addColumns([_db.recordingSegments.id])
              ..where(_db.recordingSegments.activityId.equals(activityId))
              ..limit(1))
            .getSingleOrNull();
    return row != null;
  }

  /// Records the recording policy acknowledgement (FR-CONF-06).
  Future<void> acknowledgePolicy(String id) =>
      update(id, ConferencesCompanion(policyAcknowledgedAt: Value(_clock())));

  Future<void> archive(String id) =>
      update(id, ConferencesCompanion(archivedAt: Value(_clock())));

  Future<void> unarchive(String id) =>
      update(id, const ConferencesCompanion(archivedAt: Value(null)));

  /// Counts what [delete] would remove, for the confirmation (FR-CONF-08).
  Future<ConferenceDeletionSummary> deletionSummary(String id) =>
      _db.transaction(() async {
        final ids = await (_db.select(
          _db.activities,
        )..where((a) => a.conferenceId.equals(id))).map((a) => a.id).get();
        return _deletionCounts(id, ids.toSet());
      });

  Future<ConferenceDeletionSummary> _deletionCounts(
    String id,
    Set<String> activityIds,
  ) async {
    final row = await _db
        .customSelect(
          'SELECT '
          '(SELECT COUNT(*) FROM activities a WHERE a.conference_id = ?1) '
          '  AS activities, '
          '(SELECT COUNT(*) FROM recording_segments s '
          '  JOIN activities a ON a.id = s.activity_id '
          '  WHERE a.conference_id = ?1) AS segments, '
          '(SELECT COALESCE(SUM(s.bytes), 0) FROM recording_segments s '
          '  JOIN activities a ON a.id = s.activity_id '
          '  WHERE a.conference_id = ?1) AS audio_bytes, '
          '(SELECT COUNT(*) FROM photos p '
          '  JOIN activities a ON a.id = p.activity_id '
          '  WHERE a.conference_id = ?1) AS photos, '
          '(SELECT COALESCE(SUM(p.bytes), 0) FROM photos p '
          '  JOIN activities a ON a.id = p.activity_id '
          '  WHERE a.conference_id = ?1) AS photo_bytes, '
          '(SELECT COUNT(*) FROM bookmarks b '
          '  JOIN activities a ON a.id = b.activity_id '
          '  WHERE a.conference_id = ?1) AS bookmarks',
          variables: [Variable.withString(id)],
          readsFrom: {
            _db.activities,
            _db.recordingSegments,
            _db.photos,
            _db.bookmarks,
          },
        )
        .getSingle();
    return ConferenceDeletionSummary(
      activities: row.read<int>('activities'),
      segments: row.read<int>('segments'),
      photos: row.read<int>('photos'),
      bookmarks: row.read<int>('bookmarks'),
      audioBytes: row.read<int>('audio_bytes'),
      photoBytes: row.read<int>('photo_bytes'),
      activityIds: activityIds,
    );
  }

  /// Aggregates activity count, total recorded duration and storage used for this conference (FR-ACT-01).
  Future<ConferenceStats> stats(String id) async {
    final row = await _statsQuery(id).getSingle();
    return _parseStats(row);
  }

  /// Watches aggregate stats for this conference (FR-ACT-01).
  Stream<ConferenceStats> watchStats(String id) {
    return _statsQuery(id).watchSingle().map(_parseStats);
  }

  Selectable<QueryRow> _statsQuery(String id) {
    return _db.customSelect(
      'SELECT '
      '(SELECT COUNT(*) FROM activities a WHERE a.conference_id = ?1) AS activity_count, '
      '(SELECT COALESCE(SUM(s.duration_ms), 0) FROM recording_segments s '
      '  JOIN activities a ON a.id = s.activity_id '
      '  WHERE a.conference_id = ?1) AS total_duration_ms, '
      '((SELECT COALESCE(SUM(s.bytes), 0) FROM recording_segments s '
      '   JOIN activities a ON a.id = s.activity_id '
      '   WHERE a.conference_id = ?1) + '
      ' (SELECT COALESCE(SUM(p.bytes), 0) FROM photos p '
      '   JOIN activities a ON a.id = p.activity_id '
      '   WHERE a.conference_id = ?1)) AS total_storage_bytes',
      variables: [Variable.withString(id)],
      readsFrom: {_db.activities, _db.recordingSegments, _db.photos},
    );
  }

  ConferenceStats _parseStats(QueryRow row) {
    return ConferenceStats(
      activityCount: row.read<int>('activity_count'),
      totalRecordedDuration: Duration(
        milliseconds: row.read<int>('total_duration_ms'),
      ),
      totalStorageBytes: row.read<int>('total_storage_bytes'),
    );
  }

  /// Counts and cover photo for every conference card on My conferences,
  /// keyed by conference ID (FR-UI-10, ADR-052) [P1-39].
  ///
  /// The cover is the first photo taken, so it does not change with every
  /// new shot. Photos in private activities are never used as a cover
  /// (FR-PRI-01); they still count.
  Future<Map<String, ConferenceCardInfo>> cardInfo() async =>
      _cardInfoRows(await _cardInfoQuery().get());

  Selectable<QueryRow> _cardInfoQuery() => _db.customSelect(
    'SELECT c.id AS id, '
    '(SELECT COUNT(*) FROM activities a WHERE a.conference_id = c.id) '
    '  AS activity_count, '
    '(SELECT COUNT(*) FROM photos p '
    '  JOIN activities a ON a.id = p.activity_id '
    '  WHERE a.conference_id = c.id) AS photo_count, '
    '(SELECT COALESCE(p.thumbnail_path, p.file_path) FROM photos p '
    '  JOIN activities a ON a.id = p.activity_id '
    '  WHERE a.conference_id = c.id AND a.is_private = 0 '
    '  ORDER BY p.taken_utc ASC, p.id ASC LIMIT 1) AS cover_path '
    'FROM conferences c',
    readsFrom: {_db.conferences, _db.activities, _db.photos},
  );

  Map<String, ConferenceCardInfo> _cardInfoRows(List<QueryRow> rows) => {
    for (final row in rows)
      row.read<String>('id'): ConferenceCardInfo(
        activityCount: row.read<int>('activity_count'),
        photoCount: row.read<int>('photo_count'),
        coverPhotoPath: row.readNullable<String>('cover_path'),
      ),
  };

  /// Deletes the conference and, by cascade, its goals, activities, media
  /// rows and export jobs. Files on disk are not touched here.
  Future<void> delete(String id) =>
      (_db.delete(_db.conferences)..where((c) => c.id.equals(id))).go();

  /// Deletes the conference only if its activities are exactly [sessionIds],
  /// checked and deleted in one transaction, so no activity added meanwhile
  /// (a shortcut starting a recording, say) is removed without its text
  /// being cleaned first [P1-61]. Returns false and deletes nothing if the
  /// activities differ.
  Future<bool> deleteIfSessions(String id, Set<String> sessionIds) =>
      _db.transaction(() async {
        final rows = await (_db.select(
          _db.activities,
        )..where((a) => a.conferenceId.equals(id))).get();
        final now = {for (final a in rows) a.id};
        if (now.length != sessionIds.length || !now.containsAll(sessionIds)) {
          return false;
        }
        await delete(id);
        return true;
      });

  // Goals (FR-CONF-04).

  /// Adds a goal at the end. [priority] 1 to 3 marks a priority goal.
  Future<Goal> addGoal(String conferenceId, String text, {int? priority}) =>
      _db.transaction(() async {
        if (priority != null && (priority < 1 || priority > 3)) {
          throw RangeError.range(priority, 1, 3, 'priority');
        }
        final maxOrder = _db.goals.sortOrder.max();
        final last =
            await (_db.selectOnly(_db.goals)
                  ..addColumns([maxOrder])
                  ..where(_db.goals.conferenceId.equals(conferenceId)))
                .map((r) => r.read(maxOrder))
                .getSingle();
        final now = _clock();
        final id = _newId();
        await _db
            .into(_db.goals)
            .insert(
              GoalsCompanion.insert(
                id: id,
                conferenceId: conferenceId,
                goalText: text.trim(),
                priority: Value(priority),
                sortOrder: (last ?? -1) + 1,
                createdAt: now,
                updatedAt: now,
              ),
            );
        return (_db.select(
          _db.goals,
        )..where((g) => g.id.equals(id))).getSingle();
      });

  /// Goals in display order: priority goals first, then extras.
  Future<List<Goal>> goalsFor(String conferenceId) =>
      (_db.select(_db.goals)
            ..where((g) => g.conferenceId.equals(conferenceId))
            ..orderBy([
              (g) =>
                  OrderingTerm(expression: g.priority, nulls: NullsOrder.last),
              (g) => OrderingTerm.asc(g.sortOrder),
            ]))
          .get();

  Future<void> updateGoal(String id, {String? text, Value<int?>? priority}) =>
      (_db.update(_db.goals)..where((g) => g.id.equals(id))).write(
        GoalsCompanion(
          goalText: text == null ? const Value.absent() : Value(text.trim()),
          priority: priority ?? const Value.absent(),
          updatedAt: Value(_clock()),
        ),
      );

  /// Removing a goal leaves no row, so it marks the conference changed
  /// (the Storage Manager checks it against the last export, ADR-047).
  Future<void> deleteGoal(String id) => _db.transaction(() async {
    final goal = await (_db.select(
      _db.goals,
    )..where((g) => g.id.equals(id))).getSingleOrNull();
    await (_db.delete(_db.goals)..where((g) => g.id.equals(id))).go();
    if (goal != null) {
      await (_db.update(_db.conferences)
            ..where((c) => c.id.equals(goal.conferenceId)))
          .write(ConferencesCompanion(updatedAt: Value(_clock())));
    }
  });
}
