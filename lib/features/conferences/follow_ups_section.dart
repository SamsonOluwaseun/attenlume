import 'package:flutter/material.dart';

import '../../app/theme/tokens.dart';
import '../../domain/models/activity.dart';
import '../../domain/services/follow_up_reminder.dart';

/// Conference home section listing pending follow-ups for this conference:
/// due or overdue first, then upcoming, then without a reminder
/// (P3-05, FR-ACT-08).
class FollowUpsSection extends StatelessWidget {
  const FollowUpsSection({
    super.key,
    required this.items,
    required this.nowUtc,
    required this.timezone,
    this.notificationsOff = false,
    required this.onOpen,
    required this.onMarkDone,
  });

  /// Pending follow-ups, already filtered and ordered by [sortPendingFollowUps].
  final List<ActivitySummary> items;
  final DateTime nowUtc;
  final String timezone;
  final bool notificationsOff;
  final ValueChanged<ActivitySummary> onOpen;
  final ValueChanged<ActivitySummary> onMarkDone;

  @override
  Widget build(BuildContext context) {
    if (items.isEmpty) return const SizedBox.shrink();

    final theme = Theme.of(context);
    final muted = theme.colorScheme.onSurfaceVariant;
    final hasAnyReminder = items.any(
      (s) => s.activity.followUpReminderUtc != null,
    );

    return Card(
      key: const Key('follow-ups-section'),
      child: Padding(
        padding: const EdgeInsets.all(TokenSpace.space4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: TokenSpace.space2,
              runSpacing: TokenSpace.space1,
              children: [
                Semantics(
                  header: true,
                  child: Text(
                    'Follow-ups',
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: TokenSpace.space2,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.primaryContainer,
                    borderRadius: const BorderRadius.all(
                      Radius.circular(TokenRadius.radiusPill),
                    ),
                  ),
                  child: Text(
                    '${items.length}',
                    style: theme.textTheme.labelSmall?.copyWith(
                      fontWeight: FontWeight.bold,
                      color: theme.colorScheme.onPrimaryContainer,
                    ),
                  ),
                ),
              ],
            ),
            if (notificationsOff && hasAnyReminder) ...[
              const SizedBox(height: TokenSpace.space2),
              Text(
                'Notifications are off. Your reminders are saved and listed '
                'here without alerts.',
                key: const Key('follow-ups-notifications-off-notice'),
                style: theme.textTheme.bodySmall?.copyWith(color: muted),
              ),
            ],
            const SizedBox(height: TokenSpace.space2),
            for (final (index, summary) in items.indexed) ...[
              if (index > 0) const Divider(height: TokenSpace.space3),
              _FollowUpRow(
                summary: summary,
                nowUtc: nowUtc,
                timezone: timezone,
                onOpen: () => onOpen(summary),
                onMarkDone: () => onMarkDone(summary),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _FollowUpRow extends StatelessWidget {
  const _FollowUpRow({
    required this.summary,
    required this.nowUtc,
    required this.timezone,
    required this.onOpen,
    required this.onMarkDone,
  });

  final ActivitySummary summary;
  final DateTime nowUtc;
  final String timezone;
  final VoidCallback onOpen;
  final VoidCallback onMarkDone;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.colorScheme.onSurfaceVariant;
    final act = summary.activity;
    final contact = act.contactName?.trim() ?? '';
    final heading = contact.isNotEmpty ? contact : act.title;
    final bucket = followUpBucketFor(act, nowUtc);
    final reminder = act.followUpReminderUtc;

    final String statusLabel;
    final Color statusColor;
    switch (bucket) {
      case FollowUpBucket.due:
        statusLabel =
            'Due · ${formatFollowUpReminderTime(reminder!, nowUtc: nowUtc, timezone: timezone)}';
        statusColor = theme.colorScheme.error;
      case FollowUpBucket.upcoming:
        statusLabel = formatFollowUpReminderTime(
          reminder!,
          nowUtc: nowUtc,
          timezone: timezone,
        );
        statusColor = muted;
      case FollowUpBucket.noReminder:
        statusLabel = 'No reminder set';
        statusColor = muted;
    }

    return Column(
      key: Key('follow-up-item-${act.id}'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkWell(
          borderRadius: const BorderRadius.all(
            Radius.circular(TokenRadius.radiusSm),
          ),
          onTap: onOpen,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: TokenSize.tapMin),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                vertical: TokenSpace.space1,
                horizontal: TokenSpace.space1,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    heading,
                    style: theme.textTheme.bodyLarge?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    (act.followUpText ?? '').trim(),
                    style: theme.textTheme.bodyMedium,
                  ),
                  const SizedBox(height: 2),
                  Text(
                    statusLabel,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: statusColor,
                      fontWeight: bucket == FollowUpBucket.due
                          ? FontWeight.w600
                          : FontWeight.w400,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        Align(
          alignment: AlignmentDirectional.centerEnd,
          child: TextButton.icon(
            key: Key('follow-up-list-done-${act.id}'),
            style: TextButton.styleFrom(
              minimumSize: const Size(TokenSize.tapMin, TokenSize.tapMin),
            ),
            icon: const Icon(Icons.check_rounded, size: 18),
            label: const Text('Mark done'),
            onPressed: onMarkDone,
          ),
        ),
      ],
    );
  }
}
