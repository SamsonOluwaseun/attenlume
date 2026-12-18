import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/theme/tokens.dart';
import '../../data/repositories/repository_providers.dart';
import '../../domain/models/conference.dart';
import '../../domain/services/recording_state.dart';
import '../capture/recording_providers.dart';
import '../storage_manager/storage_manager_providers.dart';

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

/// Confirmation dialog showing what will be removed when deleting a conference
/// (FR-CONF-08, PRODUCT_SPEC 4.3).
class ConferenceDeleteDialog extends ConsumerStatefulWidget {
  const ConferenceDeleteDialog({super.key, required this.conference});

  final Conference conference;

  static Future<bool> show(
    BuildContext context, {
    required Conference conference,
  }) async {
    final result = await showDialog<bool>(
      context: context,
      builder: (context) => ConferenceDeleteDialog(conference: conference),
    );
    return result ?? false;
  }

  @override
  ConsumerState<ConferenceDeleteDialog> createState() =>
      _ConferenceDeleteDialogState();
}

class _ConferenceDeleteDialogState
    extends ConsumerState<ConferenceDeleteDialog> {
  late Future<ConferenceDeletionSummary> _summary;

  /// True once Delete is pressed: the conference is being deleted, so the
  /// dialog cannot be cancelled or dismissed until it finishes [P1-61].
  bool _deleting = false;

  /// Shown when the database deletion failed; nothing was removed, so the
  /// user can try again or cancel.
  String? _error;

  Conference get conference => widget.conference;

  @override
  void initState() {
    super.initState();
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

  Future<void> _delete() async {
    final deletions = ref.read(conferenceDeletionsProvider)..begin();
    try {
      await _deleteNow();
    } finally {
      deletions.end();
    }
  }

  Future<void> _deleteNow() async {
    setState(() {
      _deleting = true;
      _error = null;
    });
    final repo = ref.read(conferenceRepositoryProvider);
    final activities = ref.read(activityRepositoryProvider);
    final cleanup = ref.read(activityTextCleanupProvider);
    final recorder = ref.read(recordingServiceProvider);
    final navigator = Navigator.of(context);
    final route = ModalRoute.of(context)!;
    // Text first, records last (ADR-086) [P1-61]: if anything stops part
    // way (an error, or the app closing), the conference is still listed and
    // can be deleted again, so no text is left that nothing points to.
    bool recordingIn(Set<String> ids) {
      final status = recorder.status;
      return ids.contains(status.activityId) &&
          status.state != RecordingState.idle &&
          status.state != RecordingState.saved;
    }

    const recordingMessage =
        'A recording in this conference is still running. Stop it, then '
        'delete the conference.';
    final touched = <String>{};
    var textRemoved = 0;
    var changed = false;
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
      } else {
        touched.addAll(ids);
        final failed = await cleanup.remove(ids.toList());
        textRemoved = ids.length - failed.length;
        if (failed.isNotEmpty) {
          error =
              'Transcripts or AI summaries of ${_activities(failed.length)} '
              'could not all be removed, so the conference was not deleted. '
              'Some of their text may already be gone'
              '${textRemoved == 0 ? '' : ', and the text of the other ${_activities(textRemoved)} was removed'}. '
              'Try again, or cancel.';
        } else if (recordingIn(ids)) {
          // A recording may have started on one of these sessions while the
          // text was removed; check again just before the records go.
          error = recordingMessage;
        } else if (!await repo.deleteIfSessions(conference.id, ids)) {
          // An activity was added meanwhile (a shortcut); it is not deleted
          // unseen.
          changed = true;
        }
      }
    } on Object {
      error = 'The conference could not be deleted.';
    }
    if (changed) {
      error =
          'Activities were added to this conference while this was open, so '
          'it was not deleted. Check the counts, then press Delete again.';
      if (mounted) setState(_load);
    }
    if (error != null) {
      // ADR-086: the text goes before the records, so some may already be
      // gone; say so rather than imply nothing changed.
      if (textRemoved > 0 && !error.contains('may already be gone')) {
        error =
            '$error The transcripts and AI summaries of '
            '${_activities(textRemoved)} were already removed.';
      }
      if (!error.contains('Try again') && !error.contains('Delete again')) {
        error = '$error Try again, or cancel.';
      }
      try {
        await cleanup.allowSaves(touched.toList());
      } on Object {
        // Saves stay refused until the app restarts; nothing is lost.
      }
      if (mounted) {
        setState(() {
          _deleting = false;
          _error = error;
        });
      }
      return;
    }
    if (mounted) _close(navigator, route);
  }

  static bool _same(Set<String> a, Set<String> b) =>
      a.length == b.length && a.containsAll(b);

  static String _activities(int n) => n == 1 ? '1 activity' : '$n activities';

  /// Closes this dialog with "deleted", even if another screen (a shortcut
  /// opening the recorder, say) came on top while it worked [P1-61].
  void _close(NavigatorState navigator, Route<Object?> route) {
    if (route.isCurrent) {
      navigator.pop(true);
    } else if (route.isActive) {
      navigator.removeRoute(route, true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return FutureBuilder<ConferenceDeletionSummary>(
      future: _summary,
      builder: (context, snapshot) {
        final summary = snapshot.data;
        final audioMb = summary == null
            ? 0.0
            : (summary.audioBytes / (1024 * 1024));
        final photoMb = summary == null
            ? 0.0
            : (summary.photoBytes / (1024 * 1024));

        return PopScope(
          canPop: !_deleting,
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
            content: snapshot.connectionState == ConnectionState.waiting
                ? const SizedBox(
                    height: 100,
                    child: Center(child: CircularProgressIndicator()),
                  )
                : summary == null
                // Without the counts nothing is confirmed, so Delete stays
                // off [P1-61].
                ? Text(
                    'What this conference holds could not be read, so it '
                    'cannot be deleted now. Cancel and try again.',
                    key: const Key('conference-delete-load-error'),
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: theme.colorScheme.error,
                    ),
                  )
                : Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'This will permanently delete this conference and its records from the database:',
                        style: theme.textTheme.bodyMedium,
                      ),
                      const SizedBox(height: TokenSpace.space3),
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
                        'Transcripts and AI summaries of these activities are '
                        'deleted too.',
                        key: const Key('conference-delete-text-note'),
                        style: theme.textTheme.bodyMedium,
                      ),
                      const SizedBox(height: TokenSpace.space2),
                      Text(
                        'This action cannot be undone. Source recordings and photos on disk are not removed automatically.',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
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
                onPressed: _deleting
                    ? null
                    : () => Navigator.of(context).pop(false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: theme.colorScheme.error,
                  foregroundColor: theme.colorScheme.onError,
                ),
                onPressed:
                    snapshot.connectionState == ConnectionState.waiting ||
                        summary == null ||
                        _deleting
                    ? null
                    : _delete,
                child: const Text('Delete conference'),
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
