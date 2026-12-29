// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/trace/agent_trace.dart';

void main() {
  test('a record survives a JSON round trip and omits null fields', () {
    final record = AgentTraceRecord(
      runId: 'run-1',
      seq: 3,
      at: DateTime.utc(2026, 10, 19, 12),
      elapsedMs: 1500,
      kind: AgentTraceKind.toolResult,
      conversationId: 'chat-1',
      status: AgentTraceStatus.timeout,
      name: 'web_extract',
      callId: 'call-7',
      durationMs: 10009,
      faultCode: 'timeout',
      data: const {'truncated': false, 'originalChars': 120},
    );

    final json = record.toJson();
    expect(json['v'], agentTraceSchemaVersion);
    expect(json.containsKey('sessionId'), isFalse);
    expect(json.containsKey('errorMessage'), isFalse);

    final back = AgentTraceRecord.fromJson(json);
    expect(back.toJson(), json);
  });

  test('unknown kinds and statuses read back as gap and null', () {
    final back = AgentTraceRecord.fromJson(const {
      'runId': 'run-1',
      'seq': 1,
      'at': '2026-10-19T12:00:00.000Z',
      'elapsedMs': 0,
      'kind': 'fromTheFuture',
      'status': 'maybe',
    });
    expect(back.kind, AgentTraceKind.gap);
    expect(back.status, isNull);
  });

  test('the no-op writer hands out traces that keep nothing', () async {
    const writer = NoopAgentTraceWriter();
    final trace = writer.open(runId: 'run-1');
    expect(trace.enabled, isFalse);
    trace.record(AgentTraceKind.runStarted);
    expect(writer.lookup('run-1').enabled, isFalse);
    expect(await const EmptyAgentTraceReader().forRun('run-1'), isEmpty);
  });
}
