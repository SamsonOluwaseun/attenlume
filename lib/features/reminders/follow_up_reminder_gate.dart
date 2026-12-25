import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/repositories/repository_providers.dart';
import '../../domain/models/activity.dart';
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

  /// Window within which an identical notification tap (same activity and
  /// conference payload) is ignored to prevent duplicate navigation at startup.
  static const Duration duplicateTapWindow = Duration(seconds: 3);

  final Widget child;

  @override
  ConsumerState<FollowUpReminderGate> createState() =>
      _FollowUpReminderGateState();
}

class _FollowUpReminderGateState extends ConsumerState<FollowUpReminderGate>
    with WidgetsBindingObserver {
  StreamSubscription<FollowUpNotificationTap>? _subscription;
  final Map<FollowUpNotificationTap, DateTime> _recentHandledTaps =
      <FollowUpNotificationTap, DateTime>{};
  final Set<FollowUpNotificationTap> _pendingNavigationTaps =
      <FollowUpNotificationTap>{};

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
    FollowUpNotificationTap? initial;
    try {
      initial = await ref
          .read(followUpReminderSchedulerProvider)
          .takeInitialTap();
    } on Object {
      // Never block app launch if reading the launch notification fails.
    }
    if (!mounted) return;
    if (initial != null) {
      unawaited(_handleTap(initial));
    }
    try {
      await ref
          .read(followUpReminderCoordinatorProvider)
          .rescheduleAllPending();
    } on Object {
      // Never block app launch if notification rescheduling fails.
    }
  }

  bool _isDuplicateTap(FollowUpNotificationTap tap, DateTime now) {
    _recentHandledTaps.removeWhere((_, handledAt) {
      final elapsed = now.difference(handledAt);
      return elapsed.isNegative ||
          elapsed >= FollowUpReminderGate.duplicateTapWindow;
    });
    return _recentHandledTaps.containsKey(tap);
  }

  Future<void> _handleTap(FollowUpNotificationTap tap) async {
    final now = ref.read(followUpClockProvider)().toUtc();
    if (_pendingNavigationTaps.contains(tap) || _isDuplicateTap(tap, now)) {
      return;
    }
    _pendingNavigationTaps.add(tap);

    Activity? activity;
    try {
      await _recoveryDealtWith();
      if (!mounted) return;
      activity = await ref.read(activityRepositoryProvider).get(tap.activityId);
      if (activity == null || !mounted) return;
    } on Object {
      return;
    } finally {
      _pendingNavigationTaps.remove(tap);
    }

    final navigator = ref.read(appNavigatorKeyProvider).currentState;
    if (navigator == null) return;
    _recentHandledTaps[tap] = ref.read(followUpClockProvider)().toUtc();
    final target = activity;
    final changes = ref.read(followUpChangesProvider);
    await navigator.push(
      MaterialPageRoute<void>(
        builder: (_) => ConferenceHomeScreen(
          conferenceId: target.conferenceId,
          initialActivityId: target.id,
        ),
      ),
    );
    // Screens underneath (often the same conference) reload what the user
    // may have changed on the one opened from the notification.
    changes.value++;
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
