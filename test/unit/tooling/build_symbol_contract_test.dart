// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  const directReleaseBuildScripts = <String, int>{
    'scripts/build_macos.sh': 2,
    'scripts/build_ios.sh': 1,
    'scripts/build_windows.ps1': 1,
  };

  String script(String path) => File(path).readAsStringSync();

  // Apple wrappers run Flutter through `env -u SENTRY_AUTH_TOKEN` so the
  // native toolchain never inherits the Sentry token; the scrubbing prefix
  // must not hide the build from this contract.
  final directBuild = RegExp(
    r'^(?:env(?:\s+-u\s+[A-Za-z_][A-Za-z0-9_]*)+\s+)?flutter build ',
  );

  List<String> obfuscatedBuildInvocations(String source) {
    final lines = source.split('\n');
    final invocations = <String>[];

    for (var index = 0; index < lines.length; index++) {
      final line = lines[index];
      final startsDirectBuild = directBuild.hasMatch(line.trimLeft());
      final startsBuildArguments =
          line.trimLeft().startsWith(r'$FlutterBuildArgs = @(') &&
          source.contains('& flutter @FlutterBuildArgs');
      if (!startsDirectBuild && !startsBuildArguments) {
        continue;
      }

      final invocation = StringBuffer(line);
      if (startsDirectBuild) {
        while (lines[index].trimRight().endsWith(r'\')) {
          index++;
          invocation
            ..write('\n')
            ..write(lines[index]);
        }
      } else {
        while (lines[index].trim() != ')') {
          index++;
          invocation
            ..write('\n')
            ..write(lines[index]);
        }
      }
      invocations.add(invocation.toString());
    }

    return invocations
        .where((invocation) => invocation.contains('--obfuscate'))
        .toList();
  }

  bool hasMissingMapFailure(String source) {
    final shellFailure = RegExp(
      r'^[ \t]*(?:echo|Write-Host)\b[^\r\n]*obfuscation map[^\r\n]*'
      r'\r?\n[ \t]*exit 1\b',
      caseSensitive: false,
      multiLine: true,
    );
    final powerShellFailure = RegExp(
      r'^[ \t]*throw\b[^\r\n]*obfuscation map',
      caseSensitive: false,
      multiLine: true,
    );
    return shellFailure.hasMatch(source) || powerShellFailure.hasMatch(source);
  }

  test(
    'every obfuscated release build saves split debug information and a map',
    () {
      for (final entry in directReleaseBuildScripts.entries) {
        final invocations = obfuscatedBuildInvocations(script(entry.key));

        expect(
          invocations,
          hasLength(entry.value),
          reason:
              '${entry.key} must expose every obfuscated build to this test',
        );
        for (var index = 0; index < invocations.length; index++) {
          final invocation = invocations[index];
          expect(
            invocation,
            contains('--split-debug-info'),
            reason: '${entry.key} obfuscated build ${index + 1}',
          );
          expect(
            invocation,
            contains('--save-obfuscation-map'),
            reason: '${entry.key} obfuscated build ${index + 1}',
          );
        }
      }
    },
  );

  test(
    'every release build script fails when its obfuscation map is missing',
    () {
      for (final path in directReleaseBuildScripts.keys) {
        expect(
          hasMissingMapFailure(script(path)),
          isTrue,
          reason:
              '$path must name the missing obfuscation map and stop the build',
        );
      }
    },
  );

  test(
    'every release build script uses the canonical obfuscation map filename',
    () {
      for (final path in directReleaseBuildScripts.keys) {
        final filenames = RegExp(
          r'obfuscation[._-][A-Za-z0-9._-]*\.json',
        ).allMatches(script(path)).map((match) => match.group(0)).toList();

        expect(filenames, isNotEmpty, reason: '$path must name its map file');
        expect(
          filenames,
          everyElement(equals('obfuscation.map.json')),
          reason: '$path must use the canonical map filename',
        );
      }
    },
  );

  test(
    'Windows Hermes selection accepts only public environments with off default',
    () {
      final wrapper = script('scripts/build_windows.ps1');
      final parameter = RegExp(
        r'\[ValidateSet\(([^)]+)\)\]\s*'
        r'\[string\]\$HermesEnvironment\s*=\s*"([^"]+)"',
      ).firstMatch(wrapper);
      expect(
        parameter,
        isNotNull,
        reason:
            'PowerShell must reject unsupported selections during parameter binding',
      );
      final accepted = RegExp(
        r'"([^"]+)"',
      ).allMatches(parameter!.group(1)!).map((match) => match.group(1)).toSet();
      expect(accepted, {'off', 'production'});
      expect(parameter.group(2), 'off');
      expect(
        wrapper,
        contains(r'$HermesEnvironment = $HermesEnvironment.ToLowerInvariant()'),
      );
      expect(accepted, isNot(contains('staging')));
      expect(accepted, isNot(contains('unknown')));
    },
  );

  test(
    'Windows forwards Hermes selection in the actual obfuscated build argv',
    () {
      final invocation = obfuscatedBuildInvocations(
        script('scripts/build_windows.ps1'),
      ).single;
      expect(
        invocation,
        contains(r'"--dart-define-from-file=config/production.json"'),
      );
      expect(invocation, contains(r'"--dart-define=STORE_BUILD=true"'));
      expect(
        invocation,
        contains(r'"--dart-define=UNBOUND_AI_SAFETY_POLICY=store"'),
      );
      final source = script('scripts/build_windows.ps1');
      expect(source, contains(r"if ($HermesEnvironment -eq 'off')"));
      expect(
        source,
        contains(
          r'$FlutterBuildArgs += "--dart-define=UNBOUND_DISABLE_HERMES=true"',
        ),
      );
      expect(
        invocation,
        isNot(contains('--flavor')),
        reason: 'Android flavor selection is not a Windows build argument',
      );
    },
  );

  test('Android PowerShell delegates symbol-safe builds to the Dart tool', () {
    final wrapper = script('scripts/build_android.ps1');

    expect(wrapper, contains('tool/build_android.dart'));
    expect(wrapper, isNot(contains('flutter build')));
    expect(wrapper, isNot(contains('--obfuscate')));
  });

  test(
    'Store MSIX uses the Windows build output without a second compile path',
    () {
      expect(File('scripts/build_msix.ps1').existsSync(), isFalse);
      final wrapper = script('scripts/build_windows.ps1');
      expect(wrapper, contains('dart run msix:create --build-windows false'));
    },
  );
}
