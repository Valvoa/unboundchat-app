// SPDX-License-Identifier: MIT
import '../../../../core/database/database.dart' show AgentRun;
import '../../../../core/errors/exceptions.dart';
import '../../../../features/agent/data/repositories/agent_pause_repository.dart';
import '../../../../features/agent/domain/agent_capability.dart';
import '../../../../features/agent/domain/agent_permission.dart';
import '../../../../features/models/data/repositories/model_repository.dart';
import '../../../../services/agent/agent_run_lifecycle.dart';
import '../../../../services/api/openrouter/openrouter_client.dart';
import '../../../../services/api/streaming_chunk.dart';
import '../../../../services/cost/cost_reservation_ledger.dart';
import '../../../privacy/privacy_settings_provider.dart';
export '../../../privacy/privacy_settings_provider.dart'
    show PrivacyPolicySource;
import 'turn_types.dart';

/// Scope-local observer used only by the actual user permission wait owner.
final runtimePermissionWaitObserverZoneKey = Object();

/// Carries one tool call through the existing kernel permission boundary.
class KernelInvocationRequest {
  const KernelInvocationRequest({
    required this.turn,
    required this.toolCallId,
    required this.invocationIndex,
    required this.kernelName,
    required this.arguments,
    required this.pauseContinuation,
    this.permissionWaitObserver,
  });
  final RuntimeTurnScope turn;
  final String toolCallId;
  final int invocationIndex;
  final String kernelName;
  final Map<String, Object?> arguments;
  final Map<String, Object?> Function() pauseContinuation;
  final void Function(bool waiting)? permissionWaitObserver;
  String get kernelCallId => '$toolCallId#$invocationIndex';
}

/// Keeps the kernel's dispatch and effect facts for session recording.
class KernelInvocationResult {
  const KernelInvocationResult({
    required this.kernelName,
    required this.result,
    required this.purity,
    required this.dispatched,
  });
  final String kernelName;
  final AgentCapabilityResult result;
  final AgentCapabilityPurity purity;
  final bool dispatched;
}

/// Restores the run and model context needed to continue a parked pause.
class RuntimeV2ResumeTicket {
  const RuntimeV2ResumeTicket({
    required this.run,
    required this.pause,
    required this.continuation,
    required this.token,
    required this.model,
    required this.service,
  });
  final AgentRun run;
  final AgentPauseRecord pause;
  final Map<String, Object?> continuation;
  final AgentRunCancellationToken token;
  final UnifiedModel model;
  final AgentModelService service;
}

typedef RuntimeV2PauseResumer =
    Future<void> Function(RuntimeV2ResumeTicket ticket);

/// Stops a turn when its persisted pause has already been settled.
class RuntimeV2RunSettledException with LoggableError implements Exception {
  const RuntimeV2RunSettledException(this.statusReason);
  final String statusReason;
  @override
  String get errorCode => AppErrorCode.agentRuntimeRunSettled;
}

abstract interface class RuntimeCapabilityGateway {
  Future<KernelInvocationResult> invoke(KernelInvocationRequest request);
  AgentPermissionDecision preview(
    RuntimeTurnScope turn,
    String kernelName,
    Map<String, Object?> arguments,
  );
  AgentCapabilityDefinition? definition(String kernelName);
  Future<GenerationAdmissionReservation?> admitPaidModelCall(
    RuntimeTurnScope turn,
    UnifiedModel model,
  );
  Future<void> recordModelCallUsage(
    RuntimeTurnScope turn, {
    required UnifiedModel model,
    String? generationId,
    TokenUsage? usage,
    GenerationAdmissionReservation? admission,
    Object? failure,
  });

  /// Adds exact structured search/citation URLs to this run's seen sources.
  Future<void> recordSearchSourceUrls(
    RuntimeTurnScope turn,
    Iterable<String> urls,
  );
  Future<void> registerTurn(RuntimeTurnScope turn, Future<void> completion);
  Future<void> cancelTurn(String runSyncId);
  void setParkedPauseResumer(
    RuntimeV2PauseResumer resumer, {
    required PrivacyPolicySource privacyPolicy,
  });
}
