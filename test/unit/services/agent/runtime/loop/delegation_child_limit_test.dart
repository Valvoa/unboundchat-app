// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_guardrails.dart';

void main() {
  test('one batch cannot reserve fifty-one actual children', () {
    final guard = ToolCallGuardrailController(hardStopEnabled: false);
    final decision = guard.beforeCall('delegate_task', {
      'tasks': List.generate(51, (i) => {'goal': 'Synthetic child $i'}),
    });
    expect(decision.blocked, isTrue);
    expect(decision.notice, contains('51'));
  });

  test('child reservations accumulate across multi-child batches', () {
    final guard = ToolCallGuardrailController(hardStopEnabled: false);
    Map<String, Object?> tasks(int count) => {
      'tasks': List.generate(count, (i) => {'goal': 'Synthetic child $i'}),
    };
    expect(guard.beforeCall('delegate_task', tasks(30)).blocked, isFalse);
    expect(guard.beforeCall('delegate_task', tasks(20)).blocked, isFalse);
    final refused = guard.beforeCall('delegate_task', tasks(1));
    expect(refused.blocked, isTrue);
    expect(refused.notice, contains('1'));
  });
}
