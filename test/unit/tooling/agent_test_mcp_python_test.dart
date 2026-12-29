// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('offline agent-test MCP Python contracts', () async {
    final result = await Process.run(
      Platform.isWindows ? 'python' : 'python3',
      [
        '-B',
        '-m',
        'unittest',
        'discover',
        '-s',
        'test/unit/tooling/agent_test_mcp',
        '-v',
      ],
    );
    expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
    expect(result.stderr, contains('OK'));
  });
}
