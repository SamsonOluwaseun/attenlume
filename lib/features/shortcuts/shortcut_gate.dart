import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/services/crash_recovery_service.dart';
import '../../platform/shortcuts/shortcut_command.dart';
import '../capture/recording_providers.dart';
import 'shortcut_providers.dart';

/// Listens for shortcut triggers (launcher shortcuts, Quick Settings tile,
/// `attenlume://` deep links) and routes them through [ShortcutCoordinator]
/// [P0-13, P2-03, FR-HF-01, FR-HF-04, FR-HF-05].
class ShortcutGate extends ConsumerStatefulWidget {
  const ShortcutGate({super.key, required this.child});

  final Widget child;

  @override
  ConsumerState<ShortcutGate> createState() => _ShortcutGateState();
}

class _ShortcutGateState extends ConsumerState<ShortcutGate> {
  StreamSubscription<ShortcutCommand>? _subscription;

  @override
  void initState() {
    super.initState();
    final bridge = ref.read(shortcutBridgeProvider);
    _subscription = bridge.commands.listen(_handleCommand);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _checkInitialCommand();
    });
  }

  Future<void> _checkInitialCommand() async {
    final bridge = ref.read(shortcutBridgeProvider);
    final initial = await bridge.takeInitialCommand();
    if (initial != null && mounted) {
      await _handleCommand(initial);
    }
  }

  Future<void> _handleCommand(ShortcutCommand command) async {
    // Only commands that can start a recording wait. Stop, bookmark and
    // photo act at once, as before, so one pressed while the dialog shows
    // is never replayed later on a recording the user resumes [P1-61].
    if (_startsRecording.contains(command.action)) {
      await _recoveryDealtWith();
    }
    if (!mounted) return;
    final coordinator = ref.read(shortcutCoordinatorProvider);
    await coordinator.handleCommand(command);
  }

  static const _startsRecording = {
    ShortcutAction.startRecording,
    ShortcutAction.toggleRecording,
    ShortcutAction.newConversation,
  };

  /// Crash recovery checks the last recording on start and may ask the user
  /// about it; a shortcut waits until that is done, so it never starts a
  /// recording behind the dialog or while recovery reads the files [P1-61].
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
    _subscription?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
