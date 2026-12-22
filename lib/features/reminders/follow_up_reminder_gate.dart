import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/repositories/repository_providers.dart';
import '../../domain/services/crash_recovery_service.dart';
import '../../domain/services/follow_up_reminder.dart';
import '../capture/recording_providers.dart';
import '../conferences/conference_home_screen.dart';
import '../shortcuts/shortcut_providers.dart';
import 'follow_up_reminder_providers.dart';

/// Reschedules future, not-done follow-up reminders on app start and when the
/// app resumes with notification permission granted, and routes tapped
/// reminder notifications to the conversation's conference home screen and
/// detail sheet (P3-05, FR-ACT-08).
class FollowUpReminderGate extends ConsumerStatefulWidget {
  const FollowUpReminderGate({super.key, required this.child});

  final Widget child;

  @override
  ConsumerState<FollowUpReminderGate> createState() =>
      _FollowUpReminderGateState();
}

class _FollowUpReminderGateState extends ConsumerState<FollowUpReminderGate>
    with WidgetsBindingObserver {
  StreamSubscription<FollowUpNotificationTap>? _subscription;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final scheduler = ref.read(followUpReminderSchedulerProvider);
    _subscription = scheduler.taps.listen(_handleTap);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_startup());
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      ref.invalidate(followUpTimezoneProvider);
      unawaited(_onResumed());
    }
  }

  Future<void> _onResumed() async {
    if (!mounted) return;
    try {
      final permitted = await ref.refresh(
        followUpNotificationPermissionProvider.future,
      );
      if (permitted != true || !mounted) return;
      await ref
          .read(followUpReminderCoordinatorProvider)
          .rescheduleAllPending();
    } on Object {
      // Never interrupt app resume if permission check or rescheduling fails.
    }
  }

  Future<void> _startup() async {
    if (!mounted) return;
    try {
      await ref
          .read(followUpReminderCoordinatorProvider)
          .rescheduleAllPending();
    } on Object {
      // Never block app launch if notification rescheduling fails.
    }
    if (!mounted) return;
    final initial = await ref
        .read(followUpReminderSchedulerProvider)
        .takeInitialTap();
    if (initial != null && mounted) {
      await _handleTap(initial);
    }
  }

  Future<void> _handleTap(FollowUpNotificationTap tap) async {
    await _recoveryDealtWith();
    if (!mounted) return;
    final activity = await ref
        .read(activityRepositoryProvider)
        .get(tap.activityId);
    if (activity == null || !mounted) return;
    final navigator = ref.read(appNavigatorKeyProvider).currentState;
    if (navigator == null) return;
    await navigator.push(
      MaterialPageRoute<void>(
        builder: (_) => ConferenceHomeScreen(
          conferenceId: activity.conferenceId,
          initialActivityId: activity.id,
        ),
      ),
    );
  }

  Future<void> _recoveryDealtWith() async {
    RecoveryReport report;
    try {
      report = await ref.read(crashRecoveryReportProvider.future);
    } on Object {
      return;
    }
    if (!report.needsPrompt || !mounted) return;
    await ref.read(recoverySettlementProvider).settled;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _subscription?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
