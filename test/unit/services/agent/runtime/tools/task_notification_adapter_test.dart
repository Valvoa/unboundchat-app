// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/agent/runtime/contracts/turn_analytics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/tasks/data/tasks_repository.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/tools/device/device_tool_family.dart';

class _Turn extends Fake implements RuntimeTurnScope {
  @override
  TurnAnalytics? get analytics => null;
}

class _State extends Fake implements ToolAdapterState {}

class _Kernel implements KernelInvoker {
  final calls = <String>[];
  KernelInvocationResult? first;
  @override
  Future<KernelInvocationResult> call(
    String name,
    Map<String, Object?> args,
  ) async {
    calls.add(name);
    return calls.length == 1 && first != null
        ? first!
        : KernelInvocationResult(
            kernelName: name,
            result: AgentCapabilityResult.ok({'success': true}),
            purity: AgentCapabilityPurity.sideEffecting,
            dispatched: true,
          );
  }

  @override
  AgentPermissionDecision preview(String n, Map<String, Object?> a) =>
      AgentPermissionDecision.allow;
}

KernelInvocationResult _condition({
  bool dispatched = true,
  String name = 'v2_tasks',
  bool typed = true,
}) => KernelInvocationResult(
  kernelName: name,
  result: AgentCapabilityResult(
    error: taskNotificationAuthorityRequired,
    data: {if (typed) 'error_type': taskNotificationAuthorityRequired},
  ),
  purity: AgentCapabilityPurity.sideEffecting,
  dispatched: dispatched,
);
ToolInvocationContext _ctx(_Kernel k, {bool remind = false}) =>
    ToolInvocationContext(
      toolCallId: 'native-call',
      toolName: 'tasks',
      arguments: {
        'operations': [
          {
            'action': 'update',
            'id': 'native-task',
            'title': 'changed',
            if (remind) 'remind': true,
          },
        ],
      },
      rawArguments: '{}',
      turn: _Turn(),
      kernel: k,
      state: _State(),
    );
void main() {
  test('explicit reminder preview requires compound capability', () {
    const adapter = TasksToolAdapter();
    expect(
      adapter.preview(_ctx(_Kernel(), remind: true)).single.kernelName,
      'v2_tasks_with_notifications',
    );
  });
  test(
    'only dispatched typed native memory-write admission may escalate',
    () async {
      const adapter = TasksToolAdapter();
      final positive = _Kernel()..first = _condition();
      await adapter.execute(_ctx(positive));
      expect(positive.calls, ['v2_tasks', 'v2_tasks_with_notifications']);
      for (final condition in [
        _condition(dispatched: false),
        _condition(name: 'other'),
        _condition(typed: false),
      ]) {
        final negative = _Kernel()..first = condition;
        await adapter.execute(_ctx(negative));
        expect(negative.calls, ['v2_tasks']);
      }
    },
  );
  test(
    'restart of first native admission can continue once to compound call',
    () async {
      final k = _Kernel();
      await const TasksToolAdapter().completeAfterRestart(
        _ctx(k),
        pausedInvocationIndex: 0,
        pausedResult: _condition(),
        earlierInvocationResults: [],
      );
      expect(k.calls, ['v2_tasks_with_notifications']);
    },
  );
  test(
    'restart of committed first or secondary result never duplicates writes',
    () async {
      for (final name in ['v2_tasks', 'v2_tasks_with_notifications']) {
        final k = _Kernel();
        await const TasksToolAdapter().completeAfterRestart(
          _ctx(k),
          pausedInvocationIndex: name == 'v2_tasks' ? 0 : 1,
          pausedResult: KernelInvocationResult(
            kernelName: name,
            result: AgentCapabilityResult.ok({'success': true}),
            purity: AgentCapabilityPurity.sideEffecting,
            dispatched: true,
          ),
          earlierInvocationResults: [],
        );
        expect(k.calls, isEmpty);
      }
    },
  );
}
