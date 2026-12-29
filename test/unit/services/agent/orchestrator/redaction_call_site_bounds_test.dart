// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/agent_orchestrator_service.dart';

const _timingBudget = Duration(seconds: 5);

String _repeat(String value, int count) => List.filled(count, value).join();

T _expectFast<T>(T Function() action) {
  final stopwatch = Stopwatch()..start();
  final result = action();
  stopwatch.stop();
  expect(stopwatch.elapsed, lessThan(_timingBudget));
  return result;
}

void main() {
  final pathologicalInput = _repeat('A1', 100000);

  test('live trace redacts only a bounded prefix before keeping 500 chars', () {
    final output = _expectFast(
      () => safeAgentLiveTraceStringForTesting(pathologicalInput),
    );

    expect(output, endsWith('...'));
    expect(output.substring(0, output.length - 3), hasLength(500));
  });

  test('error message bounds redaction before keeping 300 chars', () {
    final output = _expectFast(
      () => safeAgentErrorMessageForTesting(pathologicalInput),
    );

    expect(output, isNotNull);
    expect(output, endsWith('...[truncated]'));
    expect(output!.substring(0, 300), hasLength(300));
    expect(output, hasLength(314));
  });

  test('call-site margin catches a secret crossing the retained boundary', () {
    final secret = _repeat('Ab1', 30);
    final input = '${_repeat('x', 480)}:$secret:${_repeat('y', 200000)}';

    final output = safeAgentLiveTraceStringForTesting(input);

    expect(output, isNot(contains(_repeat('Ab1', 6))));
  });
}
