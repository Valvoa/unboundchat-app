// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../settings/presentation/widgets/dialog_primitives.dart';
import '../../hermes_management_models.dart';
import '../../hermes_runtime_sync_status.dart';

/// [sync] is the latest chat sync outcome from any path; a later success
/// clears a pending-sync banner, and an owner change clears it silently.
HermesManagementNotice? hermesManagementResultNotice(
  AppLocalizations l10n,
  HermesManagementResult? result, {
  HermesRuntimeSyncStatus? sync,
}) {
  if (result == null) return null;
  if (result.operation == HermesManagementOperation.refresh) {
    if (result.outcome == HermesManagementOutcome.applied) return null;
    if (result.outcome == HermesManagementOutcome.appliedRefreshPending) {
      final message = switch (sync) {
        null => l10n.hermesRefreshSyncPending,
        HermesRuntimeSyncStatus.noSession => l10n.hermesSyncPendingNoSession,
        HermesRuntimeSyncStatus.signingOut => l10n.hermesSyncPendingSigningOut,
        HermesRuntimeSyncStatus.failed => l10n.hermesSyncPendingFailed,
        HermesRuntimeSyncStatus.synchronized ||
        HermesRuntimeSyncStatus.ownerChanged => null,
      };
      if (message == null) return null;
      return HermesManagementNotice(
        tone: CalloutTone.warning,
        icon: AppIcons.refresh,
        message: message,
      );
    }
  }
  final retry = result.retryAfter;
  String withRetry(String message) {
    if (retry == null) return message;
    return '$message ${l10n.hermesRetryAfter(_formatDuration(retry))}';
  }

  return switch (result.outcome) {
    HermesManagementOutcome.applied => HermesManagementNotice(
      tone: CalloutTone.success,
      icon: AppIcons.check,
      message: l10n.hermesActionApplied,
    ),
    HermesManagementOutcome.appliedRefreshPending => HermesManagementNotice(
      tone: CalloutTone.warning,
      icon: AppIcons.refresh,
      message: l10n.hermesActionAppliedRefreshPending,
    ),
    HermesManagementOutcome.alreadyAbsent => HermesManagementNotice(
      tone: CalloutTone.info,
      icon: AppIcons.infoOutline,
      message: l10n.hermesActionAlreadyAbsent,
    ),
    HermesManagementOutcome.unknown => HermesManagementNotice(
      tone: CalloutTone.warning,
      icon: AppIcons.warningAmberOutlined,
      message: withRetry(l10n.hermesActionUncertain),
    ),
    HermesManagementOutcome.rejected => HermesManagementNotice(
      tone: CalloutTone.error,
      icon: AppIcons.warningAmberOutlined,
      message: withRetry(_problemMessage(l10n, result.problem)),
    ),
    HermesManagementOutcome.blocked => HermesManagementNotice(
      tone: CalloutTone.warning,
      icon: AppIcons.lockOutline,
      message: withRetry(_problemMessage(l10n, result.problem)),
    ),
    HermesManagementOutcome.busy => HermesManagementNotice(
      tone: CalloutTone.info,
      icon: AppIcons.history,
      message: l10n.hermesActionBusy,
    ),
  };
}

String _problemMessage(
  AppLocalizations l10n,
  HermesManagementProblem? problem,
) {
  return switch (problem) {
    HermesManagementProblem.unauthenticated => l10n.hermesProblemSignIn,
    HermesManagementProblem.notFound => l10n.hermesProblemNotFound,
    HermesManagementProblem.invalidInput ||
    HermesManagementProblem.invalidResponse => l10n.hermesProblemInvalid,
    HermesManagementProblem.gatewayQuota => l10n.hermesProblemGatewayQuota,
    HermesManagementProblem.pendingCodeQuota =>
      l10n.hermesProblemPendingCodeQuota,
    HermesManagementProblem.channelQuota => l10n.hermesProblemChannelQuota,
    HermesManagementProblem.rateLimited => l10n.hermesProblemRateLimited,
    HermesManagementProblem.accountDeleting => l10n.hermesAccountDeleting,
    HermesManagementProblem.recoveryBlocked =>
      l10n.hermesRecoveryBlockedMessage,
    HermesManagementProblem.timedOut => l10n.hermesProblemTimedOut,
    HermesManagementProblem.networkUnavailable =>
      l10n.hermesProblemNetworkUnavailable,
    HermesManagementProblem.parentArchived => l10n.hermesProblemParentArchived,
    HermesManagementProblem.channelHasChildren =>
      l10n.hermesProblemChannelHasChildren,
    HermesManagementProblem.temporarilyUnavailable ||
    HermesManagementProblem.remoteRejected ||
    null => l10n.hermesProblemUnavailable,
  };
}

String _formatDuration(Duration duration) {
  final totalSeconds = duration.inSeconds.clamp(0, 359999);
  final minutes = totalSeconds ~/ 60;
  final seconds = totalSeconds % 60;
  return '$minutes:${seconds.toString().padLeft(2, '0')}';
}

final class HermesManagementNotice {
  const HermesManagementNotice({
    required this.tone,
    required this.icon,
    required this.message,
  });

  final CalloutTone tone;
  final IconData icon;
  final String message;
}
