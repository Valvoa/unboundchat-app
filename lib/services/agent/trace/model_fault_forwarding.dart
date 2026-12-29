// SPDX-License-Identifier: MIT
import 'agent_tool_fault.dart';
import 'agent_trace.dart';

/// Reports failed model attempts to the tool-fault sink as they are traced.
///
/// Tool calls report their own faults where they run. Model attempts are
/// traced deep inside the model runner, which has no route to the sink, so
/// this writer forwards their `modelResult` failures instead. User
/// cancellations are not faults and are not forwarded.
final class ModelFaultForwardingWriter implements AgentTraceWriter {
  /// Wraps [inner] and reports model failures to the sink [sink] returns.
  ModelFaultForwardingWriter(this.inner, this.sink);

  /// The writer that stores records.
  final AgentTraceWriter inner;

  /// Resolves the current sink at report time.
  final AgentToolFaultSink Function() sink;

  @override
  AgentRunTrace open({
    required String runId,
    String? sessionId,
    String? conversationId,
    String? parentRunId,
  }) => _wrap(
    inner.open(
      runId: runId,
      sessionId: sessionId,
      conversationId: conversationId,
      parentRunId: parentRunId,
    ),
  );

  @override
  AgentRunTrace lookup(String runId) => _wrap(inner.lookup(runId));

  @override
  Future<void> close(String runId) => inner.close(runId);

  @override
  Future<void> flush() => inner.flush();

  AgentRunTrace _wrap(AgentRunTrace trace) =>
      trace.enabled ? _ForwardingRunTrace(trace, sink) : trace;
}

final class _ForwardingRunTrace implements AgentRunTrace {
  _ForwardingRunTrace(this._inner, this._sink);

  final AgentRunTrace _inner;
  final AgentToolFaultSink Function() _sink;

  // Older result records may omit the provider; retain their request as a fallback.
  String? _provider;

  @override
  String get runId => _inner.runId;

  @override
  bool get enabled => _inner.enabled;

  @override
  void record(
    AgentTraceKind kind, {
    AgentTraceStatus? status,
    String? name,
    String? callId,
    String? parentCallId,
    int? attempt,
    int? durationMs,
    String? faultCode,
    String? errorMessage,
    String? errorOrigin,
    Map<String, Object?> data = const {},
  }) {
    _inner.record(
      kind,
      status: status,
      name: name,
      callId: callId,
      parentCallId: parentCallId,
      attempt: attempt,
      durationMs: durationMs,
      faultCode: faultCode,
      errorMessage: errorMessage,
      errorOrigin: errorOrigin,
      data: data,
    );
    if (kind == AgentTraceKind.modelRequest) {
      final provider = data['provider'];
      if (provider is String) _provider = provider;
    }
    if (kind != AgentTraceKind.modelResult ||
        faultCode == null ||
        status == AgentTraceStatus.cancelled) {
      return;
    }
    _sink().report(
      AgentToolFault(
        toolLabel: AgentToolLabel.model,
        toolCount: data['toolCount'] as int?,
        faultCode: faultCode,
        stage: AgentFaultStage.model,
        durationMs: durationMs ?? 0,
        attempt: attempt ?? 1,
        modelId: name ?? (data['model'] as String?),
        providerId: (data['provider'] as String? ?? _provider)?.toLowerCase(),
        unknownEffect: status == AgentTraceStatus.timeout,
        origin: errorOrigin,
      ),
    );
  }
}
