// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/page_transitions.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/sync_locked_banner.dart';
import '../../data/providers/settings_sync_controller.dart';
import '../screens/sync_settings_screen.dart';
import 'sync_passphrase_dialog.dart';

typedef SyncUnlockAttemptHandler =
    Future<SyncUnlockAttemptResult> Function(String passphrase);

final syncUnlockAttemptHandlerProvider = Provider<SyncUnlockAttemptHandler>((
  ref,
) {
  return ref.read(syncUnlockControllerProvider).unlockAndStartSync;
});

final syncUnlockPromptCoordinatorProvider =
    NotifierProvider<SyncUnlockPromptCoordinator, SyncUnlockPromptCoordination>(
      SyncUnlockPromptCoordinator.new,
    );

@immutable
class SyncUnlockPromptCoordination {
  const SyncUnlockPromptCoordination({
    this.suppressionCount = 0,
    this.promptOpen = false,
  });

  final int suppressionCount;
  final bool promptOpen;

  bool get canOpen => suppressionCount == 0 && !promptOpen;
}

class SyncUnlockPromptCoordinator
    extends Notifier<SyncUnlockPromptCoordination> {
  @override
  SyncUnlockPromptCoordination build() => const SyncUnlockPromptCoordination();

  void suppress() {
    state = SyncUnlockPromptCoordination(
      suppressionCount: state.suppressionCount + 1,
      promptOpen: state.promptOpen,
    );
  }

  void releaseSuppression() {
    state = SyncUnlockPromptCoordination(
      suppressionCount: state.suppressionCount > 0
          ? state.suppressionCount - 1
          : 0,
      promptOpen: state.promptOpen,
    );
  }

  bool claim({bool ignoreSuppression = false}) {
    if (state.promptOpen ||
        (!ignoreSuppression && state.suppressionCount > 0)) {
      return false;
    }
    state = SyncUnlockPromptCoordination(
      suppressionCount: state.suppressionCount,
      promptOpen: true,
    );
    return true;
  }

  void releaseClaim() {
    if (!ref.mounted) return;
    state = SyncUnlockPromptCoordination(
      suppressionCount: state.suppressionCount,
    );
  }
}

enum SyncUnlockPromptResult {
  unlocked,
  skipped,
  directedToSettings,
  notRequired,
  alreadyOpen,
  failed,
}

/// Opens the shared unlock recovery UI from banners and guided sequences.
Future<SyncUnlockPromptResult> showSyncUnlockPrompt({
  required BuildContext context,
  required WidgetRef ref,
  bool ignoreSuppression = false,
}) async {
  final coordinator = ref.read(syncUnlockPromptCoordinatorProvider.notifier);
  if (!coordinator.claim(ignoreSuppression: ignoreSuppression)) {
    return SyncUnlockPromptResult.alreadyOpen;
  }

  try {
    final unlockState = ref.read(syncUnlockStateProvider);
    if (!unlockState.isUnlockRequired) {
      return SyncUnlockPromptResult.notRequired;
    }

    await ref.read(syncUnlockNudgeServiceProvider).recordPromptShown();
    if (!context.mounted) return SyncUnlockPromptResult.skipped;

    final recovery = _showRecoveryForUnlockReason(
      context,
      ref,
      unlockState.reason,
    );
    if (recovery != null) return await recovery;

    String? errorMessage;
    int? remainingAttempts;
    var lockedOut = false;
    while (true) {
      if (!context.mounted) return SyncUnlockPromptResult.skipped;
      final result = await showAppDialog<PassphraseDialogResult>(
        context: context,
        barrierDismissible: false,
        builder: (_) => SyncPassphraseDialog(
          isNewUser: false,
          remainingAttempts: remainingAttempts,
          // The limit only matters next to a count.
          maxAttempts: remainingAttempts == null || lockedOut
              ? null
              : ref.read(settingsSyncControllerProvider).maxDecryptionAttempts,
          isLockedOut: lockedOut,
          errorMessage: errorMessage,
          identityResetOffered: ref.read(syncIdentityResetOfferedProvider),
        ),
      );
      if (result?.passphrase == null) {
        await ref.read(syncUnlockNudgeServiceProvider).recordDismissed();
        if (result?.forgotPassphrase == true && context.mounted) {
          _openSyncSettings(context, confirmedPassphraseReset: true);
          return SyncUnlockPromptResult.directedToSettings;
        }
        return SyncUnlockPromptResult.skipped;
      }

      final attempt = await ref
          .read(syncUnlockAttemptHandlerProvider)
          .call(result!.passphrase!);
      if (!context.mounted) return SyncUnlockPromptResult.skipped;
      switch (attempt.status) {
        case SyncUnlockAttemptStatus.unlocked:
        case SyncUnlockAttemptStatus.verified:
          await ref.read(syncUnlockNudgeServiceProvider).recordResolved();
          ref.invalidate(syncUnlockStateProvider);
          return SyncUnlockPromptResult.unlocked;
        case SyncUnlockAttemptStatus.wrongPassphrase:
          errorMessage = AppLocalizations.of(context)!.wrongPassphrase;
          remainingAttempts = attempt.remainingAttempts;
          lockedOut = false;
          continue;
        case SyncUnlockAttemptStatus.lockedOut:
          errorMessage = AppLocalizations.of(context)!.wrongPassphrase;
          remainingAttempts = 0;
          lockedOut = true;
          continue;
        case SyncUnlockAttemptStatus.encryptionNotConfigured:
          return await _showSettingsRecoveryPrompt(
            context: context,
            ref: ref,
            description: AppLocalizations.of(context)!.encryptionNotConfigured,
          );
        case SyncUnlockAttemptStatus.generationReconciliationRequired:
          return await _showSettingsRecoveryPrompt(
            context: context,
            ref: ref,
            description: AppLocalizations.of(
              context,
            )!.syncReauthenticationRequired,
          );
      }
    }
  } catch (error, stackTrace) {
    AppLogger.instance.event(
      LogEvents.uiActionFailed,
      error: error,
      stackTrace: stackTrace,
    );
    if (context.mounted) {
      AppFeedback.error(context, AppLocalizations.of(context)!.syncError);
    }
    return SyncUnlockPromptResult.failed;
  } finally {
    coordinator.releaseClaim();
  }
}

Future<SyncUnlockPromptResult>? _showRecoveryForUnlockReason(
  BuildContext context,
  WidgetRef ref,
  SyncUnlockReason? reason,
) {
  if (reason == SyncUnlockReason.remoteGenerationReauthenticationRequired) {
    return _showSettingsRecoveryPrompt(
      context: context,
      ref: ref,
      description: AppLocalizations.of(context)!.syncReauthenticationRequired,
    );
  }
  if (reason == SyncUnlockReason.ownedResetPending) {
    return _showSettingsRecoveryPrompt(
      context: context,
      ref: ref,
      description: AppLocalizations.of(context)!.syncResetPendingDescription,
    );
  }
  if (reason == SyncUnlockReason.pendingEncryptionIdentity) {
    return _showSettingsRecoveryPrompt(
      context: context,
      ref: ref,
      description: AppLocalizations.of(context)!.encryptionNotConfigured,
    );
  }
  return null;
}

Future<SyncUnlockPromptResult> _showSettingsRecoveryPrompt({
  required BuildContext context,
  required WidgetRef ref,
  required String description,
}) async {
  final l10n = AppLocalizations.of(context)!;
  final openSettings = await showAppDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (dialogContext) => AlertDialog(
      icon: const Icon(AppIcons.cloudSyncOutlined),
      title: Text(l10n.syncSettings),
      content: Text(description),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(dialogContext, false),
          child: Text(l10n.cancel),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(dialogContext, true),
          child: Text(l10n.syncSettings),
        ),
      ],
    ),
  );
  await ref.read(syncUnlockNudgeServiceProvider).recordDismissed();
  if (openSettings == true && context.mounted) {
    _openSyncSettings(context);
    return SyncUnlockPromptResult.directedToSettings;
  }
  return SyncUnlockPromptResult.skipped;
}

void _openSyncSettings(
  BuildContext context, {
  bool confirmedPassphraseReset = false,
}) {
  Navigator.push(
    context,
    platformPageRoute(
      builder: (_) => SyncSettingsScreen(
        confirmedPassphraseReset: confirmedPassphraseReset,
      ),
    ),
  );
}

/// Root listener that turns the canonical locked state into a modal prompt.
class SyncUnlockPromptHost extends ConsumerStatefulWidget {
  const SyncUnlockPromptHost({
    super.key,
    required this.child,
    this.enabled = true,
    this.onPromptClosed,
  });

  final Widget child;
  final bool enabled;
  final VoidCallback? onPromptClosed;

  @override
  ConsumerState<SyncUnlockPromptHost> createState() =>
      _SyncUnlockPromptHostState();
}

class _SyncUnlockPromptHostState extends ConsumerState<SyncUnlockPromptHost> {
  Timer? _retryTimer;
  bool _evaluationScheduled = false;
  bool _evaluating = false;
  bool _resolutionRecorded = false;

  @override
  void didUpdateWidget(SyncUnlockPromptHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.enabled && !oldWidget.enabled) _scheduleEvaluation();
    if (!widget.enabled) _retryTimer?.cancel();
  }

  @override
  void dispose() {
    _retryTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final unlockState = ref.watch(syncUnlockStateProvider);
    ref.watch(syncUnlockNudgeEpochProvider);
    ref.watch(syncUnlockPromptCoordinatorProvider);

    if (unlockState.isUnlockRequired) {
      _resolutionRecorded = false;
      _scheduleEvaluation();
    } else if ((unlockState.isReady ||
            unlockState.status == SyncUnlockStatus.notApplicable) &&
        !_resolutionRecorded) {
      _resolutionRecorded = true;
      unawaited(_recordResolved());
    }
    return widget.child;
  }

  void _scheduleEvaluation() {
    if (!widget.enabled || _evaluationScheduled || _evaluating) return;
    _evaluationScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _evaluationScheduled = false;
      if (mounted) unawaited(_evaluate());
    });
  }

  Future<void> _evaluate() async {
    if (!widget.enabled || _evaluating) return;
    if (!ref.read(syncUnlockStateProvider).isUnlockRequired) return;

    final route = ModalRoute.of(context);
    final coordination = ref.read(syncUnlockPromptCoordinatorProvider);
    if ((route != null && !route.isCurrent) || !coordination.canOpen) {
      _retryTimer?.cancel();
      _retryTimer = Timer(const Duration(milliseconds: 750), () {
        if (mounted) _scheduleEvaluation();
      });
      return;
    }

    _evaluating = true;
    try {
      if (!await ref.read(syncUnlockNudgeServiceProvider).shouldShowPrompt()) {
        return;
      }
      if (!mounted || !widget.enabled) return;
      await showSyncUnlockPrompt(context: context, ref: ref);
      widget.onPromptClosed?.call();
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.uiActionFailed,
        error: error,
        stackTrace: stackTrace,
      );
    } finally {
      _evaluating = false;
    }
  }

  Future<void> _recordResolved() async {
    try {
      await ref.read(syncUnlockNudgeServiceProvider).recordResolved();
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.uiActionFailed,
        error: error,
        stackTrace: stackTrace,
      );
    }
  }
}
