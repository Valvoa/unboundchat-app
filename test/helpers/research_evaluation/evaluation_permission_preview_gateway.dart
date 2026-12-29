// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/agent/runtime/bridge/orchestrator_runtime_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';

/// Opt-in native permission preview for a harness without a Riverpod Ref.
/// Invocation and every lifecycle operation remain on the original gateway.
class EvaluationPermissionPreviewGateway extends OrchestratorRuntimeGateway {
  EvaluationPermissionPreviewGateway({
    required super.orchestrator,
    required super.kernel,
    required super.models,
    required this.permissions,
  });

  final AgentPermissionService permissions;

  @override
  AgentPermissionDecision preview(
    RuntimeTurnScope turn,
    String kernelName,
    Map<String, Object?> arguments,
  ) {
    if (!turn.surface.kernelScope.contains(kernelName)) {
      return AgentPermissionDecision.deny;
    }
    final capability = definition(kernelName);
    if (capability == null) return AgentPermissionDecision.deny;
    return permissions
        .check(
          run: turn.run,
          capability: capability,
          arguments: Map<String, dynamic>.from(arguments),
          trustedUrlFetchHosts: turn.trustedUrlFetchHosts,
        )
        .decision;
  }
}
