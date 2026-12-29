// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  final powershell = Platform.isWindows
      ? '${Platform.environment['SystemRoot'] ?? r'C:\Windows'}'
            r'\System32\WindowsPowerShell\v1.0\powershell.exe'
      : '/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe';
  final available = File(powershell).existsSync();

  for (final scenario in [
    'bootstrap',
    'plugin-nonzero',
    'pub-failure',
    'missing-cli',
    'cached',
    'system',
    'invoke-success',
    'invoke-failure',
  ]) {
    test(
      'PowerShell helper preserves its return contract: $scenario',
      () async {
        var script = File(
          'test/unit/tooling/sentry_cli_test.ps1',
        ).absolute.path;
        if (!Platform.isWindows) {
          final converted = await Process.run('wslpath', ['-w', script]);
          expect(converted.exitCode, 0, reason: '${converted.stderr}');
          script = (converted.stdout as String).trim();
        }
        final result = await Process.run(powershell, [
          '-NoProfile',
          '-NonInteractive',
          '-ExecutionPolicy',
          'Bypass',
          '-File',
          script,
          '-Scenario',
          scenario,
        ]);
        expect(
          result.exitCode,
          0,
          reason: '${result.stdout}\n${result.stderr}',
        );
        expect(result.stdout, contains('PASS $scenario'));
        if (scenario == 'bootstrap' || scenario == 'plugin-nonzero') {
          expect(result.stdout, contains('fake dart pub get output'));
          expect(result.stdout, contains('fake dart plugin output'));
        }
        if (scenario.startsWith('invoke-')) {
          expect(result.stdout, contains('fake native output'));
        }
      },
      skip: available
          ? false
          : 'Windows PowerShell powershell.exe is unavailable on this host '
                '(including the WSL Windows installation).',
    );
  }
}
