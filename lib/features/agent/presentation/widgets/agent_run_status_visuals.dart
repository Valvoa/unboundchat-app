// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/database/database.dart';
import '../../../../core/database/tables.dart';
import '../../data/providers/agent_run_state_provider.dart';
import '../../domain/agent_live_trace.dart';
import '../agent_l10n_helpers.dart';

/// The colour of a run's status.
///
/// [timeLimitStop] marks a failed run that stopped at its work time limit
/// without an answer (see `agentRunStoppedAtTimeLimit`). It reads as amber
/// "Stopped", the same as its banner, instead of red "Failed".
Color agentRunStatusColor(
  BuildContext context,
  AgentRunFeatureStatus status, {
  bool timeLimitStop = false,
}) {
  if (timeLimitStop && status == AgentRunFeatureStatus.failed) {
    return context.chroma.warning;
  }
  return switch (status) {
    AgentRunFeatureStatus.missing ||
    AgentRunFeatureStatus.cancelled => context.chroma.textDisabled,
    AgentRunFeatureStatus.queued ||
    AgentRunFeatureStatus.retrying ||
    AgentRunFeatureStatus.waitingForPermission ||
    AgentRunFeatureStatus.waitingForFeedback ||
    AgentRunFeatureStatus.browserRecoveryNeeded ||
    AgentRunFeatureStatus.confirmationNeeded ||
    AgentRunFeatureStatus.interruptedRecoverable => context.chroma.warning,
    AgentRunFeatureStatus.running => context.chroma.accent,
    AgentRunFeatureStatus.cancelling ||
    AgentRunFeatureStatus.failed => context.chroma.danger,
    AgentRunFeatureStatus.completed => context.chroma.success,
  };
}

/// The icon of a run's status; [timeLimitStop] as in [agentRunStatusColor].
IconData agentRunStatusIcon(
  AgentRunFeatureStatus status, {
  bool timeLimitStop = false,
}) {
  if (timeLimitStop && status == AgentRunFeatureStatus.failed) {
    return AppIcons.schedule;
  }
  return switch (status) {
    AgentRunFeatureStatus.missing => AppIcons.infoOutline,
    AgentRunFeatureStatus.queued => AppIcons.schedule,
    AgentRunFeatureStatus.running => AppIcons.sync,
    AgentRunFeatureStatus.retrying => AppIcons.refresh,
    AgentRunFeatureStatus.cancelling => AppIcons.stopCircleOutlined,
    AgentRunFeatureStatus.browserRecoveryNeeded => AppIcons.travelExplore,
    AgentRunFeatureStatus.waitingForPermission ||
    AgentRunFeatureStatus.waitingForFeedback ||
    AgentRunFeatureStatus.confirmationNeeded => AppIcons.hourglass,
    AgentRunFeatureStatus.completed => AppIcons.checkCircleOutline,
    AgentRunFeatureStatus.failed => AppIcons.errorOutline,
    AgentRunFeatureStatus.cancelled => AppIcons.cancelOutlined,
    AgentRunFeatureStatus.interruptedRecoverable =>
      AppIcons.warningAmberOutlined,
  };
}

/// The label of a run's status; [timeLimitStop] as in [agentRunStatusColor].
String agentRunStatusLabel(
  AppLocalizations l10n,
  AgentRunFeatureStatus status, {
  bool timeLimitStop = false,
}) {
  if (timeLimitStop && status == AgentRunFeatureStatus.failed) {
    return l10n.runtimeActivityStatusStopped;
  }
  return switch (status) {
    AgentRunFeatureStatus.missing => l10n.agentChatRunMissing,
    AgentRunFeatureStatus.queued => l10n.agentChatRunStatusQueued,
    AgentRunFeatureStatus.running => l10n.agentChatRunStatusRunning,
    AgentRunFeatureStatus.retrying => l10n.agentProgressRetrying,
    AgentRunFeatureStatus.cancelling => l10n.agentRunCancelling,
    AgentRunFeatureStatus.waitingForPermission ||
    AgentRunFeatureStatus.confirmationNeeded =>
      l10n.agentChatRunStatusConfirmation,
    AgentRunFeatureStatus.browserRecoveryNeeded =>
      l10n.agentBrowserRecoveryStatus,
    AgentRunFeatureStatus.waitingForFeedback =>
      l10n.agenticChatsWaitingForFeedback,
    AgentRunFeatureStatus.completed => l10n.agentChatRunStatusCompleted,
    AgentRunFeatureStatus.failed => l10n.agentChatRunStatusFailed,
    AgentRunFeatureStatus.cancelled => l10n.agentChatRunStatusCancelled,
    AgentRunFeatureStatus.interruptedRecoverable => l10n.agentRunInterrupted,
  };
}

AgentRunFeatureStatus agentRunFeatureStatusFromRaw(AgentRunStatus status) {
  return switch (status) {
    AgentRunStatus.queued => AgentRunFeatureStatus.queued,
    AgentRunStatus.running => AgentRunFeatureStatus.running,
    AgentRunStatus.completed => AgentRunFeatureStatus.completed,
    AgentRunStatus.failed => AgentRunFeatureStatus.failed,
    AgentRunStatus.cancelled => AgentRunFeatureStatus.cancelled,
  };
}

String formatAgentRunDuration(Duration duration) {
  final value = duration.isNegative ? Duration.zero : duration;
  if (value.inSeconds < 60) return '${value.inSeconds.clamp(0, 59)}s';
  if (value.inMinutes < 60) {
    final seconds = value.inSeconds.remainder(60);
    return seconds == 0
        ? '${value.inMinutes}m'
        : '${value.inMinutes}m ${seconds}s';
  }
  final minutes = value.inMinutes.remainder(60);
  return minutes == 0 ? '${value.inHours}h' : '${value.inHours}h ${minutes}m';
}

/// What the run is doing right now, in the words of the live card's activity
/// line, or null when no step is in progress.
String? agentRunCurrentActivityLabel(
  AppLocalizations l10n,
  AgentRunTimelineState state,
  AgentRunLiveTraceSnapshot liveTrace,
) {
  if (state.status == AgentRunFeatureStatus.waitingForFeedback) {
    return l10n.agentActivityWaitingForFeedback;
  }
  if (state.status == AgentRunFeatureStatus.waitingForPermission ||
      state.status == AgentRunFeatureStatus.confirmationNeeded) {
    return state.pendingExternalActionDrafts.isNotEmpty
        ? l10n.agentExternalActionWaitingForConfirmation
        : l10n.agentProgressWaitingForPermission;
  }
  if (state.status == AgentRunFeatureStatus.browserRecoveryNeeded) {
    return l10n.agentBrowserRecoveryStatus;
  }
  final running = liveTrace.entries.cast<AgentRunLiveTraceEntry?>().lastWhere(
    (entry) => entry?.status == AgentLiveTraceStatus.running,
    orElse: () => null,
  );
  if (running != null) {
    return agentActivityLabel(
      l10n,
      action: running.action,
      capability: running.capability,
      target: agentActivityTargetFromTrace(running),
    );
  }
  final runningStep = state.steps.cast<AgentRunStep?>().lastWhere(
    (step) => step?.status == AgentRunStepStatus.running,
    orElse: () => null,
  );
  if (runningStep != null) {
    return agentActivityLabel(
      l10n,
      action: runningStep.title,
      capability: runningStep.capability,
    );
  }
  return null;
}
