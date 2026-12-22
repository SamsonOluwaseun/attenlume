import 'package:flutter/material.dart';

import '../../app/theme/tokens.dart';
import '../../domain/services/follow_up_reminder.dart';

/// Reusable inline control for setting, viewing, changing, removing, or
/// completing a follow-up reminder (P3-05, FR-ACT-08).
///
/// Touch targets are at least [TokenSize.tapMin] (48 px) and all controls wrap
/// cleanly at 200% font scale (NFR-09).
class FollowUpReminderControl extends StatelessWidget {
  const FollowUpReminderControl({
    super.key,
    required this.reminderUtc,
    required this.isDone,
    required this.nowUtc,
    required this.timezone,
    this.notificationsOff = false,
    required this.onPickReminder,
    required this.onRemoveReminder,
    required this.onMarkDone,
    required this.onReopen,
  });

  final DateTime? reminderUtc;
  final bool isDone;
  final DateTime nowUtc;
  final String timezone;
  final bool notificationsOff;
  final VoidCallback onPickReminder;
  final VoidCallback onRemoveReminder;
  final VoidCallback onMarkDone;
  final VoidCallback onReopen;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.colorScheme.onSurfaceVariant;

    if (isDone) {
      return Wrap(
        spacing: TokenSpace.space2,
        runSpacing: TokenSpace.space1,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.check_circle_outline_rounded, size: 18, color: muted),
              const SizedBox(width: TokenSpace.space1),
              Text(
                'Follow-up done',
                key: const Key('follow-up-done-label'),
                style: theme.textTheme.bodyMedium?.copyWith(color: muted),
              ),
            ],
          ),
          TextButton(
            key: const Key('follow-up-reopen-button'),
            style: TextButton.styleFrom(
              minimumSize: const Size(0, TokenSize.tapMin),
            ),
            onPressed: onReopen,
            child: const Text('Reopen'),
          ),
        ],
      );
    }

    if (reminderUtc == null) {
      return Wrap(
        spacing: TokenSpace.space2,
        runSpacing: TokenSpace.space2,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          OutlinedButton.icon(
            key: const Key('follow-up-remind-me-button'),
            style: OutlinedButton.styleFrom(
              minimumSize: const Size(0, TokenSize.tapMin),
            ),
            icon: const Icon(Icons.notifications_none_rounded, size: 18),
            label: const Text('Remind me'),
            onPressed: onPickReminder,
          ),
          TextButton.icon(
            key: const Key('follow-up-mark-done-button'),
            style: TextButton.styleFrom(
              minimumSize: const Size(0, TokenSize.tapMin),
            ),
            icon: const Icon(Icons.check_rounded, size: 18),
            label: const Text('Mark done'),
            onPressed: onMarkDone,
          ),
        ],
      );
    }

    final isDue = !reminderUtc!.toUtc().isAfter(nowUtc.toUtc());
    final formatted = formatFollowUpReminderTime(
      reminderUtc!,
      nowUtc: nowUtc,
      timezone: timezone,
    );
    final accent = isDue ? theme.colorScheme.error : theme.colorScheme.primary;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              isDue
                  ? Icons.notifications_active_outlined
                  : Icons.notifications_outlined,
              size: 18,
              color: accent,
            ),
            const SizedBox(width: TokenSpace.space2),
            Expanded(
              child: Text(
                isDue ? 'Due · $formatted' : 'Reminder · $formatted',
                key: const Key('follow-up-reminder-display'),
                style: theme.textTheme.bodyMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                  color: isDue ? theme.colorScheme.error : null,
                ),
              ),
            ),
          ],
        ),
        if (notificationsOff) ...[
          const SizedBox(height: TokenSpace.space2),
          Text(
            'Notifications are off. This reminder is saved and appears in '
            'your Follow-ups list without an alert.',
            key: const Key('follow-up-notifications-off-notice'),
            style: theme.textTheme.bodySmall?.copyWith(color: muted),
          ),
        ],
        const SizedBox(height: TokenSpace.space1),
        Wrap(
          spacing: TokenSpace.space1,
          runSpacing: TokenSpace.space1,
          children: [
            TextButton(
              key: const Key('follow-up-change-reminder-button'),
              style: TextButton.styleFrom(
                minimumSize: const Size(0, TokenSize.tapMin),
              ),
              onPressed: onPickReminder,
              child: const Text('Change'),
            ),
            TextButton(
              key: const Key('follow-up-remove-reminder-button'),
              style: TextButton.styleFrom(
                minimumSize: const Size(0, TokenSize.tapMin),
              ),
              onPressed: onRemoveReminder,
              child: const Text('Remove'),
            ),
            TextButton.icon(
              key: const Key('follow-up-mark-done-button'),
              style: TextButton.styleFrom(
                minimumSize: const Size(0, TokenSize.tapMin),
              ),
              icon: const Icon(Icons.check_rounded, size: 18),
              label: const Text('Mark done'),
              onPressed: onMarkDone,
            ),
          ],
        ),
      ],
    );
  }
}
