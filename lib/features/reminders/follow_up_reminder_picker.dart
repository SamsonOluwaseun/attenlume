import 'package:flutter/material.dart';

import '../../app/theme/tokens.dart';
import '../../domain/services/follow_up_reminder.dart';

/// Shows the "Remind me" bottom sheet with preset local times and a custom
/// date/time picker (P3-05, FR-ACT-08). Returns the chosen UTC instant, or
/// null when dismissed or cancelled.
Future<DateTime?> showFollowUpReminderPicker(
  BuildContext context, {
  required DateTime nowUtc,
  required String timezone,
  DateTime? currentReminderUtc,
}) {
  return showModalBottomSheet<DateTime>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Theme.of(context).colorScheme.surface,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(
        top: Radius.circular(TokenRadius.radiusLg),
      ),
    ),
    builder: (context) => _FollowUpReminderPickerSheet(
      nowUtc: nowUtc,
      timezone: timezone,
      currentReminderUtc: currentReminderUtc,
    ),
  );
}

class _FollowUpReminderPickerSheet extends StatefulWidget {
  const _FollowUpReminderPickerSheet({
    required this.nowUtc,
    required this.timezone,
    this.currentReminderUtc,
  });

  final DateTime nowUtc;
  final String timezone;
  final DateTime? currentReminderUtc;

  @override
  State<_FollowUpReminderPickerSheet> createState() =>
      _FollowUpReminderPickerSheetState();
}

class _FollowUpReminderPickerSheetState
    extends State<_FollowUpReminderPickerSheet> {
  String? _errorMessage;

  Future<void> _pickCustom(BuildContext context) async {
    if (_errorMessage != null) {
      setState(() => _errorMessage = null);
    }
    final baseUtc =
        widget.currentReminderUtc ??
        widget.nowUtc.add(const Duration(hours: 1));
    final localBase = utcToLocalDateTime(baseUtc, timezone: widget.timezone);
    final today = utcToLocalDateTime(widget.nowUtc, timezone: widget.timezone);
    final firstDate = DateTime(today.year, today.month, today.day);
    final lastDate = DateTime(today.year + 5, today.month, today.day);
    final initialDate = DateTime(
      localBase.year,
      localBase.month,
      localBase.day,
    );
    final DateTime safeInitialDate;
    if (initialDate.isBefore(firstDate)) {
      safeInitialDate = firstDate;
    } else if (initialDate.isAfter(lastDate)) {
      safeInitialDate = lastDate;
    } else {
      safeInitialDate = initialDate;
    }

    final pickedDate = await showDatePicker(
      context: context,
      initialDate: safeInitialDate,
      firstDate: firstDate,
      lastDate: lastDate,
      currentDate: firstDate,
    );
    if (pickedDate == null || !context.mounted) return;

    final pickedTime = await showTimePicker(
      context: context,
      initialTime: TimeOfDay(hour: localBase.hour, minute: localBase.minute),
    );
    if (pickedTime == null || !context.mounted) return;

    final utc = localDateTimeToUtc(
      year: pickedDate.year,
      month: pickedDate.month,
      day: pickedDate.day,
      hour: pickedTime.hour,
      minute: pickedTime.minute,
      timezone: widget.timezone,
    );

    if (utc == null) {
      setState(() => _errorMessage = followUpNonexistentLocalTimeMessage);
      return;
    }

    if (!utc.isAfter(widget.nowUtc.toUtc())) {
      setState(() => _errorMessage = 'Choose a time in the future.');
      return;
    }

    Navigator.of(context).pop(utc);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final presets = <(FollowUpReminderPreset, Key)>[
      (
        FollowUpReminderPreset.tomorrow9am,
        const Key('reminder-preset-tomorrow'),
      ),
      (
        FollowUpReminderPreset.inThreeDays9am,
        const Key('reminder-preset-three-days'),
      ),
      (
        FollowUpReminderPreset.nextWeekMonday9am,
        const Key('reminder-preset-next-week'),
      ),
    ];

    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(TokenSpace.space4),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Semantics(
              header: true,
              child: Text(
                'Remind me',
                style: theme.textTheme.titleLarge?.copyWith(
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
            const SizedBox(height: TokenSpace.space1),
            Text(
              'Times are in ${widget.timezone}.',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            if (_errorMessage != null) ...[
              const SizedBox(height: TokenSpace.space2),
              Semantics(
                liveRegion: true,
                child: Text(
                  _errorMessage!,
                  key: const Key('reminder-picker-error'),
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.error,
                  ),
                ),
              ),
            ],
            const SizedBox(height: TokenSpace.space3),
            for (final (preset, key) in presets)
              Builder(
                builder: (context) {
                  final targetUtc = computeFollowUpPresetUtc(
                    preset: preset,
                    nowUtc: widget.nowUtc,
                    timezone: widget.timezone,
                  );
                  return ListTile(
                    key: key,
                    minTileHeight: TokenSize.tapMin,
                    leading: const Icon(Icons.notifications_outlined),
                    title: Text(preset.label),
                    subtitle: Text(
                      formatFollowUpReminderTime(
                        targetUtc,
                        nowUtc: widget.nowUtc,
                        timezone: widget.timezone,
                      ),
                    ),
                    onTap: () => Navigator.of(context).pop(targetUtc),
                  );
                },
              ),
            ListTile(
              key: const Key('reminder-preset-custom'),
              minTileHeight: TokenSize.tapMin,
              leading: const Icon(Icons.event_outlined),
              title: const Text('Pick date and time'),
              onTap: () => _pickCustom(context),
            ),
            const SizedBox(height: TokenSpace.space2),
            Align(
              alignment: AlignmentDirectional.centerEnd,
              child: TextButton(
                style: TextButton.styleFrom(
                  minimumSize: const Size(0, TokenSize.tapMin),
                ),
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('Cancel'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
