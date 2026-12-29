// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/domain/agent_failure_taxonomy.dart';
import 'package:unboundchat/features/agent/domain/agent_live_trace.dart';
import 'package:unboundchat/features/agent/domain/agent_run_vitals.dart';

void main() {
  group('AgentRunVitals', () {
    test('parses bounded counts and metadata summaries', () {
      final run = _run(
        metadata: jsonEncode({
          'agentUsage': {
            'promptTokens': 120,
            'completionTokens': 30,
            'cost': 0.01,
            'searchCost': 0.002,
          },
          'agentSelfCheck': {'verdict': 'pass', 'unmetCount': 0},
          'failureCategory': 'network',
          'toolIterationsUsed': 18,
          'maxToolIterations': 20,
          'toolIterationLimitReached': true,
        }),
      );
      final vitals = AgentRunVitals.fromRun(run, [
        _step(id: 1, capability: 'delegate_task'),
        _step(id: 2, capability: 'agent_web_search'),
        _step(id: 3, capability: 'delegate_task'),
      ]);

      expect(vitals.elapsed, const Duration(seconds: 12));
      expect(vitals.stepCount, 3);
      expect(vitals.totalTokens, 150);
      expect(vitals.totalCost, closeTo(0.01, 0.000001));
      expect(vitals.selfCheckVerdict, AgentRunSelfCheckVerdict.pass);
      expect(vitals.failureCategory, AgentFailureCategory.network);
      expect(vitals.childRunCount, 2);
      expect(vitals.toolIterationsUsed, 18);
      expect(vitals.maxToolIterations, 20);
      expect(vitals.remainingToolIterations, 2);
      expect(vitals.toolIterationLimitReached, isTrue);
    });

    test('malformed and absent metadata safely produce empty values', () {
      for (final metadata in <String?>[null, '', '{bad json', '[]']) {
        final vitals = AgentRunVitals.fromRun(
          _run(metadata: metadata, completedBeforeStart: true),
          const [],
        );
        expect(vitals.elapsed, Duration.zero);
        expect(vitals.stepCount, 0);
        expect(vitals.totalTokens, 0);
        expect(vitals.totalCost, 0);
        expect(vitals.selfCheckVerdict, isNull);
        expect(vitals.failureCategory, isNull);
        expect(vitals.childRunCount, 0);
        expect(vitals.toolIterationsUsed, isNull);
        expect(vitals.maxToolIterations, isNull);
        expect(vitals.remainingToolIterations, isNull);
        expect(vitals.toolIterationLimitReached, isFalse);
      }
    });

    test('recognizes revise and ignores unknown self-check verdicts', () {
      final revised = AgentRunVitals.fromRun(
        _run(
          metadata: jsonEncode({
            'agentSelfCheck': {'verdict': 'revise', 'unmetCount': 2},
          }),
        ),
        const [],
      );
      final unknown = AgentRunVitals.fromRun(
        _run(
          metadata: jsonEncode({
            'agentSelfCheck': {'verdict': 'maybe'},
            'agentUsage': 'invalid',
          }),
        ),
        const [],
      );

      expect(revised.selfCheckVerdict, AgentRunSelfCheckVerdict.revise);
      expect(unknown.selfCheckVerdict, isNull);
      expect(unknown.totalTokens, 0);
    });
  });

  test('AgentRunStats counts browser landing web sources as sites visited', () {
    final now = DateTime.utc(2026, 7, 11, 12);
    final stats = AgentRunStats.fromRun(
      run: _run(),
      steps: const [],
      sources: [
        AgentRunSource(
          id: 1,
          runId: 1,
          url: 'https://example.com/pricing',
          sourceKind: AgentRunSourceKind.web,
          metadata: '{"source":"agent_browser"}',
          createdAt: now,
        ),
      ],
      workspaceFiles: const [],
    );

    expect(stats.sitesVisited, 1);
  });
}

AgentRun _run({String? metadata, bool completedBeforeStart = false}) {
  final created = DateTime.utc(2026, 7, 11, 12);
  return AgentRun(
    id: 1,
    title: 'Run',
    query: 'Request',
    runType: 'agent_orchestrator',
    status: AgentRunStatus.completed,
    metadata: metadata,
    createdAt: created,
    updatedAt: created.add(const Duration(seconds: 6)),
    completedAt: completedBeforeStart
        ? created.subtract(const Duration(seconds: 1))
        : created.add(const Duration(seconds: 12)),
    syncId: 'run-1',
    localRevision: 0,
    pendingSync: false,
    isDeleted: false,
  );
}

AgentRunStep _step({required int id, required String capability}) {
  final now = DateTime.utc(2026, 7, 11, 12);
  return AgentRunStep(
    id: id,
    runId: 1,
    stepIndex: id,
    title: 'Step $id',
    capability: capability,
    status: AgentRunStepStatus.completed,
    createdAt: now,
    updatedAt: now,
  );
}
