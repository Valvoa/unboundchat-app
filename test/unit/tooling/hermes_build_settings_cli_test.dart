// SPDX-License-Identifier: MIT
import '../../helpers/deployment_fixtures.dart';
import '../../helpers/public_copy.dart';

import 'dart:io';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';

void main() {
  setUp(
    () => BackendBuildProfile.debugSelectedOverride =
        DeploymentFixtures.production,
  );
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);
  late final Directory executableDirectory;
  late final String executablePath;

  setUpAll(() async {
    executableDirectory = (Directory('build/test')..createSync(recursive: true))
        .createTempSync('hermes-build-settings-cli-');
    if (isPublicCopy) {
      // The copy has no profiles at the default paths; the tool gets a folder
      // with the invented ones.
      for (final name in ['production', 'staging']) {
        File('${executableDirectory.path}/config/$name.json')
          ..createSync(recursive: true)
          ..writeAsStringSync(jsonEncode(DeploymentFixtures.values(name)));
      }
    }
    executablePath =
        '${executableDirectory.path}/resolve_hermes_build_settings'
        '${Platform.isWindows ? '.exe' : ''}';
    final compile = await Process.run('dart', [
      'compile',
      'exe',
      'tool/resolve_hermes_build_settings.dart',
      '-o',
      executablePath,
    ]);
    expect(
      compile.exitCode,
      0,
      reason:
          'CLI compile failed:\nstdout: ${compile.stdout}\nstderr: ${compile.stderr}',
    );
  });

  tearDownAll(() {
    executableDirectory.deleteSync(recursive: true);
  });

  Future<ProcessResult> runTool(List<String> arguments) {
    return Process.run(
      File(executablePath).absolute.path,
      arguments,
      workingDirectory: isPublicCopy ? executableDirectory.path : null,
    );
  }

  String exitDetails(ProcessResult result, String context) =>
      '$context exited ${result.exitCode}:\n'
      'stdout: ${result.stdout}\nstderr: ${result.stderr}';

  test(
    'defines-only output supports Apple without changing Android defaults',
    () async {
      for (final environment in ['off', 'production']) {
        for (final artifact in ['development', 'store']) {
          for (final guest in [null, false, true]) {
            final result = await runTool([
              '--environment=$environment',
              '--artifact=$artifact',
              '--dart-defines-only',
              if (guest != null) '--guest-admission=$guest',
            ]);
            expect(
              result.exitCode,
              0,
              reason: exitDetails(result, '$environment/$artifact'),
            );
            expect(
              result.stdout,
              '--dart-define-from-file=config/production.json\n'
              '${guest == true ? '--dart-define=UNBOUND_GUEST_ADMISSION=true\n' : ''}'
              '${environment == 'off' ? '--dart-define=UNBOUND_DISABLE_HERMES=true\n' : ''}',
            );
            expect(result.stderr, isEmpty);
          }
        }
      }
    },
  );

  test(
    'CLI covers the full environment and artifact matrix',
    () async {
      final cases =
          <({String environment, String artifact, List<String>? lines})>[
            for (final artifact in ['development', 'internal', 'store'])
              (
                environment: 'off',
                artifact: artifact,
                lines: const [
                  '--flavor',
                  'playPublic',
                  '--dart-define-from-file=config/production.json',
                  '--dart-define=UNBOUND_DISABLE_HERMES=true',
                ],
              ),
            for (final artifact in ['development', 'internal'])
              (environment: 'staging', artifact: artifact, lines: null),
            (environment: 'staging', artifact: 'store', lines: null),
            for (final artifact in ['development', 'store'])
              (
                environment: 'production',
                artifact: artifact,
                lines: const [
                  '--flavor',
                  'playPublic',
                  '--dart-define-from-file=config/production.json',
                ],
              ),
            (environment: 'production', artifact: 'internal', lines: null),
          ];

      for (final testCase in cases) {
        final result = await runTool([
          '--artifact=${testCase.artifact}',
          '--environment=${testCase.environment}',
        ]);
        final output = result.stdout as String;
        final error = result.stderr as String;

        if (testCase.lines case final expectedLines?) {
          expect(
            result.exitCode,
            0,
            reason: exitDetails(
              result,
              '${testCase.environment}/${testCase.artifact}',
            ),
          );
          expect(error, isEmpty);
          expect(output.trimRight().split('\n'), expectedLines);
        } else {
          expect(
            result.exitCode,
            2,
            reason: exitDetails(
              result,
              '${testCase.environment}/${testCase.artifact}',
            ),
          );
          expect(output, isEmpty, reason: 'rejected input emitted arguments');
          expect(error, startsWith('ERROR: '));
          expect(error.length, lessThanOrEqualTo(160));
        }
      }
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'CLI rejects missing unknown duplicate and malformed arguments',
    () async {
      final rejectedArguments = <List<String>>[
        for (final guestOptions in <List<String>>[
          ['--guest-admission=yes'],
          ['--guest-admission=True'],
          ['--guest-admission='],
          ['--guest-admission'],
          ['--guest-admission=true', '--guest-admission=false'],
          ['--guest-admission=false', '--guest-admission=false'],
        ])
          ['--environment=off', '--artifact=development', ...guestOptions],
        const [],
        const ['--environment=off'],
        const ['--artifact=development'],
        const [
          '--environment=off',
          '--artifact=development',
          '--dart-defines-only',
          '--dart-defines-only',
        ],
        const ['--environment=Off', '--artifact=development'],
        const ['--environment=off ', '--artifact=development'],
        const ['--environment=off', '--artifact=Store'],
        const [
          '--environment=off',
          '--environment=staging',
          '--artifact=development',
        ],
        const [
          '--environment=off',
          '--artifact=development',
          '--artifact=internal',
        ],
        const [
          '--environment=off',
          '--artifact=development',
          '--relay-url=do-not-repeat-this-value',
        ],
        const [
          '--environment=off',
          '--artifact=development',
          '--defines-file=do-not-repeat-this-value',
        ],
      ];

      for (final arguments in rejectedArguments) {
        final result = await runTool(arguments);
        final output = result.stdout as String;
        final error = result.stderr as String;

        expect(
          result.exitCode,
          2,
          reason: exitDetails(result, arguments.join(' ')),
        );
        expect(output, isEmpty, reason: 'rejected input emitted arguments');
        expect(error, startsWith('ERROR: '));
        expect(error, isNot(contains('do-not-repeat-this-value')));
        expect(error.length, lessThanOrEqualTo(160));
      }
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test('CLI profile errors do not echo file contents', () async {
    const canary = 'do-not-repeat-private-profile-value';
    final directory = Directory('build/test')..createSync(recursive: true);
    final profile = File('${directory.path}/malformed-backend-profile.json');
    profile.writeAsStringSync('{"$canary":');
    addTearDown(() {
      if (profile.existsSync()) profile.deleteSync();
    });

    final result = await runTool([
      '--environment=staging',
      '--artifact=internal',
      '--defines-file=${profile.absolute.path}',
    ]);
    final output = result.stdout as String;
    final error = result.stderr as String;

    expect(
      result.exitCode,
      2,
      reason: exitDetails(result, 'malformed profile'),
    );
    expect(output, isEmpty);
    expect(error, startsWith('ERROR: '));
    expect(error, isNot(contains(canary)));
    expect(error.length, lessThanOrEqualTo(160));
  });

  test('CLI rejects string booleans in a real JSON profile', () async {
    final values = <String, Object?>{
      ...DeploymentFixtures.values('staging'),
      BackendBuildProfileDefines.profile:
          BackendBuildProfile.internalStagingMarker,
      BackendBuildProfileDefines.hermesEnvironment: 'staging',
      BackendBuildProfileDefines.hermesRelayOrigin:
          DeploymentFixtures.internalStagingHermesRelayOrigin,
      BackendBuildProfileDefines.supabaseUrl:
          DeploymentFixtures.internalStagingSupabaseUrl,
      BackendBuildProfileDefines.supabasePublishableKey: 'synthetic-key',
      BackendBuildProfileDefines.firebaseProjectId:
          DeploymentFixtures.internalStagingFirebaseProjectId,
      BackendBuildProfileDefines.firebaseProjectNumber:
          DeploymentFixtures.internalStagingFirebaseProjectNumber,
      BackendBuildProfileDefines.firebaseAppId:
          DeploymentFixtures.internalStagingFirebaseAppId,
      BackendBuildProfileDefines.androidPackageName:
          DeploymentFixtures.internalStagingAndroidPackageName,
      BackendBuildProfileDefines.googleWebClientId:
          DeploymentFixtures.internalStagingGoogleWebClientId,
      BackendBuildProfileDefines.revenueCatEnabled: 'false',
      BackendBuildProfileDefines.sentryEnabled: 'false',
      BackendBuildProfileDefines.serverFreeTierEnabled: 'false',
    };
    final directory = Directory('build/test')..createSync(recursive: true);
    final profile = File('${directory.path}/string-switch-profile.json');
    profile.writeAsStringSync(jsonEncode(values));
    addTearDown(() {
      if (profile.existsSync()) profile.deleteSync();
    });

    final result = await runTool([
      '--environment=staging',
      '--artifact=internal',
      '--defines-file=${profile.absolute.path}',
    ]);

    expect(result.exitCode, 2, reason: exitDetails(result, 'string booleans'));
    expect(result.stdout, isEmpty);
    expect(result.stderr, 'ERROR: Build profile rejected: invalidFieldType.\n');
  });
}
