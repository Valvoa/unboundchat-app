// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('offline Play/FOSS Python boundary contracts', () async {
    final result = await Process.run(
      Platform.isWindows ? 'python' : 'python3',
      ['-m', 'unittest', 'test_build_flavor', 'test_check_foss_artifact'],
      workingDirectory: 'tool',
    );
    expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
    expect(result.stderr, contains('OK'));
  });
}
