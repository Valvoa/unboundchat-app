// SPDX-License-Identifier: MIT
import 'package:unboundchat/core/config/backend_build_profile.dart';
import '../../helpers/deployment_fixtures.dart';
import '../../helpers/public_copy.dart';

import 'dart:io';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/hermes_build_settings.dart';

import '../../../tool/build_linux.dart' as linux;
import '../../../tool/release_inputs.dart';

void main() {
  for (final (failPackaging, skipUpload) in [
    (false, false),
    (true, false),
    (false, true),
  ]) {
    test(
      skipUpload
          ? 'Linux --no-symbol-upload still builds and packages without Sentry'
          : 'Linux main retains selected inputs through ${failPackaging ? 'failed' : 'successful'} packaging',
      () async {
        final root = Directory.systemTemp.createTempSync('linux-lifecycle-');
        addTearDown(() => root.deleteSync(recursive: true));
        void write(String name, String bytes) {
          final file = File('${root.path}/$name');
          file.parent.createSync(recursive: true);
          file.writeAsStringSync(bytes);
        }

        write('pubspec.yaml', 'version: 1.2.3+4');
        write(
          'config/production.json',
          jsonEncode(DeploymentFixtures.values('production')),
        );
        write('sdk/bin/flutter', 'fixture');
        write('.flutter-version', '3.44.5');
        write(
          'tool/release_toolchain_pins.json',
          jsonEncode({
            'flutter_version': '3.44.5',
            'framework_revision': 'a' * 40,
          }),
        );
        if (!skipUpload) {
          write(
            'scripts/.sentryconfig',
            'SENTRY_ORG=fixture\nSENTRY_PROJECT=fixture\nSENTRY_AUTH_TOKEN=fixture\n',
          );
          write('sentry-cli', 'fixture');
        }
        ReleaseInputs? inputs;
        var uploads = 0;
        var packages = 0;
        final proc = Directory('${root.path}/proc')..createSync();
        final files = _CacheProcessFiles(proc.path);
        Future<ReleaseInputs> prepare(String projectRoot, String sdk) =>
            prepareReleaseInputs(
              files: files,
              projectRoot: projectRoot,
              sdk: sdk,
              stage: Directory('$projectRoot/build/release-inputs'),
              processRunner:
                  (
                    command,
                    args, {
                    required workingDirectory,
                    required environment,
                  }) async {
                    if (command == 'git') {
                      return ProcessResult(
                        0,
                        0,
                        args.contains('HEAD') ? 'a' * 40 : '',
                        '',
                      );
                    }
                    final pkg = Directory('${environment['PUB_CACHE']}/pkg')
                      ..createSync();
                    write(
                      '.dart_tool/package_config.json',
                      jsonEncode({
                        'packages': [
                          {'name': 'pkg', 'rootUri': pkg.uri.toString()},
                        ],
                      }),
                    );
                    return ProcessResult(0, 0, '', '');
                  },
            );
        final completion = linux.main(
          ['--release', if (skipUpload) '--no-symbol-upload'],
          projectRoot: root.path,
          flutterSdk: '${root.path}/sdk',
          environment: {
            'UNBOUND_RELEASE_ORCHESTRATED': '1',
            'SENTRY_CLI': '${root.path}/sentry-cli',
            'GOOGLE_CONNECTOR_DESKTOP_CLIENT_ID':
                '123456789-fixturedesktop.apps.googleusercontent.com',
          },
          releaseInputsPreparer: (root, sdk) async =>
              inputs = await prepare(root, sdk),
          processRunner:
              (
                command,
                args, {
                required workingDirectory,
                required environment,
              }) async {
                expect(inputs, isNotNull);
                expect(inputs!.cache.existsSync(), isTrue);
                expect(environment['PUB_CACHE'], inputs!.pubCache);
                if (args.contains('--obfuscate')) {
                  write('build/symbols/linux/obfuscation-map.json', '{}');
                  write('build/symbols/linux/app.symbols', 'symbols');
                  Directory(
                    '${root.path}/build/linux/x64/release/bundle',
                  ).createSync(recursive: true);
                }
                if (command == '${root.path}/sentry-cli') {
                  expect(args.take(6), [
                    'debug-files',
                    'upload',
                    '--org',
                    'fixture',
                    '--project',
                    'fixture',
                  ]);
                  uploads++;
                }
                if (args.contains(
                  'tool/linux_packaging/collect_libraries.py',
                )) {
                  Directory(
                    args[args.indexOf('--output') + 1],
                  ).createSync(recursive: true);
                }
                if (args.first == 'tool/linux_packaging/package.py' &&
                    args.contains('--deb')) {
                  packages++;
                  if (failPackaging) {
                    return ProcessResult(
                      0,
                      17,
                      '',
                      'fixture packaging failure',
                    );
                  }
                  File(
                    '${args[args.indexOf('--output') + 1]}/fixture.AppImage',
                  ).writeAsStringSync('artifact');
                }
                return ProcessResult(0, 0, '', '');
              },
        );
        if (failPackaging) {
          await expectLater(completion, throwsStateError);
        } else {
          await completion;
        }
        expect(uploads, skipUpload ? 0 : 1);
        expect(packages, 1);
        expect(inputs!.cache.existsSync(), isTrue);
        expect(
          Directory(
            '${root.path}/releases/v1.2.3/linux/release-4',
          ).existsSync(),
          !failPackaging,
        );
        expect(
          Directory(
            '${root.path}/build',
          ).listSync().where((e) => e.path.contains('linux-browser-')),
          isEmpty,
        );
        await inputs!.releaseCheckoutForTesting();
        if (Platform.isLinux) {
          final uncertainProcess = Directory('${proc.path}/123')..createSync();
          final kept = await prepare(root.path, '${root.path}/sdk');
          expect(inputs!.cache.existsSync(), isTrue);
          expect(
            files.messages.single,
            allOf(contains(inputs!.pubCache), contains('in-use check failed')),
          );
          await kept.releaseCheckoutForTesting();
          uncertainProcess.deleteSync();
        }
        final next = await prepare(root.path, '${root.path}/sdk');
        addTearDown(next.dispose);
        expect(inputs!.cache.existsSync(), isFalse);
        expect(next.cache.existsSync(), isTrue);
      },
    );
  }

  test(
    'release containers mount and select only the private pub cache',
    () async {
      final calls = <List<String>>[];
      Future<void> record(String _, List<String> args) async => calls.add(args);
      await linux.runLinuxNativeContracts(
        podman: 'podman',
        flutter: '/sdk',
        pubCache: '/stage/private-pub',
        root: '/source',
        run: record,
      );
      await linux.runLinuxFlutterBuild(
        selection: _selection(['--release']),
        podman: 'podman',
        flutter: '/sdk',
        pubCache: '/stage/private-pub',
        root: '/source',
        browserBundle: '/browser',
        symbols: '/symbols',
        run: record,
      );
      for (final args in calls) {
        expect(args, contains('PUB_CACHE=/stage/private-pub'));
        expect(
          args.any(
            (arg) => arg.startsWith('/stage/private-pub:/stage/private-pub'),
          ),
          isTrue,
        );
      }
      expect(calls.last, contains('--no-pub'));
    },
  );

  test(
    'Linux package selector completeness and private writers',
    () async {
      final result = await Process.run('python3', [
        '-B',
        '-m',
        'unittest',
        'discover',
        '-s',
        'tool/ci',
        '-p',
        'test_linux_package.py',
      ]);
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
      expect(result.stderr, contains('OK'));
    },
    skip: !Platform.isLinux,
  );

  test('private toolchain identity reaches every container stage', () async {
    final calls = <List<String>>[];
    Future<void> record(String _, List<String> args) async => calls.add(args);
    await linux.runLinuxNativeContracts(
      toolchainImage: 'localhost/private:attempt',
      podman: 'podman',
      flutter: '/flutter',
      pubCache: '/pub',
      root: '/source',
      run: record,
    );
    await linux.runLinuxFlutterBuild(
      toolchainImage: 'localhost/private:attempt',
      selection: _selection(['--debug']),
      podman: 'podman',
      flutter: '/flutter',
      pubCache: '/pub',
      root: '/source',
      browserBundle: '/browser',
      symbols: '/symbols',
      run: record,
    );
    await linux.runLinuxLibraryCollection(
      toolchainImage: 'localhost/private:attempt',
      podman: 'podman',
      root: '/source',
      bundle: '/bundle',
      libraries: '/archive/libraries',
      run: record,
    );
    expect(calls, hasLength(3));
    for (final args in calls) {
      expect(args, contains('localhost/private:attempt'));
      expect(args, isNot(contains(linux.defaultLinuxToolchainImage)));
      expect(args, contains('--rm'));
    }
  });

  for (final pending in [
    '/source/build/linux/.linux-package-fixture',
    '/runner-temp/unboundchat-linux-41898870642-1/v1.5.219/linux/.linux-package-fixture',
  ]) {
    test('library collection mounts its staging directory $pending', () async {
      final calls = <(String, List<String>)>[];
      await linux.runLinuxLibraryCollection(
        podman: '/tools/podman',
        root: '/source',
        bundle: '/source/build/linux/x64/debug/bundle',
        libraries: '$pending/appimage-libraries',
        run: (command, args) async => calls.add((command, args)),
      );
      final (command, argv) = calls.single;
      expect(command, '/tools/podman');
      expect(argv, contains('$pending:$pending'));
      expect(argv, contains('/source:/source'));
      expect(argv, containsAll(['--network=none', '--pull=never', '--cpus=2']));
      expect(argv.sublist(argv.length - 7), [
        'localhost/unboundchat-linux-toolchain:24.04',
        'python3',
        'tool/linux_packaging/collect_libraries.py',
        '--bundle',
        '/source/build/linux/x64/debug/bundle',
        '--output',
        '$pending/appimage-libraries',
      ]);
    });
  }

  test('library collection propagates container failures', () async {
    await expectLater(
      linux.runLinuxLibraryCollection(
        podman: 'podman',
        root: '/source',
        bundle: '/source/bundle',
        libraries: '/runner-temp/staging/appimage-libraries',
        run: (_, _) async => throw StateError('library_collection_failed'),
      ),
      throwsStateError,
    );
  });

  test('prepared bundle identity cannot relabel another build', () {
    linux.validateLinuxBundleVersion(
      '{"version":"1.5.219","build_number":"604"}',
      '1.5.219+604',
    );
    for (final identity in [
      '{"version":"1.5.218","build_number":"603"}',
      '{"version":"1.5.219","build_number":"603"}',
      '{}',
      '[]',
      'invalid',
    ]) {
      expect(
        () => linux.validateLinuxBundleVersion(identity, '1.5.219+604'),
        throwsFormatException,
      );
    }
  });

  test(
    'Ubuntu verifies the Sentry Native pin before running Flutter',
    () async {
      final calls = <List<String>>[];
      await linux.runLinuxFlutterBuild(
        selection: _selection(['--release']),
        podman: 'podman',
        flutter: '/flutter',
        pubCache: '/cache',
        root: '/source',
        browserBundle: '/browser',
        symbols: '/symbols',
        run: (_, args) async => calls.add(args),
      );

      final args = calls.single;
      expect(args, containsAllInOrder(['bash', '-ec', '/flutter/bin/flutter']));
      final script = args[args.indexOf('-ec') + 1];
      expect(script, contains('export UNBOUND_SENTRY_NATIVE_SOURCE='));
      expect(
        script,
        stringContainsInOrder([
          'tool/linux/verify_sentry_native.py',
          r'"$UNBOUND_SENTRY_NATIVE_SOURCE"',
          'sentry-native.txt',
          r'exec "$@"',
        ]),
      );
      expect(
        args,
        containsAllInOrder(['/flutter/bin/flutter', 'build', 'linux']),
      );
    },
  );

  test('local packaging is offline, no-pub and diagnostic only', () async {
    final selection = _selection(['--debug', '--local-packages']);
    final calls = <List<String>>[];
    await linux.runLinuxFlutterBuild(
      selection: selection,
      podman: 'podman',
      flutter: '/flutter',
      pubCache: '/cache',
      root: '/source',
      browserBundle: '/browser',
      symbols: '/symbols',
      run: (_, args) async => calls.add(args),
    );
    expect(
      calls.single,
      containsAll([
        '--network=none',
        '--pull=never',
        '--no-pub',
        'CMAKE_BUILD_PARALLEL_LEVEL=2',
      ]),
    );
    for (final args in [
      ['--release', '--local-packages'],
      ['--debug', '--local-packages', '--local-packages'],
    ]) {
      expect(() => _selection(args), throwsFormatException);
    }
  });

  test(
    'native storage contracts run offline in the package toolchain',
    () async {
      final calls = <(String, List<String>)>[];
      await linux.runLinuxNativeContracts(
        podman: '/tools/podman',
        flutter: '/tools/flutter',
        pubCache: '/cache/pub',
        root: '/source',
        run: (command, arguments) async => calls.add((command, arguments)),
      );
      final (command, argv) = calls.single;
      expect(command, '/tools/podman');
      expect(argv, containsAll(['--pull=never', '--network=none', '--cpus=2']));
      expect(argv, contains('/tools/flutter:/tools/flutter:ro'));
      expect(argv, contains('/cache/pub:/cache/pub:ro'));
      expect(argv, contains('/source:/source'));
      expect(argv.sublist(argv.length - 3), [
        'localhost/unboundchat-linux-toolchain:24.04',
        'python3',
        'tool/linux/native_tests/test_secure_storage_async.py',
      ]);
      await expectLater(
        linux.runLinuxNativeContracts(
          podman: '/tools/podman',
          flutter: '/tools/flutter',
          pubCache: '/cache/pub',
          root: '/source',
          run: (_, _) async => throw StateError('native_contract_failed'),
        ),
        throwsStateError,
      );
    },
  );

  final publicKeys = jsonEncode({
    'synthetic-v1': base64UrlEncode(List.filled(32, 1)).replaceAll('=', ''),
  });
  test(
    'Linux validates optional operator-supplied grant verification keys',
    () {
      for (final raw in ['', '{}', '{invalid', '{"key":"private-canary"}']) {
        expect(
          () => linux.linuxCloudGrantPublicKeys(
            definesJson: '{}',
            environmentValue: raw,
          ),
          throwsA(
            isA<FormatException>().having(
              (error) => error.message,
              'safe configuration error',
              allOf(
                contains('UNBOUND_CLOUD_GRANT_PUBLIC_KEYS'),
                isNot(contains('private-canary')),
              ),
            ),
          ),
        );
      }
      expect(linux.linuxCloudGrantPublicKeys(definesJson: '{}'), isNull);
      expect(
        linux.linuxCloudGrantPublicKeys(
          definesJson: jsonEncode({
            linux.cloudGrantPublicKeysDefine: publicKeys,
          }),
        ),
        publicKeys,
      );
      expect(
        linux.linuxCloudGrantPublicKeys(
          definesJson: '{}',
          environmentValue: publicKeys,
        ),
        publicKeys,
      );
      expect(
        linux.linuxCloudGrantPublicKeys(
          definesJson: jsonEncode({
            linux.cloudGrantPublicKeysDefine: '{invalid',
          }),
          environmentValue: publicKeys,
        ),
        publicKeys,
      );
    },
  );

  test(
    'Linux separates grant keys without weakening backend profile checks',
    () {
      final values = DeploymentFixtures.values('production')
        ..[linux.cloudGrantPublicKeysDefine] = publicKeys;
      expect(
        linux.linuxBackendBuildProfile(jsonEncode(values)).isConfigured,
        true,
      );
      values['UNEXPECTED_DEFINE'] = 'synthetic';
      expect(
        () => linux.linuxBackendBuildProfile(jsonEncode(values)),
        throwsA(isA<BackendBuildProfileException>()),
      );
    },
  );

  test(
    'Linux release forwards grant verification keys to the actual Flutter invocation',
    () async {
      final calls = <List<String>>[];
      await linux.runLinuxFlutterBuild(
        selection: _selection(['--release']),
        cloudGrantPublicKeys: publicKeys,
        podman: 'podman',
        flutter: '/flutter',
        pubCache: '/cache',
        root: '/source',
        browserBundle: '/browser',
        symbols: '/symbols',
        run: (_, args) async => calls.add(args),
      );
      expect(
        calls.single,
        contains('--dart-define=UNBOUND_CLOUD_GRANT_PUBLIC_KEYS=$publicKeys'),
      );
    },
  );
  test('Android build reports are ignored by the Android root build rule', () {
    final rules = File('android/.gitignore').readAsLinesSync();
    expect(rules, contains('/build/'));
  });

  test(
    'Linux uses its injected profile when launched from another directory',
    () {
      final values = DeploymentFixtures.values('production')
        ..[BackendBuildProfileDefines.hermesRelayOrigin] =
            'https://fork.example.test';
      final profile = BackendBuildProfile.fromValues(values);
      final original = Directory.current;
      final scratch = Directory('build/test/linux-profile-cwd')
        ..createSync(recursive: true);
      try {
        Directory.current = scratch;
        final selection = linux.LinuxBuildSelection.fromArguments([
          '--debug',
          '--hermes-environment=production',
        ], profileLoader: () => profile);
        expect(
          selection.hermesSettings.relayOrigin,
          'https://fork.example.test',
        );
      } finally {
        Directory.current = original;
        scratch.deleteSync(recursive: true);
      }
    },
  );

  const desktopId = '123456789-fixturedesktop.apps.googleusercontent.com';
  for (final release in [false, true]) {
    test(
      'Linux ${release ? 'release' : 'debug'} forwards only the validated desktop client define',
      () async {
        final selection = _selection(
          [
            release ? '--release' : '--debug',
            '--hermes-environment=production',
          ],
          desktopConnectorClientId: desktopId,
          requireDesktopConnectorClientId: true,
        );
        final calls = <List<String>>[];
        await linux.runLinuxFlutterBuild(
          selection: selection,
          cloudGrantPublicKeys: linux.linuxCloudGrantPublicKeys(
            definesJson: '{}',
          ),
          podman: '/tools/podman',
          flutter: '/tools/flutter',
          pubCache: '/cache/pub',
          root: '/source',
          browserBundle: '/browser',
          symbols: '/symbols',
          run: (_, argv) async => calls.add(argv),
        );
        final argv = calls.single;
        expect(
          argv.any(
            (arg) => arg.startsWith(
              '--dart-define=UNBOUND_CLOUD_GRANT_PUBLIC_KEYS=',
            ),
          ),
          false,
        );
        expect(
          argv.where(
            (arg) => arg.startsWith(
              '--dart-define=GOOGLE_CONNECTOR_DESKTOP_CLIENT_ID=',
            ),
          ),
          ['--dart-define=GOOGLE_CONNECTOR_DESKTOP_CLIENT_ID=$desktopId'],
        );
        expect(
          argv,
          contains('--dart-define-from-file=config/production.json'),
        );
        expect(argv, contains('--dart-define=UNBOUND_AI_SAFETY_POLICY=store'));
        expect(
          argv.indexOf(
            '--dart-define=GOOGLE_CONNECTOR_DESKTOP_CLIENT_ID=$desktopId',
          ),
          greaterThan(argv.indexOf('/tools/flutter/bin/flutter')),
        );
      },
    );
  }

  test(
    'Linux release requires desktop metadata while debug can remain unconfigured',
    () {
      expect(
        () => _selection(['--release'], requireDesktopConnectorClientId: true),
        throwsFormatException,
      );
      expect(
        _selection([
          '--debug',
        ], requireDesktopConnectorClientId: true).desktopConnectorClientId,
        isNull,
      );
    },
  );

  for (final invalid in [
    'client-secret-fixture',
    ' https://example.invalid',
    '$desktopId\n',
    '$desktopId --dart-define=UNBOUND_AI_SAFETY_POLICY=direct',
    '123456789-UPPER.apps.googleusercontent.com',
    '123456789-${'a' * 260}.apps.googleusercontent.com',
  ]) {
    test(
      'Linux rejects malformed desktop metadata before building ($invalid)',
      () {
        expect(
          () => _selection(['--debug'], desktopConnectorClientId: invalid),
          throwsFormatException,
        );
      },
    );
  }

  for (final mode in ['--debug', '--release']) {
    test('$mode retains the existing off default', () {
      final selection = _selection([mode]);
      expect(selection.release, mode == '--release');
      expect(selection.hermesSettings.environment, HermesBuildEnvironment.off);
    });

    for (final environment in ['off', 'production']) {
      test(
        '$mode forwards $environment to the actual Linux process argv',
        () async {
          final selection = _selection([
            '--hermes-environment=$environment',
            mode,
          ]);
          final calls = <(String, List<String>)>[];
          await linux.runLinuxFlutterBuild(
            selection: selection,
            podman: '/tools/podman',
            flutter: '/tools/flutter',
            pubCache: '/cache/pub',
            root: '/source',
            browserBundle: '/staging/browser',
            symbols: '/source/build/symbols/linux',
            run: (command, arguments) async => calls.add((command, arguments)),
          );
          final (command, argv) = calls.single;
          expect(command, '/tools/podman');
          expect(argv, contains('--userns=keep-id'));
          expect(argv, contains('--cpus=4'));
          expect(argv, contains('--memory=10g'));
          expect(argv, contains('UNBOUND_BROWSER_BUNDLE=/staging/browser'));
          expect(argv, contains('GIT_HTTP_LOW_SPEED_LIMIT=1000'));
          expect(argv, contains('GIT_HTTP_LOW_SPEED_TIME=60'));
          final flutterArguments = argv.sublist(
            argv.indexOf('/tools/flutter/bin/flutter') + 1,
          );
          expect(flutterArguments.take(5), [
            '--suppress-analytics',
            'build',
            'linux',
            mode,
            '--no-pub',
          ]);
          expect(
            flutterArguments.where(
              (arg) =>
                  arg.startsWith('--dart-define-from-file=') ||
                  arg.startsWith('--dart-define=UNBOUND_DISABLE_HERMES='),
            ),
            [
              '--dart-define-from-file=config/production.json',
              if (environment == 'off')
                '--dart-define=UNBOUND_DISABLE_HERMES=true',
            ],
          );
          expect(
            flutterArguments.any((arg) => arg.startsWith('--flavor')),
            isFalse,
          );
          expect(flutterArguments.contains('--obfuscate'), mode == '--release');
          expect(
            flutterArguments.contains(
              '--split-debug-info=/source/build/symbols/linux',
            ),
            mode == '--release',
          );
          expect(
            flutterArguments.any(
              (arg) => arg.contains('--save-obfuscation-map='),
            ),
            mode == '--release',
          );
        },
      );
    }
  }

  for (final arguments in <List<String>>[
    [],
    ['--hermes-environment=production'],
    ['--unknown'],
    ['--debug', '--debug'],
    ['--release', '--release'],
    ['--debug', '--release'],
    ['--release', '--debug'],
    ['--release', '--hermes-environment=staging'],
    ['--release', '--hermes-environment=unknown'],
    ['--release', '--hermes-environment='],
    [
      '--release',
      '--hermes-environment=production',
      '--hermes-environment=production',
    ],
    [
      '--release',
      '--hermes-environment=off',
      '--hermes-environment=production',
    ],
    ['--release', '--dart-define=UNBOUND_HERMES_ENVIRONMENT=production'],
    [
      '--release',
      '--dart-define=GOOGLE_CONNECTOR_DESKTOP_CLIENT_ID=$desktopId',
    ],
  ]) {
    test('rejects unsupported or ambiguous arguments $arguments', () {
      expect(() => _selection(arguments), throwsFormatException);
    });
  }

  for (final arguments in <List<String>>[
    [],
    ['--debug', '--no-symbol-upload'],
    ['--release', '--no-symbol-upload', '--no-symbol-upload'],
  ]) {
    test('main rejects invalid arguments $arguments before building', () async {
      final previous = exitCode;
      try {
        await linux.main(arguments, environment: const {});
        expect(exitCode, 2);
      } finally {
        exitCode = previous;
      }
    });
  }

  test('container failure propagates to the build caller', () async {
    await expectLater(
      linux.runLinuxFlutterBuild(
        selection: _selection(['--release']),
        podman: 'podman',
        flutter: '/flutter',
        pubCache: '/pub',
        root: '/source',
        browserBundle: '/browser',
        symbols: '/symbols',
        run: (_, _) async => throw StateError('container failed'),
      ),
      throwsStateError,
    );
  });

  group('runWithFetchRetry', () {
    late Directory deps;
    setUp(() {
      deps = Directory.systemTemp.createTempSync('linux_deps_');
      Directory(
        '${deps.path}/sentry-native-src/.git',
      ).createSync(recursive: true);
    });
    tearDown(() {
      if (deps.existsSync()) deps.deleteSync(recursive: true);
    });

    test('retries once after clearing partial fetches', () async {
      var attempts = 0;
      final logs = <String>[];
      await linux.runWithFetchRetry(
        deps: deps,
        log: logs.add,
        build: () async {
          attempts++;
          if (attempts == 1) {
            expect(
              Directory('${deps.path}/sentry-native-src').existsSync(),
              isTrue,
            );
            throw StateError('Linux build step failed with exit code 1.');
          }
          expect(deps.listSync(), isEmpty);
        },
      );
      expect(attempts, 2);
      expect(logs.single, contains('retrying once'));
    });

    test('a failure that repeats still fails the build', () async {
      var attempts = 0;
      await expectLater(
        linux.runWithFetchRetry(
          deps: deps,
          log: (_) {},
          build: () async {
            attempts++;
            throw StateError('Linux build step failed with exit code 1.');
          },
        ),
        throwsStateError,
      );
      expect(attempts, 2);
    });
  });

  group('removeFedoraWorkspace', () {
    late Directory workspace;
    final logs = <String>[];
    final commands = <List<String>>[];
    setUp(() {
      logs.clear();
      commands.clear();
      workspace = Directory.systemTemp.createTempSync('linux-fedora-');
    });
    tearDown(() {
      if (workspace.existsSync()) workspace.deleteSync(recursive: true);
    });
    String outcome(String token) =>
        'linux_build.fedora_cleanup stage=fedora_workspace outcome=$token';
    Never denied(Directory directory) => throw PathAccessException(
      directory.path,
      const OSError('Permission denied', 13),
      'Deletion failed',
    );

    test('removes a workspace the build user owns', () async {
      await linux.removeFedoraWorkspace(
        workspace,
        podman: 'podman',
        run: (command, args) async => commands.add([command, ...args]),
        log: logs.add,
      );
      expect(workspace.existsSync(), isFalse);
      expect(commands, isEmpty);
      expect(logs, [outcome('removed')]);
    });

    test(
      'a sub-uid file denies deletion: podman unshare removes the workspace',
      () async {
        await linux.removeFedoraWorkspace(
          workspace,
          podman: 'podman',
          delete: denied,
          run: (command, args) async {
            commands.add([command, ...args]);
            workspace.deleteSync(recursive: true);
          },
          log: logs.add,
        );
        expect(commands, [
          ['podman', 'unshare', 'rm', '-rf', workspace.path],
        ]);
        expect(logs, [outcome('removed_after_unshare')]);
        expect(logs.single, isNot(contains(workspace.path)));
      },
    );

    test('a failed podman unshare removal fails the build', () async {
      await expectLater(
        linux.removeFedoraWorkspace(
          workspace,
          podman: 'podman',
          delete: denied,
          run: (command, args) async {
            commands.add([command, ...args]);
            throw StateError('Linux build step failed with exit code 1.');
          },
          log: logs.add,
        ),
        throwsStateError,
      );
      expect(commands, hasLength(1));
      expect(logs, [outcome('failed')]);
    });

    test('a workspace that survives podman unshare fails the build', () async {
      await expectLater(
        linux.removeFedoraWorkspace(
          workspace,
          podman: 'podman',
          delete: denied,
          run: (command, args) async => commands.add([command, ...args]),
          log: logs.add,
        ),
        throwsStateError,
      );
      expect(logs, [outcome('failed')]);
    });
  });
}

/// The default loader reads config/production.json, which only the private
/// checkout has.
linux.LinuxBuildSelection _selection(
  List<String> arguments, {
  String? desktopConnectorClientId,
  bool requireDesktopConnectorClientId = false,
}) => linux.LinuxBuildSelection.fromArguments(
  arguments,
  desktopConnectorClientId: desktopConnectorClientId,
  requireDesktopConnectorClientId: requireDesktopConnectorClientId,
  profileLoader: isPublicCopy ? () => DeploymentFixtures.production : null,
);

class _CacheProcessFiles extends ReleaseInputFiles {
  _CacheProcessFiles(this.procRoot);
  @override
  final String procRoot;
  final messages = <String>[];
  @override
  void report(String message) => messages.add(message);
}
