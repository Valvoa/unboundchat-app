// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/runtime/provider/model_attempt_trace.dart';
import 'package:unboundchat/services/analytics/agent_tool_fault_event.dart';
import 'package:unboundchat/services/agent/trace/agent_fault_classifier.dart';
import 'package:unboundchat/services/agent/trace/agent_tool_fault.dart';
import 'package:unboundchat/services/agent/trace/agent_trace.dart';
import 'package:unboundchat/services/agent/trace/model_fault_forwarding.dart';

void main() {
  test('failed model attempts reach the sink; tools and cancels do not', () {
    final inner = _Writer();
    final sink = _Sink();
    final trace = ModelFaultForwardingWriter(
      inner,
      () => sink,
    ).open(runId: 'run-1');

    trace.record(
      AgentTraceKind.modelRequest,
      name: 'example/model',
      data: const {'provider': 'openrouter'},
    );
    trace.record(
      AgentTraceKind.modelResult,
      name: 'example/model',
      status: AgentTraceStatus.timeout,
      attempt: 2,
      durationMs: 90000,
      faultCode: AgentFaultCode.modelStalled,
      errorOrigin: 'model_call_runner.stream',
    );
    trace.record(
      AgentTraceKind.modelResult,
      name: 'example/model',
      status: AgentTraceStatus.cancelled,
      faultCode: AgentFaultCode.cancelled,
    );
    trace.record(
      AgentTraceKind.toolResult,
      name: 'web_extract',
      status: AgentTraceStatus.error,
      faultCode: AgentFaultCode.timeout,
    );
    trace.record(
      AgentTraceKind.modelResult,
      name: 'example/model',
      status: AgentTraceStatus.ok,
    );

    expect(inner.records, 5);
    final fault = sink.faults.single;
    expect(fault.toolLabel.value, 'model');
    expect(fault.faultCode, AgentFaultCode.modelStalled);
    expect(fault.stage, AgentFaultStage.model);
    expect(fault.modelId, 'example/model');
    expect(fault.providerId, 'openrouter');
    expect(fault.attempt, 2);
    expect(fault.durationMs, 90000);
    expect(fault.unknownEffect, isTrue);
  });

  test('only model forwarding can assign the model fault label', () {
    final sink = _Sink();
    final trace = ModelFaultForwardingWriter(
      _Writer(),
      () => sink,
    ).open(runId: 'run-1');
    AgentToolCapture(
      trace: trace,
      callId: 'call',
      name: 'model',
      arguments: const {},
      sink: () => sink,
    ).finish(status: AgentTraceStatus.error, result: '{}');
    trace.record(
      AgentTraceKind.modelResult,
      status: AgentTraceStatus.error,
      faultCode: AgentFaultCode.modelProviderError,
    );
    expect(
      sink.faults.map(
        (fault) => AgentToolFaultEvent.fromFault(fault).tags['tool'],
      ),
      ['unknown_tool', 'model'],
    );
  });

  test('a call cut at the work time limit is not a model fault', () {
    final inner = _Writer();
    final sink = _Sink();
    final trace = ModelFaultForwardingWriter(
      inner,
      () => sink,
    ).open(runId: 'run-1');

    trace.record(
      AgentTraceKind.modelRequest,
      name: 'example/model',
      data: const {'provider': 'openrouter'},
    );
    trace.record(
      AgentTraceKind.modelResult,
      name: 'example/model',
      status: AgentTraceStatus.cancelled,
      faultCode: AgentFaultCode.budgetExhausted,
      errorOrigin: 'model_call_runner.stream',
    );

    expect(inner.records, 2);
    expect(sink.faults, isEmpty);
  });

  test('model results carry their own provider across writer lookups', () {
    final writer = _Writer(), sink = _Sink();
    final forwarding = ModelFaultForwardingWriter(writer, () => sink);
    final now = DateTime.utc(2026);
    final attempt = ModelAttemptTrace(
      trace: forwarding.lookup('run-1'),
      model: 'aion-labs/aion-3.5-mini',
      attempt: 1,
      now: () => now,
      provider: 'openRouter',
      messages: [],
      toolCount: 0,
    );
    attempt.finish(error: StateError('PRIVATE_CONTENT'));
    final fault = sink.faults.single;
    final report = AgentToolFaultEvent.fromFault(fault);
    expect(fault.providerId, 'openrouter');
    expect(fault.modelId, 'aion-labs/aion-3.5-mini');
    expect(report.tags.keys, isNot(contains('provider')));
    expect(report.tags.keys, isNot(contains('model')));
    expect(fault.toolCount, 0);
    expect(report.toString(), isNot(contains('PRIVATE_CONTENT')));
    // A separate wrapper cannot depend on seeing the request first.
    forwarding
        .lookup('run-1')
        .record(
          AgentTraceKind.modelResult,
          status: AgentTraceStatus.error,
          faultCode: AgentFaultCode.http400,
          data: {'model': 'google/gemini-3.5-flash', 'provider': 'openRouter'},
        );
    expect(sink.faults.last.modelId, 'google/gemini-3.5-flash');
    expect(sink.faults.last.providerId, 'openrouter');
    final lookedUpReport = AgentToolFaultEvent.fromFault(sink.faults.last);
    expect(lookedUpReport.tags.keys, isNot(contains('provider')));
    expect(lookedUpReport.tags.keys, isNot(contains('model')));
  });
  test('disabled traces stay unwrapped no-ops', () {
    final writer = ModelFaultForwardingWriter(
      const NoopAgentTraceWriter(),
      () => throw StateError('sink must not be read'),
    );
    final trace = writer.open(runId: 'run-1');
    expect(trace, isA<NoopAgentRunTrace>());
    trace.record(
      AgentTraceKind.modelResult,
      status: AgentTraceStatus.error,
      faultCode: AgentFaultCode.http5xx,
    );
  });
}

final class _Writer implements AgentTraceWriter {
  int records = 0;

  @override
  AgentRunTrace open({
    required String runId,
    String? sessionId,
    String? conversationId,
    String? parentRunId,
  }) => _Trace(this);

  @override
  AgentRunTrace lookup(String runId) => _Trace(this);

  @override
  Future<void> close(String runId) async {}

  @override
  Future<void> flush() async {}
}

final class _Trace implements AgentRunTrace {
  _Trace(this._writer);

  final _Writer _writer;

  @override
  String get runId => 'run-1';

  @override
  bool get enabled => true;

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
  }) => _writer.records++;
}

final class _Sink implements AgentToolFaultSink {
  final faults = <AgentToolFault>[];

  @override
  void report(AgentToolFault fault) => faults.add(fault);
}
