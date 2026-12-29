// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_run_visibility.dart';

void main() {
  group('runtimeV2InboxVisibility (D15)', () {
    RuntimeV2RunVisibility visibility(
      String runType,
      String status,
      Map<String, dynamic> metadata,
    ) => runtimeV2InboxVisibility(
      runType: runType,
      status: status,
      metadata: metadata,
    );

    test('legacy runs are untouched', () {
      expect(
        visibility('agent_orchestrator', 'completed', const {}),
        RuntimeV2RunVisibility.shown,
      );
    });

    test('a completed plain answer is not an inbox entry', () {
      expect(
        visibility('agent_v2', 'completed', const {
          'agentRuntimeVersion': 2,
          'v2ToolCallCount': 0,
        }),
        RuntimeV2RunVisibility.hidden,
      );
      expect(
        visibility('agent_v2', 'completed', const {'v2ToolCallCount': 3}),
        RuntimeV2RunVisibility.shown,
      );
    });

    test('live and cut-short turns fall back to their steps', () {
      for (final status in ['running', 'failed', 'cancelled']) {
        expect(
          visibility('agent_v2', status, const {'v2ToolCallCount': 0}),
          RuntimeV2RunVisibility.shownWhenStepsExist,
        );
      }
    });

    test('background learning runs are receipts, not inbox entries', () {
      expect(
        visibility('agent_v2_review', 'completed', const {
          'v2ToolCallCount': 2,
        }),
        RuntimeV2RunVisibility.hidden,
      );
      expect(
        visibility('agent_v2_curator', 'running', const {}),
        RuntimeV2RunVisibility.hidden,
      );
    });
  });

  group('runtimeV2RunMayNotify (§5.2)', () {
    test('only v2 turns that used tools notify on finish', () {
      expect(
        runtimeV2RunMayNotify(
          runType: 'agent_v2',
          metadata: const {'v2ToolCallCount': 0},
          finished: true,
        ),
        isFalse,
      );
      expect(
        runtimeV2RunMayNotify(
          runType: 'agent_v2',
          metadata: const {'v2ToolCallCount': 1},
          finished: true,
        ),
        isTrue,
      );
      expect(
        runtimeV2RunMayNotify(
          runType: 'research',
          metadata: const {},
          finished: true,
        ),
        isTrue,
      );
    });

    test('background learning never notifies', () {
      expect(
        runtimeV2RunMayNotify(
          runType: 'agent_v2_review',
          metadata: const {'v2ToolCallCount': 3},
          finished: false,
        ),
        isFalse,
      );
    });
  });
}
