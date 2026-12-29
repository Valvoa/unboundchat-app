// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'hosted diagnostics and failure summaries retain content-free evidence',
    () async {
      final result = await Process.run(
        Platform.isWindows ? 'python' : 'python3',
        ['-B', '-m', 'unittest', 'test_diagnostics', 'test_hosted'],
        workingDirectory: 'test/cross_stack',
      );
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
      expect(result.stderr, contains('OK'));
    },
  );
}
