// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final platform in ['ios', 'macos']) {
    test('$platform run hides inherited Sentry token from Flutter', () async {
      final fixtureRoot = Directory('build/test-apple-run-wrapper')
        ..createSync(recursive: true);
      final root = fixtureRoot.absolute.createTempSync('apple-run-wrapper-');
      addTearDown(() => root.deleteSync(recursive: true));
      final script = File('${root.path}/scripts/run_$platform.sh')
        ..createSync(recursive: true)
        ..writeAsStringSync(
          File('scripts/run_$platform.sh').readAsStringSync(),
        );
      final bin = Directory('${root.path}/bin')..createSync();
      final flutter = File('${bin.path}/flutter')
        ..writeAsStringSync('''#!/bin/bash
if [ -n "\${SENTRY_AUTH_TOKEN+set}" ]; then
  printf 'token inherited' > "${root.path}/flutter-token"
fi
printf '%s\\n' "\$@" > "${root.path}/flutter-args"
''');
      final xcrun = File('${bin.path}/xcrun')
        ..writeAsStringSync('''#!/bin/bash
if [ "\${5:-}" = -j ]; then
  printf '%s\\n' '{"devices":{"iOS":[{"name":"Fixture iPhone","udid":"fixture-id","isAvailable":true}]}}'
else
  printf '%s\\n' 'Fixture iPhone (fixture-id) (Booted)'
fi
''');
      for (final executable in [flutter, xcrun]) {
        final chmod = await Process.run('chmod', ['+x', executable.path]);
        expect(chmod.exitCode, 0);
      }

      final result = await Process.run(
        'bash',
        [
          script.path,
          if (platform == 'ios') ...['--device', 'Fixture iPhone'],
        ],
        environment: {
          'PATH': '${bin.path}:${Platform.environment['PATH']}',
          'SENTRY_AUTH_TOKEN': 'synthetic-sentinel',
        },
      );
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
      expect(File('${root.path}/flutter-args').existsSync(), isTrue);
      expect(File('${root.path}/flutter-token').existsSync(), isFalse);
    });
  }
}
