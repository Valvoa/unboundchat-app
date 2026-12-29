// SPDX-License-Identifier: MIT
import '../../../../features/agent/data/repositories/agent_run_repository.dart';
import '../../trace/agent_trace.dart';
import '../../../../features/agent/domain/agent_capability.dart';
import '../../../../features/agent/domain/agent_permission.dart';
import '../../../../features/models/data/repositories/model_repository.dart';
import '../../../api/streaming_chunk.dart';
import '../../../cost/cost_reservation_ledger.dart';
import '../compression/context_compressor.dart';
import '../contracts/capability_gateway.dart';
import '../contracts/model_call.dart';
import '../contracts/prompt_types.dart';
import '../contracts/session_store.dart';
import '../contracts/tool_surface.dart';
import '../contracts/turn_types.dart';
import '../facade/turn_loop_context.dart';
import '../loop/tool_dispatcher.dart';
import '../../trace/agent_tool_fault.dart';
import '../loop/tool_round_executor.dart';
import '../loop/loop_nudges.dart';
import '../loop/turn_loop.dart';
import '../../../../features/workspace/domain/workspace_file_store.dart';

/// Refuses kernel calls that would wait for a person during a scheduled run.
final class ScheduledCapabilityGateway implements RuntimeCapabilityGateway {
  ScheduledCapabilityGateway(this.inner);
  final RuntimeCapabilityGateway inner;
  final Set<int> _approvalNeeded = {};

  /// Whether this run attempted an action that needs a person.
  bool needsApproval(int runId) => _approvalNeeded.contains(runId);

  /// Releases the temporary outcome flag after the run ends.
  void clear(int runId) => _approvalNeeded.remove(runId);

  @override
  Future<KernelInvocationResult> invoke(KernelInvocationRequest request) {
    final decision = inner.preview(
      request.turn,
      request.kernelName,
      request.arguments,
    );
    if (decision == AgentPermissionDecision.needsConfirmation) {
      _approvalNeeded.add(request.turn.run.id);
      request.turn.token.cancel();
      return Future.value(
        KernelInvocationResult(
          kernelName: request.kernelName,
          result: const AgentCapabilityResult(
            data: {
              'error': 'Approval needed in the app.',
              'error_type': 'needs_approval',
            },
            error: 'Approval needed in the app.',
          ),
          purity:
              inner.definition(request.kernelName)?.purity ??
              AgentCapabilityPurity.sideEffecting,
          dispatched: false,
        ),
      );
    }
    return inner.invoke(request);
  }

  @override
  AgentPermissionDecision preview(
    RuntimeTurnScope turn,
    String kernelName,
    Map<String, Object?> arguments,
  ) => inner.preview(turn, kernelName, arguments);

  @override
  AgentCapabilityDefinition? definition(String kernelName) =>
      inner.definition(kernelName);

  @override
  Future<GenerationAdmissionReservation?> admitPaidModelCall(
    RuntimeTurnScope turn,
    UnifiedModel model,
  ) => inner.admitPaidModelCall(turn, model);

  @override
  Future<void> recordModelCallUsage(
    RuntimeTurnScope turn, {
    required UnifiedModel model,
    String? generationId,
    TokenUsage? usage,
    GenerationAdmissionReservation? admission,
    Object? failure,
  }) => inner.recordModelCallUsage(
    turn,
    model: model,
    generationId: generationId,
    usage: usage,
    admission: admission,
    failure: failure,
  );

  @override
  Future<void> recordSearchSourceUrls(
    RuntimeTurnScope turn,
    Iterable<String> urls,
  ) => inner.recordSearchSourceUrls(turn, urls);

  @override
  Future<void> registerTurn(RuntimeTurnScope turn, Future<void> completion) =>
      inner.registerTurn(turn, completion);

  @override
  Future<void> cancelTurn(String runSyncId) => inner.cancelTurn(runSyncId);

  @override
  void setParkedPauseResumer(
    RuntimeV2PauseResumer resumer, {
    required PrivacyPolicySource privacyPolicy,
  }) => inner.setParkedPauseResumer(resumer, privacyPolicy: privacyPolicy);
}

/// Builds a dedicated loop whose dispatcher and model calls share the guard.
({TurnLoop loop, RuntimeToolDispatcherImpl dispatcher})
createScheduledTurnLoop({
  AgentRunRepository? runs,
  AgentTraceWriter traceWriter = const NoopAgentTraceWriter(),
  required SessionStore sessions,
  AgentToolFaultSink Function()? faultSink,
  required ToolRegistry registry,
  required WorkspaceFileStore files,
  required AgentModelResolver models,
  required ScheduledCapabilityGateway gateway,
  required HermesPromptTexts texts,
  String Function(String tools) stalledToolCallNotice =
      stalledToolCallNoticeEnglish,
}) {
  final dispatcher = RuntimeToolDispatcherImpl(
    faultSink: faultSink ?? () => const NoopAgentToolFaultSink(),
    registry: registry,
    gateway: gateway,
    store: sessions,
    files: files,
  );
  final loop = TurnLoopImpl(
    runs: runs,
    traceWriter: traceWriter,
    store: sessions,
    models: models,
    gateway: gateway,
    rounds: ToolRoundExecutor(store: sessions, dispatcher: dispatcher),
    context: FacadeTurnLoopContext(
      store: sessions,
      files: files,
      compressor: ContextCompressor(texts: texts),
      models: models,
      gateway: gateway,
    ),
    texts: texts,
    stalledToolCallNotice: stalledToolCallNotice,
  );
  return (loop: loop, dispatcher: dispatcher);
}
