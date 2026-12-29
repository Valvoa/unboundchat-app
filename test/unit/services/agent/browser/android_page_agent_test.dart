// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../../../helpers/public_copy.dart';

void main() {
  final node = Platform.environment['UNBOUND_TEST_NODE'] ?? 'node';
  for (final scenario in ['payload-binding', 'validation-compat']) {
    test('page agent regression: $scenario', () async {
      final result = await Process.run(node, [
        'test/unit/services/agent/browser/android_page_agent_fixture.mjs',
        scenario,
      ]);
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
    });
  }
  test(
    'native dispatch acknowledges separately from the page result',
    () async {
      final result = await Process.run(node, [
        'test/unit/services/agent/browser/android_page_agent_fixture.mjs',
        'native-dispatch',
      ]);
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
      expect(result.stdout, contains('Native dispatch: all checks passed'));
    },
  );
  test(
    'JS actions keep cancelled input, caret and exact control values',
    () async {
      if (skipWithoutChromiumInPublicCopy()) return;
      final result = await Process.run(node, [
        'test/unit/services/agent/browser/android_page_agent_fixture.mjs',
        'actions',
      ]);
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
      expect(result.stdout, contains('JS actions: all checks passed'));
    },
  );
  test('httpbin form snapshot never fires form events or submit', () async {
    final result = await Process.run(node, [
      'test/unit/services/agent/browser/android_page_agent_fixture.mjs',
      'form',
    ]);
    expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
    expect(result.stdout, contains('Form snapshot: all checks passed'));
  });
  test('mock hit testing is independent of rectangle reads', () async {
    final result = await Process.run(node, [
      'test/unit/services/agent/browser/android_page_agent_fixture.mjs',
      'geometry',
    ]);
    expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
    expect(result.stdout, contains('independent hit testing'));
  });
  test(
    'native snapshot cost, checkout inputs and read-only late injection',
    () async {
      final result = await Process.run(node, [
        'test/unit/services/agent/browser/android_page_agent_fixture.mjs',
      ]);
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
      expect(result.stdout, contains('1000 fields; one form analysis'));
    },
  );
}
