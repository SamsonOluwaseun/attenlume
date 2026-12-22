import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/theme/tokens.dart';
import '../../data/filesystem/media_paths.dart';
import '../../data/repositories/media_asset_repository.dart';
import '../../data/repositories/repository_providers.dart';
import '../../domain/models/conference.dart';
import '../../domain/services/recording_state.dart';
import '../capture/recording_providers.dart';
import '../export/export_providers.dart';
import '../reminders/follow_up_reminder_providers.dart';

/// Whether a conference delete is running [P1-61]. Shortcuts that start a
/// recording wait for it, so none starts on a session being deleted.
class ConferenceDeletions {
  int _running = 0;
  Completer<void>? _idle;

  bool get running => _running > 0;

  /// Completes when no delete is running.
  Future<void> get idle => _idle?.future ?? Future<void>.value();

  void begin() {
    if (_running++ == 0) _idle = Completer<void>();
  }

  void end() {
    if (--_running == 0) {
      _idle?.complete();
      _idle = null;
    }
  }
}

/// What the delete found under the recorder's lock [P1-63].
enum _LastCheck { recording, deleted, changed }

final conferenceDeletionsProvider = Provider<ConferenceDeletions>(
  (ref) => ConferenceDeletions(),
);

/// Leaves a screen of a conference that no longer exists [P1-61]. When the
/// screen is on top it pops back (to the first screen with [toFirst]). When
/// another screen came on top meanwhile (a shortcut opening the recorder,
/// say), only this screen is removed and the newer one stays open.
void leaveDeletedConference(BuildContext context, {bool toFirst = false}) {
  final navigator = Navigator.of(context);
  final own = ModalRoute.of(context);
  if (own == null || own.isCurrent) {
    if (toFirst) {
      navigator.popUntil((route) => route.isFirst);
    } else {
      navigator.pop();
    }
  } else if (own.isActive && !own.isFirst) {
    navigator.removeRoute(own);
  }
}

/// What the user did in [ConferenceDeleteDialog] [P1-64].
enum ConferenceDeleteOutcome { cancelled, archived, deleted }

enum _Choice { archive, everything }

/// Asks what to do with a conference the user wants to delete, with a
/// summary of what it holds (FR-CONF-08, PRODUCT_SPEC 4.3): archive it on
/// this device (everything kept) or delete everything, recordings and
/// photos included (ADR-087) [P1-64]. Nothing is pre-selected.
class ConferenceDeleteDialog extends ConsumerStatefulWidget {
  const ConferenceDeleteDialog({super.key, required this.conference});

  final Conference conference;

  static Future<ConferenceDeleteOutcome> show(
    BuildContext context, {
    required Conference conference,
  }) async {
    final result = await showDialog<ConferenceDeleteOutcome>(
      context: context,
      builder: (context) => ConferenceDeleteDialog(conference: conference),
    );
    return result ?? ConferenceDeleteOutcome.cancelled;
  }

  @override
  ConsumerState<ConferenceDeleteDialog> createState() =>
      _ConferenceDeleteDialogState();
}

class _ConferenceDeleteDialogState
    extends ConsumerState<ConferenceDeleteDialog> {
  late Future<ConferenceDeletionSummary> _summary;

  /// Null until the user picks; an archived conference can only be deleted.
  _Choice? _choice;

  /// True while archiving or deleting: the dialog cannot be cancelled or
  /// dismissed until it finishes [P1-61].
  bool _working = false;

  /// Why the last attempt did not go ahead; the user can try again or
  /// cancel.
  String? _error;

  Conference get conference => widget.conference;

  @override
  void initState() {
    super.initState();
    if (conference.isArchived) _choice = _Choice.everything;
    _load();
  }

  /// The counts shown and the activities they describe, read together.
  /// Delete goes ahead only if the conference still has exactly these
  /// activities, so nothing the user did not see is deleted [P1-61].
  void _load() {
    _summary = ref
        .read(conferenceRepositoryProvider)
        .deletionSummary(conference.id);
  }

  static const _archiveTile = RadioListTile<_Choice>(
    key: Key('conference-delete-choice-archive'),
    value: _Choice.archive,
    contentPadding: EdgeInsets.zero,
    title: Text('Archive it on this device'),
    subtitle: Text(
      'Hidden from your conferences. Recordings, photos, transcripts and AI '
      'summaries stay on this device. Restore or delete it later from '
      'Archived.',
    ),
  );

  Future<void> _go() async {
    if (_choice == _Choice.archive) return _archive();
    final deletions = ref.read(conferenceDeletionsProvider)..begin();
    try {
      await _deleteEverything();
    } finally {
      deletions.end();
    }
  }

  Future<void> _archive() async {
    setState(() {
      _working = true;
      _error = null;
    });
    final navigator = Navigator.of(context);
    final route = ModalRoute.of(context)!;
    try {
      await ref.read(conferenceRepositoryProvider).archive(conference.id);
      try {
        await ref
            .read(followUpReminderCoordinatorProvider)
            .onConferenceArchived(conference.id);
      } on Object {
        // Never fail archiving if cancelling notifications throws.
      }
    } on Object {
      if (mounted) {
        setState(() {
          _working = false;
          _error =
              'The conference could not be archived. Try again, or cancel.';
        });
      }
      return;
    }
    if (mounted) _close(navigator, route, ConferenceDeleteOutcome.archived);
  }

  /// Stages the conference's files, deletes its records, then removes the
  /// staged files; anything that stops it before the records go puts the
  /// files back (ADR-087) [P1-64].
  Future<void> _deleteEverything() async {
    setState(() {
      _working = true;
      _error = null;
    });
    final repo = ref.read(conferenceRepositoryProvider);
    final activities = ref.read(activityRepositoryProvider);
    final media = ref.read(mediaAssetRepositoryProvider);
    final area = ref.read(deletingAreaProvider);
    final recorder = ref.read(recordingServiceProvider);
    final exports = ref.read(exportServiceProvider);
    final navigator = Navigator.of(context);
    final route = ModalRoute.of(context)!;
    bool recordingIn(Set<String> ids) {
      final status = recorder.status;
      return ids.contains(status.activityId) &&
          status.state != RecordingState.idle &&
          status.state != RecordingState.saved;
    }

    const recordingMessage =
        'A recording in this conference is still running. Stop it, then '
        'delete the conference.';
    var changed = false;
    var deleted = false;
    var left = 0;
    String? error;
    try {
      final confirmed = (await _summary).activityIds;
      final ids = {
        for (final s in await activities.listForConference(conference.id)) s.id,
      };
      if (!_same(ids, confirmed)) {
        changed = true;
      } else if (recordingIn(ids)) {
        error = recordingMessage;
      } else if (exports.isRunning) {
        error =
            'An export is being written. Wait for it to finish, then '
            'delete the conference.';
      } else if (await _sharedElsewhere(media, ids)) {
        error =
            'Some recordings or photos of this conference are also used by '
            'another conference, so nothing was deleted.';
      } else {
        // Moves everything aside; on failure it puts it all back itself.
        var staged = false;
        try {
          await area.stage(conference.id, ids.toList());
          staged = true;
        } on Object {
          error =
              'Some files could not be moved for deleting (one may be open), '
              'so nothing was deleted.';
        }
        if (staged) {
          try {
            // The last check and the records' removal hold the recorder's
            // lock, the one every start, resume and switch takes, so no
            // start runs between them: a start that came first is seen
            // here, and one that waited finds its session gone and is
            // refused [P1-63].
            final outcome = await recorder.runWithCommitLock(() async {
              // A recording may have started on one of these sessions
              // while the files moved.
              if (recordingIn(ids)) return _LastCheck.recording;
              return await repo.deleteIfSessions(conference.id, ids)
                  ? _LastCheck.deleted
                  // An activity was added meanwhile (a shortcut); it is
                  // not deleted unseen.
                  : _LastCheck.changed;
            });
            switch (outcome) {
              case _LastCheck.recording:
                error = recordingMessage;
              case _LastCheck.deleted:
                deleted = true;
              case _LastCheck.changed:
                changed = true;
            }
          } on Object {
            error =
                'The conference could not be deleted, so nothing was removed.';
          }
          if (deleted) {
            // The records are gone; staged files left now are removed at
            // the next start.
            await area.remove(conference.id);
            try {
              await ref
                  .read(followUpReminderCoordinatorProvider)
                  .onConferenceDeleted(ids);
            } on Object {
              // Never fail closing the dialog after the records are gone.
            }
          } else {
            try {
              left = await area.restore(conference.id, ids);
            } on Object {
              left = -1;
            }
          }
        }
      }
    } on Object {
      error = 'The conference could not be deleted, so nothing was removed.';
    }
    if (deleted) {
      if (mounted) _close(navigator, route, ConferenceDeleteOutcome.deleted);
      return;
    }
    if (changed) {
      error =
          'Activities were added to this conference while this was open, so '
          'nothing was deleted. Check the counts, then press Delete again.';
      if (mounted) setState(_load);
    }
    error ??= 'The conference could not be deleted, so nothing was removed.';
    if (left < 0) {
      error =
          '$error Some of its files could not be put back yet; the app '
          'tries again when it next starts.';
    } else if (left > 0) {
      // Their places hold newer files of the same name, so they stay aside
      // and go if the conference is deleted later.
      error =
          '$error Some of its files could not be put back because newer '
          'files have the same names; they are kept aside.';
    }
    if (!error.contains('Delete again')) error = '$error Try again, or cancel.';
    if (mounted) {
      setState(() {
        _working = false;
        _error = error;
      });
    }
  }

  /// True when another conference's records name a file in this
  /// conference's media folder; moving the folder would take it away.
  Future<bool> _sharedElsewhere(
    MediaAssetRepository media,
    Set<String> ids,
  ) async {
    final prefix = '${MediaPaths.conferenceFolder(conference.id)}/';
    final named = await media.namedFilePaths(excludingActivities: ids);
    return named.any((path) => path.startsWith(prefix));
  }

  static bool _same(Set<String> a, Set<String> b) =>
      a.length == b.length && a.containsAll(b);

  /// Closes this dialog with [outcome], even if another screen (a shortcut
  /// opening the recorder, say) came on top while it worked [P1-61].
  void _close(
    NavigatorState navigator,
    Route<Object?> route,
    ConferenceDeleteOutcome outcome,
  ) {
    if (route.isCurrent) {
      navigator.pop(outcome);
    } else if (route.isActive) {
      navigator.removeRoute(route, outcome);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return FutureBuilder<ConferenceDeletionSummary>(
      future: _summary,
      builder: (context, snapshot) {
        final summary = snapshot.data;
        final loading = snapshot.connectionState == ConnectionState.waiting;
        final audioMb = summary == null
            ? 0.0
            : (summary.audioBytes / (1024 * 1024));
        final photoMb = summary == null
            ? 0.0
            : (summary.photoBytes / (1024 * 1024));
        final everything = _choice == _Choice.everything;

        return PopScope(
          canPop: !_working,
          child: AlertDialog(
            scrollable: true,
            shape: const RoundedRectangleBorder(
              borderRadius: BorderRadius.all(
                Radius.circular(TokenRadius.radiusMd),
              ),
            ),
            title: Text(
              'Delete ${conference.name}?',
              style: theme.textTheme.titleLarge,
            ),
            content: loading
                ? const SizedBox(
                    height: 100,
                    child: Center(child: CircularProgressIndicator()),
                  )
                : summary == null
                // Without the counts nothing is confirmed, so deleting
                // stays off [P1-61]; archiving needs none [P1-64].
                ? Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'What this conference holds could not be read, so it '
                        'cannot be deleted now. Cancel and try again'
                        '${conference.isArchived ? '.' : ', or archive it.'}',
                        key: const Key('conference-delete-load-error'),
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: theme.colorScheme.error,
                        ),
                      ),
                      if (!conference.isArchived) ...[
                        const SizedBox(height: TokenSpace.space2),
                        AbsorbPointer(
                          absorbing: _working,
                          child: RadioGroup<_Choice>(
                            groupValue: _choice,
                            onChanged: (value) => setState(() {
                              _choice = value;
                              _error = null;
                            }),
                            child: _archiveTile,
                          ),
                        ),
                      ],
                      if (_error != null) ...[
                        const SizedBox(height: TokenSpace.space2),
                        Text(
                          _error!,
                          key: const Key('conference-delete-error'),
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: theme.colorScheme.error,
                          ),
                        ),
                      ],
                    ],
                  )
                : Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'This conference holds:',
                        style: theme.textTheme.bodyMedium,
                      ),
                      const SizedBox(height: TokenSpace.space2),
                      _itemRow(context, 'Activities', '${summary.activities}'),
                      _itemRow(
                        context,
                        'Recording segments',
                        '${summary.segments} (${audioMb.toStringAsFixed(1)} MB)',
                      ),
                      _itemRow(
                        context,
                        'Photos',
                        '${summary.photos} (${photoMb.toStringAsFixed(1)} MB)',
                      ),
                      _itemRow(context, 'Bookmarks', '${summary.bookmarks}'),
                      const SizedBox(height: TokenSpace.space3),
                      Text(
                        conference.isArchived
                            ? 'It is already archived. Deleting removes '
                                  'everything below from this device.'
                            : 'What should happen to it?',
                        style: theme.textTheme.titleSmall,
                      ),
                      const SizedBox(height: TokenSpace.space2),
                      AbsorbPointer(
                        absorbing: _working,
                        child: RadioGroup<_Choice>(
                          groupValue: _choice,
                          onChanged: (value) => setState(() {
                            _choice = value;
                            _error = null;
                          }),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (!conference.isArchived) _archiveTile,
                              RadioListTile<_Choice>(
                                key: const Key(
                                  'conference-delete-choice-everything',
                                ),
                                value: _Choice.everything,
                                contentPadding: EdgeInsets.zero,
                                title: const Text('Delete everything'),
                                subtitle: Text(
                                  'Removes the conference, its recordings '
                                  '(${audioMb.toStringAsFixed(1)} MB), photos '
                                  '(${photoMb.toStringAsFixed(1)} MB), '
                                  'transcripts and AI summaries from this '
                                  'device.',
                                  key: const Key('conference-delete-text-note'),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      if (everything) ...[
                        const SizedBox(height: TokenSpace.space2),
                        Text(
                          'This cannot be undone. Export the conference first '
                          'if you want a copy. Exports you already saved '
                          'elsewhere are not touched.',
                          key: const Key('conference-delete-warning'),
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.error,
                          ),
                        ),
                      ],
                      if (_error != null) ...[
                        const SizedBox(height: TokenSpace.space2),
                        Text(
                          _error!,
                          key: const Key('conference-delete-error'),
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: theme.colorScheme.error,
                          ),
                        ),
                      ],
                    ],
                  ),
            actions: [
              TextButton(
                onPressed: _working
                    ? null
                    : () =>
                          Navigator.of(context)
                              .pop(ConferenceDeleteOutcome.cancelled),
                child: const Text('Cancel'),
              ),
              FilledButton(
                key: const Key('conference-delete-confirm'),
                style: everything
                    ? FilledButton.styleFrom(
                        backgroundColor: theme.colorScheme.error,
                        foregroundColor: theme.colorScheme.onError,
                      )
                    : null,
                // Archiving needs no counts; deleting does [P1-64].
                onPressed:
                    loading ||
                        _working ||
                        _choice == null ||
                        (everything && summary == null)
                    ? null
                    : _go,
                child: Text(switch (_choice) {
                  _Choice.archive => 'Archive conference',
                  _Choice.everything => 'Delete everything',
                  null => 'Choose an option',
                }),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _itemRow(BuildContext context, String label, String value) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(label, style: theme.textTheme.bodyMedium),
          Text(
            value,
            style: theme.textTheme.bodyMedium?.copyWith(
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }
}
