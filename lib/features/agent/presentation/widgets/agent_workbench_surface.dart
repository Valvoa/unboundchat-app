// SPDX-License-Identifier: MIT
import '../../../../shared/widgets/workbench_surface.dart';
import '../../data/providers/agent_run_state_provider.dart';

export '../../../../shared/widgets/workbench_surface.dart';

AgentWorkbenchTone agentWorkbenchToneForStatus(AgentRunFeatureStatus status) {
  return switch (status) {
    AgentRunFeatureStatus.running ||
    AgentRunFeatureStatus.retrying => AgentWorkbenchTone.live,
    AgentRunFeatureStatus.waitingForPermission ||
    AgentRunFeatureStatus.waitingForFeedback ||
    AgentRunFeatureStatus.browserRecoveryNeeded ||
    AgentRunFeatureStatus.confirmationNeeded ||
    AgentRunFeatureStatus.interruptedRecoverable =>
      AgentWorkbenchTone.attention,
    AgentRunFeatureStatus.completed => AgentWorkbenchTone.success,
    AgentRunFeatureStatus.failed ||
    AgentRunFeatureStatus.cancelling => AgentWorkbenchTone.danger,
    AgentRunFeatureStatus.missing ||
    AgentRunFeatureStatus.queued ||
    AgentRunFeatureStatus.cancelled => AgentWorkbenchTone.neutral,
  };
}
