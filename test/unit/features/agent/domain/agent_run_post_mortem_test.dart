// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/domain/agent_failure_taxonomy.dart';
import 'package:unboundchat/features/agent/domain/agent_run_post_mortem.dart';

void main() {
  group('AgentRunPostMortem', () {
    test('derives the ordered action mapping for every failure category', () {
      const expected = <AgentFailureCategory, List<AgentPostMortemAction>>{
        AgentFailureCategory.blockedLogin: [
          AgentPostMortemAction.connectAccount,
        ],
        AgentFailureCategory.captchaRequired: [
          AgentPostMortemAction.steerNextTime,
          AgentPostMortemAction.retry,
        ],
        AgentFailureCategory.missingInput: [AgentPostMortemAction.retry],
        AgentFailureCategory.unsupportedOperation: [
          AgentPostMortemAction.retry,
        ],
        AgentFailureCategory.ambiguousTarget: [AgentPostMortemAction.retry],
        AgentFailureCategory.permissionDenied: [AgentPostMortemAction.retry],
        AgentFailureCategory.scopeMissing: [
          AgentPostMortemAction.connectAccount,
        ],
        AgentFailureCategory.network: [
          AgentPostMortemAction.checkConnection,
          AgentPostMortemAction.retry,
        ],
        AgentFailureCategory.rateLimited: [
          AgentPostMortemAction.openModelSettings,
          AgentPostMortemAction.retry,
        ],
        AgentFailureCategory.confirmationRequired: [
          AgentPostMortemAction.steerNextTime,
          AgentPostMortemAction.retry,
        ],
        AgentFailureCategory.staleRevision: [AgentPostMortemAction.retry],
        AgentFailureCategory.interrupted: [AgentPostMortemAction.retry],
      };

      for (final entry in expected.entries) {
        final postMortem = AgentRunPostMortem.fromRun(
          _run(metadata: {'failureCategory': entry.key.jsonName}),
          const [],
        );
        expect(postMortem, isNotNull, reason: entry.key.jsonName);
        expect(
          postMortem!.recommendedActions,
          entry.value,
          reason: entry.key.jsonName,
        );
      }
    });

    test('parses only persisted-safe failure and progress parameters', () {
      final postMortem = AgentRunPostMortem.fromRun(
        _run(
          metadata: {
            'failureCategory': 'network',
            'statusReason': 'provider_error',
            'tierModelUsed': 'openai/gpt-5-mini',
          },
        ),
        [
          _step(
            id: 1,
            status: AgentRunStepStatus.completed,
            capability: 'agent_workspace_create_artifact',
          ),
          _step(
            id: 2,
            status: AgentRunStepStatus.failed,
            capability: 'agent_fetch_url',
            outputJson: jsonEncode({
              'safeResultFields': {'host': 'example.com'},
            }),
          ),
        ],
      );

      expect(postMortem, isNotNull);
      expect(postMortem!.category, AgentFailureCategory.network);
      expect(postMortem.statusReason, 'provider_error');
      expect(postMortem.failingCapability, 'agent_fetch_url');
      expect(postMortem.failingHost, 'example.com');
      expect(postMortem.modelUsed, 'openai/gpt-5-mini');
      expect(postMortem.stepsCompleted, 1);
      expect(postMortem.elapsed, const Duration(seconds: 12));
      expect(postMortem.artifactsWritten, 1);
    });

    test('iteration limit takes priority and retains its cap', () {
      final postMortem = AgentRunPostMortem.fromRun(
        _run(
          metadata: {
            'statusReason': 'tool_iteration_limit',
            'toolIterationLimitReached': true,
            'maxToolIterations': 20,
          },
        ),
        const [],
      );

      expect(postMortem!.toolIterationLimit, 20);
      expect(postMortem.recommendedActions, [
        AgentPostMortemAction.continueMoreSteps,
      ]);
    });

    test(
      'provider and model status reasons recommend model settings first',
      () {
        for (final reason in ['provider_error', 'model_unavailable']) {
          final postMortem = AgentRunPostMortem.fromRun(
            _run(
              metadata: {'failureCategory': 'network', 'statusReason': reason},
            ),
            const [],
          );
          expect(postMortem!.recommendedActions, [
            AgentPostMortemAction.openModelSettings,
            AgentPostMortemAction.retry,
          ]);
        }
      },
    );

    test(
      'recoverable interruption is actionable but cancellation is absent',
      () {
        final interrupted = AgentRunPostMortem.fromRun(
          _run(metadata: {'statusReason': 'interrupted', 'recoverable': true}),
          const [],
        );
        final cancelled = AgentRunPostMortem.fromRun(
          _run(status: AgentRunStatus.cancelled),
          const [],
        );

        expect(interrupted!.recommendedActions, [AgentPostMortemAction.retry]);
        expect(cancelled, isNull);
      },
    );

    test('connector-handled flag suppresses duplicate account action', () {
      final postMortem = AgentRunPostMortem.fromRun(
        _run(metadata: {'failureCategory': 'scope_missing'}),
        const [],
        connectorRecoveryHandled: true,
      );

      expect(postMortem!.connectorRecoveryHandled, isTrue);
      expect(postMortem.recommendedActions, isEmpty);
    });

    test('absent and malformed metadata fall back without leaking values', () {
      for (final metadata in <String?>[null, '', '{broken', '[]']) {
        final postMortem =
            AgentRunPostMortem.fromRun(_run(rawMetadata: metadata), [
              _step(
                id: 1,
                status: AgentRunStepStatus.failed,
                capability: 'unsafe capability with spaces',
                outputJson: '{broken',
              ),
            ]);
        expect(postMortem, isNotNull);
        expect(postMortem!.category, isNull);
        expect(postMortem.statusReason, isNull);
        expect(postMortem.failingCapability, isNull);
        expect(postMortem.failingHost, isNull);
        expect(postMortem.recommendedActions, [AgentPostMortemAction.retry]);
      }
    });

    test('completed and ordinary running runs have no post-mortem', () {
      expect(
        AgentRunPostMortem.fromRun(
          _run(status: AgentRunStatus.completed),
          const [],
        ),
        isNull,
      );
      expect(
        AgentRunPostMortem.fromRun(
          _run(status: AgentRunStatus.running),
          const [],
        ),
        isNull,
      );
    });
  });
}

AgentRun _run({
  AgentRunStatus status = AgentRunStatus.failed,
  Map<String, Object?>? metadata,
  String? rawMetadata,
}) {
  final created = DateTime.utc(2026, 7, 11, 12);
  return AgentRun(
    id: 1,
    title: 'Run',
    query: 'Request',
    runType: 'agent_orchestrator',
    status: status,
    metadata: rawMetadata ?? (metadata == null ? null : jsonEncode(metadata)),
    createdAt: created,
    updatedAt: created.add(const Duration(seconds: 6)),
    completedAt: created.add(const Duration(seconds: 12)),
    syncId: 'run-1',
    localRevision: 0,
    pendingSync: false,
    isDeleted: false,
  );
}

AgentRunStep _step({
  required int id,
  required AgentRunStepStatus status,
  required String capability,
  String? outputJson,
}) {
  final now = DateTime.utc(2026, 7, 11, 12);
  return AgentRunStep(
    id: id,
    runId: 1,
    stepIndex: id,
    title: 'Step $id',
    capability: capability,
    status: status,
    outputJson: outputJson,
    createdAt: now,
    updatedAt: now,
  );
}
