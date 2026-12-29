// SPDX-License-Identifier: MIT
import '../../core/utils/log_ref.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_events_hermes_management.dart';
import '../../services/logging/log_fields.dart';

enum AgentRenameOutcome { started, saved, cancelled }

/// Records the whole interaction, including attempts that never reach storage.
/// Failure and timeout reporting belongs to the guarded action boundary.
void recordAgentRenameAttempt(
  String gatewayId,
  AgentRenameOutcome outcome, {
  Duration? elapsed,
  String? reason,
}) {
  recordHermesManagementEvent(
    switch (outcome) {
      AgentRenameOutcome.started => LogEvents.modelAgentRenameStarted,
      AgentRenameOutcome.saved => LogEvents.modelAgentRenameOk,
      AgentRenameOutcome.cancelled => LogEvents.modelAgentRenameCancelled,
    },
    fields: {
      'operation': LogValue.token('agent_rename'),
      'gatewayRef': LogValue.ref(LogRef.gateway(gatewayId)),
      if (elapsed != null) 'elapsedMs': LogValue.elapsed(elapsed),
      if (reason != null) 'reason': LogValue.token(reason),
    },
  );
}
