import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/theme/tokens.dart';
import '../../data/repositories/repository_providers.dart';
import '../../domain/models/conference.dart';
import '../storage_manager/storage_manager_providers.dart';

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
  late final Future<ConferenceDeletionSummary> _summary;

  /// True once Delete is pressed: the conference is being deleted, so the
  /// dialog cannot be cancelled or dismissed until it finishes [P1-61].
  bool _deleting = false;

  /// Shown when the database deletion failed; nothing was removed, so the
  /// user can try again or cancel.
  String? _error;

  /// Activities whose transcripts or summaries could not be removed after the
  /// conference itself was deleted. Non-null once that happened: the dialog
  /// then offers only Close.
  int? _textLeftBehind;

  Conference get conference => widget.conference;

  @override
  void initState() {
    super.initState();
    _summary = ref
        .read(conferenceRepositoryProvider)
        .deletionSummary(conference.id);
  }

  Future<void> _delete() async {
    setState(() {
      _deleting = true;
      _error = null;
    });
    final repo = ref.read(conferenceRepositoryProvider);
    final activities = ref.read(activityRepositoryProvider);
    final cleanup = ref.read(activityTextCleanupProvider);
    final navigator = Navigator.of(context);
    final route = ModalRoute.of(context)!;
    final List<String> sessionIds;
    try {
      final sessions = await activities.listForConference(conference.id);
      sessionIds = [for (final s in sessions) s.id];
      await repo.delete(conference.id);
    } on Object {
      if (mounted) {
        setState(() {
          _deleting = false;
          _error = 'The conference could not be deleted. Try again, or cancel.';
        });
      }
      return;
    }
    // The sessions' transcripts and summaries go with them [P1-61]; a
    // failure here never undoes the deletion, but the user is told.
    var failed = 0;
    for (final id in sessionIds) {
      try {
        await cleanup(id);
      } on Object {
        failed++;
      }
    }
    if (!mounted) return;
    if (failed == 0) {
      _close(navigator, route);
      return;
    }
    setState(() {
      _deleting = false;
      _textLeftBehind = failed;
    });
  }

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
          // After the conference is deleted, every way out (Back, a tap
          // outside) must report the deletion, like Close [P1-61].
          canPop: !_deleting && _textLeftBehind == null,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop && _textLeftBehind != null) {
              Navigator.of(context).pop(true);
            }
          },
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
            content: _textLeftBehind != null
                ? Text(
                    'The conference was deleted, but the transcripts or AI '
                    'summaries of ${_textLeftBehind == 1 ? '1 activity' : '$_textLeftBehind activities'} '
                    'could not be removed and may remain on this device.',
                    key: const Key('conference-delete-incomplete'),
                    style: theme.textTheme.bodyMedium,
                  )
                : snapshot.connectionState == ConnectionState.waiting
                ? const SizedBox(
                    height: 100,
                    child: Center(child: CircularProgressIndicator()),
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
                      _itemRow(
                        context,
                        'Activities',
                        '${summary?.activities ?? 0}',
                      ),
                      _itemRow(
                        context,
                        'Recording segments',
                        '${summary?.segments ?? 0} (${audioMb.toStringAsFixed(1)} MB)',
                      ),
                      _itemRow(
                        context,
                        'Photos',
                        '${summary?.photos ?? 0} (${photoMb.toStringAsFixed(1)} MB)',
                      ),
                      _itemRow(
                        context,
                        'Bookmarks',
                        '${summary?.bookmarks ?? 0}',
                      ),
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
            actions: _textLeftBehind != null
                ? [
                    FilledButton(
                      onPressed: () => _close(
                        Navigator.of(context),
                        ModalRoute.of(context)!,
                      ),
                      child: const Text('Close'),
                    ),
                  ]
                : [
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
