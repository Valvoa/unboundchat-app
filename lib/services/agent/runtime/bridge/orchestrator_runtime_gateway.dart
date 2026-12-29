// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../../../../features/agent/domain/agent_capability.dart';
import '../../../../features/agent/domain/agent_permission.dart';
import '../../../../features/models/data/repositories/model_repository.dart';
import '../../../api/streaming_chunk.dart';
import '../../../cost/cost_reservation_ledger.dart';
import '../../agent_capability_kernel.dart';
import '../../agent_orchestrator_service.dart';
import '../contracts/capability_gateway.dart';
import '../contracts/model_call.dart';
import '../contracts/turn_types.dart';
import '../research/turn_work_budget.dart';

/// Sends v2 kernel calls through the orchestrator's established safety gate.
class OrchestratorRuntimeGateway implements RuntimeCapabilityGateway {
  OrchestratorRuntimeGateway({
    required this.orchestrator,
    required this.kernel,
    required this.models,
  });

  final AgentOrchestratorService orchestrator;
  final AgentCapabilityKernel kernel;
  final AgentModelResolver models;

  @override
  AgentCapabilityDefinition? definition(String kernelName) {
    for (final candidate in kernel.definitions) {
      if (candidate.name == kernelName) return candidate;
    }
    return null;
  }

  @override
  Future<KernelInvocationResult> invoke(KernelInvocationRequest request) async {
    final turn = request.turn;
    final scope = AgentCapabilityExecutionScope(
      runtimeTier: AgentCapabilityTier.agent,
      advertisedCapabilityNames: turn.surface.kernelScope,
    );
    final rejected = kernel.executionBoundaryRejection(
      capabilityName: request.kernelName,
      executionScope: scope,
    );
    final definitionForCall = definition(request.kernelName);
    final result =
        rejected ??
        await orchestrator.runtimeV2Invoke(
          run: turn.run,
          model: turn.model,
          kernel: kernel,
          scope: scope,
          kernelToolCall: {
            'id': request.kernelCallId,
            'type': 'function',
            'function': {
              'name': request.kernelName,
              'arguments': jsonEncode(request.arguments),
            },
          },
          token: turn.token,
          trustedUrlFetchHosts: turn.trustedUrlFetchHosts,
          permissionWaitObserver: request.permissionWaitObserver,
          pauseContinuation: () =>
              Map<String, dynamic>.from(request.pauseContinuation()),
        );
    return KernelInvocationResult(
      kernelName: request.kernelName,
      result: result,
      purity: definitionForCall?.purity ?? AgentCapabilityPurity.sideEffecting,
      dispatched: rejected == null,
    );
  }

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
    return orchestrator
        .runtimeV2Preview(
          run: turn.run,
          definition: capability,
          arguments: Map<String, dynamic>.from(arguments),
          trustedUrlFetchHosts: turn.trustedUrlFetchHosts,
        )
        .decision;
  }

  @override
  Future<GenerationAdmissionReservation?> admitPaidModelCall(
    RuntimeTurnScope turn,
    UnifiedModel model,
  ) async {
    final budget = TurnWorkBudget.forTurn(turn);
    if (budget == null || !budget.summarizing) {
      return orchestrator.runtimeV2AdmitPaidCall(
        model: model,
        token: turn.token,
      );
    }
    // The closing call: a bounded wait for the cut call's bill, recorded on
    // the budget for the closing log even when the admission is refused.
    final closing = ClosingAdmission(
      settlementWait: budget.closingSettlementWait,
      atTimeLimit: budget.closingAdmission.atTimeLimit,
    );
    try {
      return await orchestrator.runtimeV2AdmitPaidCall(
        model: model,
        token: turn.token,
        closing: closing,
      );
    } finally {
      budget.closingAdmission = (
        atTimeLimit: budget.closingAdmission.atTimeLimit,
        settlement: closing.settlement,
        exemptHold: budget.closingAdmission.exemptHold || closing.exemptHold,
      );
    }
  }

  @override
  Future<void> recordModelCallUsage(
    RuntimeTurnScope turn, {
    required UnifiedModel model,
    String? generationId,
    TokenUsage? usage,
    GenerationAdmissionReservation? admission,
    Object? failure,
  }) => orchestrator.runtimeV2RecordUsage(
    runId: turn.run.id,
    model: model,
    generationId: generationId,
    usage: usage,
    admission: admission,
    failure: failure,
    token: turn.token,
  );

  @override
  Future<void> recordSearchSourceUrls(
    RuntimeTurnScope turn,
    Iterable<String> urls,
  ) => kernel.recordSearchSourceUrls(
    runId: turn.run.id,
    urls: urls,
    requireCurrent: () {
      if (!turn.token.requestIsCurrent) {
        throw const AgentCapabilityCancelledException();
      }
    },
  );

  @override
  Future<void> registerTurn(
    RuntimeTurnScope turn,
    Future<void> completion,
  ) async {
    orchestrator.runtimeV2Register(
      runId: turn.run.id,
      syncId: turn.run.syncId ?? turn.run.id.toString(),
      token: turn.token,
      completion: completion,
    );
  }

  @override
  Future<void> cancelTurn(String runSyncId) =>
      orchestrator.cancelRun(runSyncId);

  @override
  void setParkedPauseResumer(
    RuntimeV2PauseResumer resumer, {
    required PrivacyPolicySource privacyPolicy,
  }) {
    orchestrator.runtimeV2PauseResumer = resumer;
    orchestrator.runtimeV2ModelResolver = models.serviceFor;
    orchestrator.runtimeV2PrivacyPolicy = privacyPolicy;
  }
}
