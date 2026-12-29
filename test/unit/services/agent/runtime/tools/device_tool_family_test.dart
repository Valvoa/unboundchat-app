// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/agent/runtime/contracts/turn_analytics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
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
  final calls = <(String, Map<String, Object?>)>[];
  @override
  Future<KernelInvocationResult> call(
    String kernelName,
    Map<String, Object?> arguments,
  ) async {
    calls.add((kernelName, arguments));
    return KernelInvocationResult(
      kernelName: kernelName,
      result: AgentCapabilityResult.ok({'ok': true}),
      purity: AgentCapabilityPurity.sideEffecting,
      dispatched: true,
    );
  }

  @override
  AgentPermissionDecision preview(
    String kernelName,
    Map<String, Object?> arguments,
  ) => AgentPermissionDecision.allow;
}

ToolInvocationContext _ctx(
  String name,
  Map<String, Object?> args,
  _Kernel kernel,
) => ToolInvocationContext(
  toolCallId: 'call',
  toolName: name,
  arguments: args,
  rawArguments: '{}',
  turn: _Turn(),
  kernel: kernel,
  state: _State(),
);

void main() {
  test(
    'reminder create, list and cancel use device kernel capabilities',
    () async {
      final kernel = _Kernel();
      const adapter = ReminderToolAdapter();
      await adapter.execute(
        _ctx('reminder', {
          'action': 'create',
          'title': 'Call home',
          'at': '2026-10-01T09:00:00+02:00',
        }, kernel),
      );
      expect(kernel.calls.last.$1, 'agent_schedule_reminder');
      expect(kernel.calls.last.$2['body'], '');

      await adapter.execute(_ctx('reminder', {'action': 'list'}, kernel));
      expect(kernel.calls.last.$1, 'agent_list_reminders');

      await adapter.execute(
        _ctx('reminder', {'action': 'cancel', 'reminder_id': 12}, kernel),
      );
      expect(kernel.calls.last.$1, 'agent_cancel_reminder');
      expect(kernel.calls.last.$2['reminder_id'], 12);
    },
  );

  test('send_notification supplies the required body', () async {
    final kernel = _Kernel();
    await const NotificationToolAdapter().execute(
      _ctx('send_notification', {'title': 'Done'}, kernel),
    );
    expect(kernel.calls.single.$1, 'agent_notify');
    expect(kernel.calls.single.$2['body'], '');
  });
}
