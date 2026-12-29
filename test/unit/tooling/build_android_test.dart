// SPDX-License-Identifier: MIT
import '../../helpers/deployment_fixtures.dart';

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/config/hermes_build_settings.dart';

import '../../../tool/build_android.dart';
import '../../../tool/release_inputs.dart';

Future<ReleaseInputs> _fixtureReleaseInputs(String root) async => ReleaseInputs(
  cache: (Directory(
    '$root/private-pub',
  )..createSync(recursive: true)).createTempSync('attempt-'),
  sdk: '/fixture/flutter',
);

final class _FakeFile {
  _FakeFile(this.bytes, this.modifiedAt);

  final List<int> bytes;
  final DateTime modifiedAt;
}

final class _FakeAndroidBuildFileSystem implements AndroidBuildFileSystem {
  _FakeAndroidBuildFileSystem(this.projectRoot) {
    writeFile(gradleDepfile, 'cached Gradle output', initialTime);
    writeFile(releaseAotStamp, 'cached release AOT', initialTime);
    writeFile(debugAotStamp, 'cached debug AOT', initialTime);
    writeFile(kernelStamp, 'cached kernel', initialTime);
  }

  final String projectRoot;
  final DateTime initialTime = DateTime.utc(2026, 8, 3, 10);
  final Map<String, _FakeFile> _files = {};

  bool gradleDepfileInvalidated = false;
  bool releaseAotStampInvalidated = false;
  int fileSystemReadCount = 0;

  String get gradleDepfile =>
      '$projectRoot/build/app/intermediates/flutter/playPublicRelease/'
      'flutter_build.d';
  String get flutterBuildRoot => '$projectRoot/.dart_tool/flutter_build';
  String get releaseAotStamp =>
      '$flutterBuildRoot/config/android_aot_release_android-arm64.stamp';
  String get debugAotStamp =>
      '$flutterBuildRoot/config/android_aot_debug_android-arm64.stamp';
  String get kernelStamp => '$flutterBuildRoot/config/kernel_snapshot.stamp';

  @override
  void deleteFile(String path) {
    _files.remove(path);
    if (path == gradleDepfile) gradleDepfileInvalidated = true;
    if (path == releaseAotStamp) releaseAotStampInvalidated = true;
  }

  @override
  bool directoryExists(String path) {
    fileSystemReadCount++;
    return path == flutterBuildRoot;
  }

  @override
  bool fileExists(String path) {
    fileSystemReadCount++;
    return _files.containsKey(path);
  }

  @override
  DateTime fileModified(String path) {
    fileSystemReadCount++;
    return _files[path]!.modifiedAt;
  }

  @override
  Iterable<String> listFilesRecursively(String path) {
    fileSystemReadCount++;
    return _files.keys
        .where((candidate) => candidate.startsWith('$path/'))
        .toList();
  }

  @override
  List<int> readFileBytes(String path) {
    fileSystemReadCount++;
    return List.of(_files[path]!.bytes);
  }

  void writeFile(String path, String contents, DateTime modifiedAt) {
    _files[path] = _FakeFile(utf8.encode(contents), modifiedAt);
  }

  String readFile(String path) => utf8.decode(_files[path]!.bytes);

  bool consumeSnapshotInvalidation() {
    final invalidated = gradleDepfileInvalidated && releaseAotStampInvalidated;
    gradleDepfileInvalidated = false;
    releaseAotStampInvalidated = false;
    writeFile(gradleDepfile, 'cached Gradle output', initialTime);
    writeFile(releaseAotStamp, 'cached release AOT', initialTime);
    return invalidated;
  }
}

final class _CachedFlutterRunner {
  _CachedFlutterRunner(
    this.fileSystem, {
    required this.now,
    this.emitMap = true,
    this.emitStaleMap = false,
  });

  final _FakeAndroidBuildFileSystem fileSystem;
  final DateTime Function() now;
  final bool emitMap;
  final bool emitStaleMap;
  bool _snapshotCached = false;
  int _mapGeneration = 0;
  final List<List<String>> calls = [];

  Future<void> call(String projectRoot, List<String> arguments) async {
    calls.add(List.of(arguments));
    if (!arguments.contains('--obfuscate')) return;

    final invalidated = fileSystem.consumeSnapshotInvalidation();
    final compilesSnapshot = !_snapshotCached || invalidated;
    _snapshotCached = true;
    if (!compilesSnapshot || !emitMap) return;

    final option = arguments.singleWhere(
      (argument) => argument.startsWith(
        '--extra-gen-snapshot-options=--save-obfuscation-map=',
      ),
    );
    final mapPath = option.substring(option.lastIndexOf('=') + 1);
    _mapGeneration++;
    fileSystem.writeFile(
      mapPath,
      emitStaleMap ? 'stale map' : 'fresh map $_mapGeneration',
      emitStaleMap ? fileSystem.initialTime : now(),
    );
  }
}

Future<Directory> _createIsolatedBuildAndroidCliFixture() async {
  final parent = Directory('${Directory.current.absolute.path}/build/test')
    ..createSync(recursive: true);
  final root = await parent.createTemp('build android CLI with spaces ');

  final toolSource = File('tool/build_android.dart').absolute;
  final toolCopy = File('${root.path}/tool/build_android.dart');
  toolCopy.parent.createSync(recursive: true);
  toolCopy.writeAsBytesSync(toolSource.readAsBytesSync(), flush: true);
  File(
    'tool/prepare_android_plugins.dart',
  ).copySync('${root.path}/tool/prepare_android_plugins.dart');

  File(
    'tool/release_inputs.dart',
  ).copySync('${root.path}/tool/release_inputs.dart');

  // The release preparer reuses the app's descriptor-owned lock protocol.
  for (final relative in [
    'lib/core/storage/owned_file_lock.dart',
    'lib/core/storage/owned_file_lock_unix.dart',
    'lib/core/storage/owned_file_lock_flags.dart',
    'lib/core/storage/native_errno.dart',
    'lib/core/errors/exceptions.dart',
    'lib/core/errors/provider_authentication.dart',
    'lib/core/utils/log_ref.dart',
    'lib/core/utils/sensitive_data_redactor.dart',
    'lib/services/logging/log_fields.dart',
    'lib/services/logging/failure_diagnosis.dart',
    'lib/services/logging/socket_fault.dart',
  ]) {
    final copy = File('${root.path}/$relative');
    copy.parent.createSync(recursive: true);
    File(relative).copySync(copy.path);
  }

  final settingsSource = File(
    'lib/core/config/hermes_build_settings.dart',
  ).absolute;
  final settingsCopy = File(
    '${root.path}/lib/core/config/hermes_build_settings.dart',
  );
  settingsCopy.parent.createSync(recursive: true);
  settingsCopy.writeAsBytesSync(settingsSource.readAsBytesSync(), flush: true);

  final profileSource = File(
    'lib/core/config/backend_build_profile.dart',
  ).absolute;
  final profileCopy = File(
    '${root.path}/lib/core/config/backend_build_profile.dart',
  );
  profileCopy.parent.createSync(recursive: true);
  profileCopy.writeAsBytesSync(profileSource.readAsBytesSync(), flush: true);

  final defines = File(
    '${root.path}/lib/core/config/backend_build_profile_defines.dart',
  );
  defines.writeAsBytesSync(
    File(
      'lib/core/config/backend_build_profile_defines.dart',
    ).readAsBytesSync(),
  );
  final profile = File('${root.path}/config/production.json');
  profile.parent.createSync(recursive: true);
  profile.writeAsStringSync(
    jsonEncode(DeploymentFixtures.values('production')),
  );
  final packageConfig = File('${root.path}/.dart_tool/package_config.json');
  packageConfig.parent.createSync(recursive: true);
  final currentPackageConfigFile = File('.dart_tool/package_config.json');
  final currentPackageConfig =
      jsonDecode(currentPackageConfigFile.readAsStringSync())
          as Map<String, dynamic>;
  final packages = (currentPackageConfig['packages'] as List<dynamic>)
      .cast<Map<String, dynamic>>()
      .map((entry) {
        final copy = Map<String, dynamic>.from(entry);
        final rootUri = currentPackageConfigFile.uri.resolve(
          copy['rootUri'] as String,
        );
        copy['rootUri'] = rootUri.toString();
        if (copy['name'] == 'unboundchat') {
          copy['rootUri'] = root.uri.toString();
        }
        return copy;
      })
      .toList();
  packageConfig.writeAsStringSync(
    jsonEncode({'configVersion': 2, 'packages': packages}),
    flush: true,
  );
  return root;
}

Future<String> _resolveDartExecutable() async {
  final lookup = Platform.isWindows ? 'where.exe' : 'which';
  final result = await Process.run(lookup, const ['dart']);
  if (result.exitCode == 0 && result.stdout is String) {
    for (final line in (result.stdout as String).split(RegExp(r'[\r\n]+'))) {
      final candidate = line.trim();
      if (candidate.isNotEmpty && File(candidate).existsSync()) {
        return File(candidate).absolute.path;
      }
    }
  }
  throw StateError('The Flutter test host could not locate its Dart command.');
}

Future<Directory> _createOrchestrationFixture({
  bool includeSentryConfig = false,
}) async {
  final parent = Directory('${Directory.current.absolute.path}/build/test')
    ..createSync(recursive: true);
  final root = await parent.createTemp('android orchestration with spaces ');
  File(
    '${root.path}/pubspec.yaml',
  ).writeAsStringSync('name: fixture\nversion: 1.2.3+4\n', flush: true);
  final deployment = File('${root.path}/config/production.json');
  deployment.parent.createSync(recursive: true);
  deployment.writeAsStringSync(
    jsonEncode(DeploymentFixtures.values('production')),
  );
  if (includeSentryConfig) {
    final config = File('${root.path}/scripts/.sentryconfig');
    config.parent.createSync(recursive: true);
    config.writeAsStringSync(
      'SENTRY_ORG=fixture-org\n'
      'SENTRY_PROJECT=fixture-project\n'
      'SENTRY_AUTH_TOKEN=fixture-token\n',
      flush: true,
    );
  }
  return root;
}

Future<void> _emitTargetOutputs({
  String? expectedPubCache,
  required String projectRoot,
  required AndroidBuildTargetPlan target,
  required String symbolDirApk,
  required String symbolDirAab,
}) async {
  void write(String path, String contents) {
    final file = File(path);
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(contents, flush: true);
  }

  if (target.target != AndroidBuildTarget.debugApk) {
    expect(
      currentReleaseInputs?.environment['PUB_CACHE'],
      expectedPubCache == null
          ? contains('private-pub')
          : equals(expectedPubCache),
    );
    expect(
      currentReleaseInputs?.flutterExecutable,
      endsWith(Platform.isWindows ? r'bin\flutter.bat' : '/bin/flutter'),
    );
  }
  switch (target.target) {
    case AndroidBuildTarget.debugApk:
      write(
        '$projectRoot/build/app/outputs/flutter-apk/'
            'app-${target.flutterFlavor.toLowerCase()}-debug.apk',
        'debug fixture',
      );
    case AndroidBuildTarget.releaseApk:
      write(
        '$projectRoot/build/app/outputs/flutter-apk/app-playpublic-release.apk',
        'release fixture',
      );
      write('$symbolDirApk/obfuscation.map.json', 'apk map');
    case AndroidBuildTarget.appBundle:
      write(
        '$projectRoot/build/app/outputs/bundle/playPublicRelease/'
            'app-play-public-release.aab',
        'bundle fixture',
      );
      write('$symbolDirAab/obfuscation.map.json', 'aab map');
  }
}

Future<BuildFailure> _captureBuildFailure(
  Future<void> Function() action,
) async {
  try {
    await action();
  } on BuildFailure catch (error) {
    return error;
  }
  throw TestFailure('Expected a BuildFailure.');
}

const _profileFakeKey = 'synthetic-build-tool-profile-key';

BackendBuildProfile _syntheticInternalProfile() {
  return DeploymentFixtures.validateForTesting(
    values: <String, Object?>{
      BackendBuildProfileDefines.profile:
          BackendBuildProfile.internalStagingMarker,
      BackendBuildProfileDefines.hermesEnvironment: 'staging',
      BackendBuildProfileDefines.hermesRelayOrigin:
          DeploymentFixtures.internalStagingHermesRelayOrigin,
      BackendBuildProfileDefines.supabaseUrl:
          DeploymentFixtures.internalStagingSupabaseUrl,
      BackendBuildProfileDefines.supabasePublishableKey: _profileFakeKey,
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
      BackendBuildProfileDefines.revenueCatEnabled: false,
      BackendBuildProfileDefines.sentryEnabled: false,
      BackendBuildProfileDefines.serverFreeTierEnabled: false,
    },
    flutterAppFlavor: BackendBuildProfile.internalStagingFlutterFlavor,
    expectedPublishableKeySha256: sha256
        .convert(utf8.encode(_profileFakeKey))
        .toString(),
  );
}

void main() {
  test(
    'release compiler uses the verified launcher and private cache',
    () async {
      final fixture = Directory.systemTemp.createTempSync(
        'android-release-command-',
      );
      try {
        final sdk = Directory('${fixture.path}/sdk/bin')
          ..createSync(recursive: true);
        final receipt = File('${fixture.path}/command.json');
        final launcher = File('${sdk.path}/flutter')
          ..writeAsStringSync('''#!/usr/bin/python3
import json, os, sys
from pathlib import Path
Path(${jsonEncode(receipt.path)}).write_text(json.dumps({'cache': os.environ['PUB_CACHE'], 'args': sys.argv[1:]}))
''');
        expect(
          (await Process.run('chmod', ['700', launcher.path])).exitCode,
          0,
        );
        final inputs = ReleaseInputs(
          cache: Directory('${fixture.path}/private-pub')..createSync(),
          sdk: sdk.parent.path,
        );
        await inputs.run(
          () => runAndroidFlutterBuild(
            fixture.path,
            ['build', 'apk', '--release'],
            pluginPreparer: (_, {required releaseMode}) async =>
                expect(releaseMode, isTrue),
          ),
        );
        final recorded = jsonDecode(receipt.readAsStringSync()) as Map;
        expect(recorded['cache'], inputs.pubCache);
        expect(recorded['args'], ['build', 'apk', '--release', '--no-pub']);
      } finally {
        fixture.deleteSync(recursive: true);
      }
    },
    skip: !Platform.isLinux,
  );

  setUp(
    () => BackendBuildProfile.debugSelectedOverride =
        DeploymentFixtures.production,
  );
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);
  group('BuildSelection', () {
    test('defaults to debug when nothing selects a variant', () {
      final selection = BuildSelection.fromArguments(const []);
      expect(selection.debug, isTrue);
      expect(selection.release, isFalse);
      expect(selection.bundle, isFalse);
      expect(selection.producesShippableArtifact, isFalse);
      expect(selection.hermesEnvironment, HermesBuildEnvironment.off);
    });

    test('parses only one exact Hermes environment', () {
      final selection = BuildSelection.fromArguments(const [
        '--hermes-environment=staging',
      ]);
      expect(selection.hermesEnvironment, HermesBuildEnvironment.staging);

      for (final arguments in [
        const ['--hermes-environment=private-do-not-repeat'],
        const [
          '--hermes-environment=off',
          '--hermes-environment=private-do-not-repeat',
        ],
      ]) {
        expect(
          () => BuildSelection.fromArguments(arguments),
          throwsA(
            isA<FormatException>()
                .having(
                  (error) => error.message,
                  'message',
                  isNot(contains('private-do-not-repeat')),
                )
                .having(
                  (error) => error.message.length,
                  'length',
                  lessThanOrEqualTo(180),
                ),
          ),
        );
      }
    });

    test('--all selects every variant', () {
      final selection = BuildSelection.fromArguments(const ['--all']);
      expect(selection.debug, isTrue);
      expect(selection.release, isTrue);
      expect(selection.bundle, isTrue);
    });

    test('a shippable artifact is anything obfuscated', () {
      expect(
        BuildSelection.fromArguments(const [
          '--bundle',
        ]).producesShippableArtifact,
        isTrue,
      );
      expect(
        BuildSelection.fromArguments(const [
          '--debug',
        ]).producesShippableArtifact,
        isFalse,
      );
    });

    test('an unknown flag is rejected rather than ignored', () {
      // A silently ignored --relese would produce a debug build and archive it
      // under a release name.
      expect(
        () => BuildSelection.fromArguments(const ['--relese']),
        throwsA(isA<FormatException>()),
      );
    });
  });

  group('PubspecVersion', () {
    test('parses the version and build number', () {
      final parsed = PubspecVersion.parse(
        'name: unboundchat\nversion: 1.5.91+476\n',
      );
      expect(parsed.version, '1.5.91');
      expect(parsed.buildNumber, '476');
      expect(parsed.toString(), '1.5.91+476');
    });

    test('refuses to guess when the version line is absent or malformed', () {
      // The PowerShell original fell back to "0.0.0", which would archive a
      // release artifact under a version that does not exist.
      expect(
        () => PubspecVersion.parse('name: unboundchat\n'),
        throwsA(isA<FormatException>()),
      );
      expect(
        () => PubspecVersion.parse('version: 1.5.91\n'),
        throwsA(isA<FormatException>()),
      );
    });

    test('matches the real pubspec', () {
      final parsed = PubspecVersion.parse(
        File('pubspec.yaml').readAsStringSync(),
      );
      expect(parsed.version, matches(RegExp(r'^\d+\.\d+\.\d+$')));
      expect(parsed.buildNumber, matches(RegExp(r'^\d+$')));
    });
  });

  group('SentryConfig', () {
    test('parses KEY=VALUE and exposes the url as a global flag', () {
      final config = SentryConfig.parse(
        '# comment\n'
        'SENTRY_ORG=unboundchat\n'
        'SENTRY_PROJECT=flutter\n'
        'SENTRY_AUTH_TOKEN=token-value\n'
        'SENTRY_URL=https://de.sentry.io/\n',
      );
      expect(config.org, 'unboundchat');
      expect(config.project, 'flutter');
      expect(config.authToken, 'token-value');
      expect(config.globalArguments, ['--url', 'https://de.sentry.io/']);
    });

    test('strips CRLF from values', () {
      // The config is edited on Windows. A trailing \r on the auth token
      // fails authentication with a message that says nothing about line
      // endings, which cost real time before this was handled.
      final config = SentryConfig.parse(
        'SENTRY_ORG=unboundchat\r\n'
        'SENTRY_PROJECT=flutter\r\n'
        'SENTRY_AUTH_TOKEN=token-value\r\n',
      );
      expect(config.authToken, 'token-value');
      expect(config.org, 'unboundchat');
      expect(config.globalArguments, isEmpty);
    });

    test('strips surrounding quotes', () {
      final config = SentryConfig.parse(
        'SENTRY_ORG="unboundchat"\n'
        "SENTRY_PROJECT='flutter'\n"
        'SENTRY_AUTH_TOKEN=t\n',
      );
      expect(config.org, 'unboundchat');
      expect(config.project, 'flutter');
    });

    test('names every missing required value', () {
      expect(
        () => SentryConfig.parse('SENTRY_ORG=unboundchat\n'),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            allOf(contains('SENTRY_PROJECT'), contains('SENTRY_AUTH_TOKEN')),
          ),
        ),
      );
    });

    test('an empty value counts as missing', () {
      expect(
        () => SentryConfig.parse(
          'SENTRY_ORG=unboundchat\nSENTRY_PROJECT=\nSENTRY_AUTH_TOKEN=t\n',
        ),
        throwsA(isA<FormatException>()),
      );
    });
  });

  group('sentry-cli lookup', () {
    test('Windows uses where.exe and the first existing cmd result', () async {
      const existing = r'C:\Users\fixture\AppData\sentry-cli.cmd';
      const later = r'C:\Program Files\Sentry\sentry-cli.exe';
      final calls =
          <
            ({
              String executable,
              List<String> arguments,
              String? workingDirectory,
              bool runInShell,
            })
          >[];

      Future<ProcessResult> runner(
        String executable,
        List<String> arguments, {
        String? workingDirectory,
        required bool runInShell,
      }) async {
        calls.add((
          executable: executable,
          arguments: List.of(arguments),
          workingDirectory: workingDirectory,
          runInShell: runInShell,
        ));
        return ProcessResult(1, 0, '$existing\r\n$later\r\n', '');
      }

      final resolved = await resolveSentryCli(
        r'C:\project',
        isWindows: true,
        fileExists: (path) => path == existing || path == later,
        processRunner: runner,
      );

      expect(resolved, existing);
      expect(calls, hasLength(1));
      expect(calls.single.executable, 'where.exe');
      expect(calls.single.arguments, const ['sentry-cli']);
      expect(calls.single.workingDirectory, isNull);
      expect(calls.single.runInShell, isFalse);
    });

    test('Windows accepts an exe PATH result', () async {
      const existing = r'C:\Program Files\Sentry\sentry-cli.exe';

      Future<ProcessResult> runner(
        String executable,
        List<String> arguments, {
        String? workingDirectory,
        required bool runInShell,
      }) async {
        expect(executable, 'where.exe');
        expect(arguments, const ['sentry-cli']);
        expect(workingDirectory, isNull);
        expect(runInShell, isFalse);
        return ProcessResult(1, 0, '$existing\r\n', '');
      }

      expect(
        await resolveSentryCli(
          r'C:\project',
          isWindows: true,
          fileExists: (path) => path == existing,
          processRunner: runner,
        ),
        existing,
      );
    });

    test('Windows falls back to the existing repo-local exe', () async {
      const root = r'C:\project';
      const vendored =
          r'C:\project/.dart_tool/pub/bin/sentry_dart_plugin/'
          'sentry-cli.exe';
      var calls = 0;

      Future<ProcessResult> runner(
        String executable,
        List<String> arguments, {
        String? workingDirectory,
        required bool runInShell,
      }) async {
        calls++;
        expect(executable, 'where.exe');
        expect(arguments, const ['sentry-cli']);
        expect(workingDirectory, isNull);
        expect(runInShell, isFalse);
        return ProcessResult(1, 1, '', 'not found');
      }

      final resolved = await resolveSentryCli(
        root,
        isWindows: true,
        fileExists: (path) => path == vendored,
        processRunner: runner,
      );

      expect(resolved, vendored);
      expect(calls, 1);
    });

    test(
      'missing tool never provisions with poisoned Sentry-like ambient data',
      () async {
        const poisonedAmbient = {
          'SENTRY_AUTH_TOKEN': 'fixture-poison-token',
          'SENTRY_ORG': 'fixture-poison-org',
          'SENTRY_PROJECT': 'fixture-poison-project',
        };
        final calls =
            <
              ({
                String executable,
                List<String> arguments,
                String? workingDirectory,
                bool runInShell,
              })
            >[];
        var provisioningInheritedPoison = false;

        Future<ProcessResult> runner(
          String executable,
          List<String> arguments, {
          String? workingDirectory,
          required bool runInShell,
        }) async {
          calls.add((
            executable: executable,
            arguments: List.of(arguments),
            workingDirectory: workingDirectory,
            runInShell: runInShell,
          ));
          if (executable != 'where.exe') {
            provisioningInheritedPoison = poisonedAmbient.isNotEmpty;
          }
          return ProcessResult(calls.length, 1, '', 'fixture-only failure');
        }

        await expectLater(
          resolveSentryCli(
            r'C:\project',
            isWindows: true,
            fileExists: (path) => false,
            processRunner: runner,
          ),
          throwsA(
            isA<BuildFailure>().having(
              (error) => error.message,
              'message',
              allOf(
                contains('sentry-cli'),
                contains('Install it first'),
                contains('--skip-sentry-upload'),
              ),
            ),
          ),
        );
        expect(calls, hasLength(1));
        expect(calls.single.executable, 'where.exe');
        expect(calls.single.arguments, const ['sentry-cli']);
        expect(provisioningInheritedPoison, isFalse);
      },
    );

    test('missing lookup command still accepts repo-local CLI', () async {
      const root = '/project';
      const vendored =
          '/project/.dart_tool/pub/bin/sentry_dart_plugin/sentry-cli';

      Future<ProcessResult> runner(
        String executable,
        List<String> arguments, {
        String? workingDirectory,
        required bool runInShell,
      }) async => throw ProcessException(executable, arguments, 'missing');

      expect(
        await resolveSentryCli(
          root,
          isWindows: false,
          fileExists: (path) => path == vendored,
          processRunner: runner,
        ),
        vendored,
      );
    });

    test('missing lookup command keeps the same prerequisite error', () async {
      Future<BuildFailure> missingWith(SentryCliProcessRunner runner) =>
          _captureBuildFailure(
            () => resolveSentryCli(
              '/project',
              isWindows: false,
              fileExists: (path) => false,
              processRunner: runner,
            ),
          );

      final ordinary = await missingWith(
        (
          executable,
          arguments, {
          workingDirectory,
          required runInShell,
        }) async => ProcessResult(1, 1, '', 'missing'),
      );
      final noLookupExecutable = await missingWith(
        (
          executable,
          arguments, {
          workingDirectory,
          required runInShell,
        }) async => throw ProcessException(executable, arguments, 'missing'),
      );

      expect(noLookupExecutable.message, ordinary.message);
    });

    test('SDK shell selection is injected, not host-faked', () {
      expect(sdkCommandNeedsShell(isWindows: true), isTrue);
      expect(sdkCommandNeedsShell(isWindows: false), isFalse);
    });
  });

  group('Sentry upload', () {
    test('Windows shim launch keeps the exact upload arguments', () async {
      final fixture = await _createOrchestrationFixture();
      try {
        final symbolPath = '${fixture.path}/symbols with spaces';
        Directory(symbolPath).createSync(recursive: true);
        File('$symbolPath/obfuscation.map.json').writeAsStringSync('map');
        final mapping = File(
          '${fixture.path}/build/app/outputs/mapping/playPublicRelease/mapping.txt',
        );
        mapping.parent.createSync(recursive: true);
        mapping.writeAsStringSync('mapping');

        final calls =
            <
              ({
                String executable,
                List<String> arguments,
                String workingDirectory,
                Map<String, String> environment,
                bool runInShell,
              })
            >[];
        Future<ProcessResult> runner(
          String executable,
          List<String> arguments, {
          required String workingDirectory,
          required Map<String, String> environment,
          required bool runInShell,
        }) async {
          calls.add((
            executable: executable,
            arguments: List.of(arguments),
            workingDirectory: workingDirectory,
            environment: Map.of(environment),
            runInShell: runInShell,
          ));
          return ProcessResult(calls.length, 0, '', '');
        }

        await uploadSentrySymbols(
          context: const SentryUploadContext(
            config: SentryConfig(
              org: 'fixture-org',
              project: 'fixture-project',
              authToken: 'fixture-token',
              url: 'https://fixture.invalid/',
            ),
            cli: r'C:\Users\fixture\AppData\Roaming\npm\sentry-cli.cmd',
            runInShell: true,
          ),
          projectRoot: fixture.path,
          symbolPath: symbolPath,
          variantLabel: 'fixture',
          processRunner: runner,
        );

        final scoped = [
          '--url',
          'https://fixture.invalid/',
          'debug-files',
          'upload',
          '--org',
          'fixture-org',
          '--project',
          'fixture-project',
        ];
        expect(calls, hasLength(3));
        expect(calls[0].arguments, [...scoped, symbolPath]);
        expect(calls[1].arguments, [
          ...scoped,
          '$symbolPath/obfuscation.map.json',
        ]);
        expect(calls[2].arguments, [
          '--url',
          'https://fixture.invalid/',
          'upload-proguard',
          '--org',
          'fixture-org',
          '--project',
          'fixture-project',
          mapping.path,
        ]);
        for (final call in calls) {
          expect(
            call.executable,
            r'C:\Users\fixture\AppData\Roaming\npm\sentry-cli.cmd',
          );
          expect(call.workingDirectory, fixture.path);
          expect(call.environment, const {
            'SENTRY_AUTH_TOKEN': 'fixture-token',
          });
          expect(call.runInShell, isTrue);
        }
      } finally {
        if (fixture.existsSync()) fixture.deleteSync(recursive: true);
      }
    });
  });

  group('Sentry orchestration preflight', () {
    test(
      'release input refusal stops before targets and output creation',
      () async {
        final fixture = await _createOrchestrationFixture();
        try {
          final plan = AndroidBuildPlan.resolve(
            BuildSelection.fromArguments(['--release', '--skip-sentry-upload']),
          );
          await expectLater(
            executeAndroidBuildPlan(
              plan,
              projectRoot: fixture.path,
              releaseInputsPreparer: (_) async =>
                  throw const ReleaseInputFailure(
                    'wrong SDK; restore pinned SDK',
                  ),
              targetExecutor: _emitTargetOutputs,
            ),
            throwsA(isA<ReleaseInputFailure>()),
          );
          expect(Directory('${fixture.path}/build').existsSync(), isFalse);
          expect(Directory('${fixture.path}/releases').existsSync(), isFalse);
        } finally {
          fixture.deleteSync(recursive: true);
        }
      },
    );

    test('missing config stops before builds and output mutations', () async {
      final fixture = await _createOrchestrationFixture();
      try {
        var cliLookups = 0;
        var builds = 0;
        final plan = AndroidBuildPlan.resolve(
          BuildSelection.fromArguments(const ['--release']),
        );

        await expectLater(
          executeAndroidBuildPlan(
            plan,
            projectRoot: fixture.path,
            sentryCliResolver: (projectRoot) async {
              cliLookups++;
              return '/fixture/sentry-cli';
            },
            targetExecutor:
                ({
                  required projectRoot,
                  required target,
                  required symbolDirApk,
                  required symbolDirAab,
                }) async {
                  builds++;
                },
          ),
          throwsA(
            isA<BuildFailure>().having(
              (error) => error.message,
              'message',
              contains('scripts/.sentryconfig'),
            ),
          ),
        );

        expect(cliLookups, 0);
        expect(builds, 0);
        expect(Directory('${fixture.path}/build').existsSync(), isFalse);
        expect(Directory('${fixture.path}/releases').existsSync(), isFalse);
      } finally {
        if (fixture.existsSync()) fixture.deleteSync(recursive: true);
      }
    });

    test('missing CLI stops before builds and output mutations', () async {
      final fixture = await _createOrchestrationFixture(
        includeSentryConfig: true,
      );
      try {
        var cliLookups = 0;
        var builds = 0;
        final plan = AndroidBuildPlan.resolve(
          BuildSelection.fromArguments(const ['--release']),
        );

        await expectLater(
          executeAndroidBuildPlan(
            plan,
            projectRoot: fixture.path,
            sentryCliResolver: (projectRoot) async {
              cliLookups++;
              throw const BuildFailure(
                'Sentry upload requires installed sentry-cli.',
              );
            },
            targetExecutor:
                ({
                  required projectRoot,
                  required target,
                  required symbolDirApk,
                  required symbolDirAab,
                }) async {
                  builds++;
                },
          ),
          throwsA(
            isA<BuildFailure>().having(
              (error) => error.message,
              'message',
              contains('installed sentry-cli'),
            ),
          ),
        );

        expect(cliLookups, 1);
        expect(builds, 0);
        expect(Directory('${fixture.path}/build').existsSync(), isFalse);
        expect(Directory('${fixture.path}/releases').existsSync(), isFalse);
      } finally {
        if (fixture.existsSync()) fixture.deleteSync(recursive: true);
      }
    });

    test('debug and explicit skip do not call Sentry preflight', () async {
      for (final arguments in [
        const ['--debug'],
        const ['--release', '--skip-sentry-upload'],
      ]) {
        final fixture = await _createOrchestrationFixture();
        try {
          var preflights = 0;
          var uploads = 0;
          final plan = AndroidBuildPlan.resolve(
            BuildSelection.fromArguments(arguments),
          );

          await executeAndroidBuildPlan(
            releaseInputsPreparer: _fixtureReleaseInputs,
            plan,
            projectRoot: fixture.path,
            sentryPreflight: (projectRoot, cliResolver) async {
              preflights++;
              throw StateError('Sentry preflight must not run.');
            },
            targetExecutor: _emitTargetOutputs,
            sentryUploader:
                ({
                  required context,
                  required projectRoot,
                  required symbolPath,
                  required variantLabel,
                }) async {
                  uploads++;
                },
          );

          expect(preflights, 0, reason: arguments.join(' '));
          expect(uploads, 0, reason: arguments.join(' '));
        } finally {
          if (fixture.existsSync()) fixture.deleteSync(recursive: true);
        }
      }
    });

    test(
      'APK then AAB and uploads retain cache for signer until next preparation',
      () async {
        final fixture = await _createOrchestrationFixture(
          includeSentryConfig: true,
        );
        addTearDown(() => fixture.deleteSync(recursive: true));
        final pins = File('${fixture.path}/tool/release_toolchain_pins.json');
        pins.parent.createSync();
        pins.writeAsStringSync(
          jsonEncode({
            'flutter_version': '3.44.5',
            'framework_revision': 'a' * 40,
          }),
        );
        File('${fixture.path}/.flutter-version').writeAsStringSync('3.44.5');
        final proc = Directory('${fixture.path}/proc')..createSync();
        final files = _CacheProcessFiles(proc.path);
        Future<ReleaseInputs> prepare(String root) => prepareReleaseInputs(
          files: files,
          projectRoot: root,
          sdk: '$root/sdk',
          stage: Directory('$root/build/release-inputs'),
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
                File(
                  '${pkg.path}/signer.dart',
                ).writeAsStringSync('fixture signer source');
                final config = File('$root/.dart_tool/package_config.json');
                config.parent.createSync(recursive: true);
                config.writeAsStringSync(
                  jsonEncode({
                    'packages': [
                      {'name': 'pkg', 'rootUri': pkg.uri.toString()},
                    ],
                  }),
                );
                return ProcessResult(0, 0, '', '');
              },
        );
        ReleaseInputs? inputs;
        final events = <String>[];
        await executeAndroidBuildPlan(
          AndroidBuildPlan.resolve(BuildSelection.fromArguments(['--release'])),
          projectRoot: fixture.path,
          releaseInputsPreparer: (root) async => inputs = await prepare(root),
          sentryCliResolver: (_) async => '/fixture/sentry-cli',
          targetExecutor:
              ({
                required projectRoot,
                required target,
                required symbolDirApk,
                required symbolDirAab,
              }) async {
                expect(inputs!.cache.existsSync(), isTrue);
                expect(currentReleaseInputs, same(inputs));
                events.add(target.target.name);
                await _emitTargetOutputs(
                  expectedPubCache: inputs!.pubCache,
                  projectRoot: projectRoot,
                  target: target,
                  symbolDirApk: symbolDirApk,
                  symbolDirAab: symbolDirAab,
                );
              },
          sentryUploader:
              ({
                required context,
                required projectRoot,
                required symbolPath,
                required variantLabel,
              }) async {
                expect(inputs!.cache.existsSync(), isTrue);
                events.add('upload $variantLabel');
              },
        );
        expect(events, ['releaseApk', 'upload APK', 'appBundle', 'upload AAB']);
        expect(
          File('${inputs!.pubCache}/pkg/signer.dart').readAsStringSync(),
          'fixture signer source',
        );
        await inputs!.releaseCheckoutForTesting();
        if (Platform.isLinux) {
          final uncertainProcess = Directory('${proc.path}/123')..createSync();
          final kept = await prepare(fixture.path);
          expect(inputs!.cache.existsSync(), isTrue);
          expect(
            files.messages.single,
            allOf(contains(inputs!.pubCache), contains('in-use check failed')),
          );
          await kept.releaseCheckoutForTesting();
          uncertainProcess.deleteSync();
        }
        final next = await prepare(fixture.path);
        addTearDown(next.dispose);
        expect(inputs!.cache.existsSync(), isFalse);
        expect(next.cache.existsSync(), isTrue);
      },
    );

    test('one preflight context is reused for APK and AAB', () async {
      final fixture = await _createOrchestrationFixture(
        includeSentryConfig: true,
      );
      try {
        var preflights = 0;
        var cliLookups = 0;
        final contexts = <SentryUploadContext>[];
        final labels = <String>[];
        final plan = AndroidBuildPlan.resolve(
          BuildSelection.fromArguments(const ['--release']),
        );

        await executeAndroidBuildPlan(
          releaseInputsPreparer: _fixtureReleaseInputs,
          plan,
          projectRoot: fixture.path,
          sentryPreflight: (projectRoot, cliResolver) async {
            preflights++;
            return preflightSentryUpload(projectRoot, cliResolver);
          },
          sentryCliResolver: (projectRoot) async {
            cliLookups++;
            File(
              '$projectRoot/scripts/.sentryconfig',
            ).writeAsStringSync('must not be read again');
            return '/fixture/sentry-cli';
          },
          targetExecutor: _emitTargetOutputs,
          sentryUploader:
              ({
                required context,
                required projectRoot,
                required symbolPath,
                required variantLabel,
              }) async {
                contexts.add(context);
                labels.add(variantLabel);
              },
        );

        expect(preflights, 1);
        expect(cliLookups, 1);
        expect(labels, const ['APK', 'AAB']);
        expect(contexts, hasLength(2));
        expect(identical(contexts[0], contexts[1]), isTrue);
        expect(contexts.first.config.org, 'fixture-org');
        expect(contexts.first.cli, '/fixture/sentry-cli');
        for (final relative in [
          'build/app/outputs/flutter-apk/app-public-release.apk',
          'build/app/outputs/bundle/publicRelease/app-public-release.aab',
          'releases/v1.2.3/android/UnboundChat-1.2.3+4-store.apk',
          'releases/v1.2.3/android/UnboundChat-1.2.3+4-play.aab',
          'releases/v1.2.3/android/symbols/apk/obfuscation.map.json',
          'releases/v1.2.3/android/symbols/aab/obfuscation.map.json',
        ]) {
          expect(
            File('${fixture.path}/$relative').existsSync(),
            isTrue,
            reason: relative,
          );
        }
      } finally {
        if (fixture.existsSync()) fixture.deleteSync(recursive: true);
      }
    });
  });

  group('obfuscated Android builds', () {
    const projectRoot = '/workspace';
    const apkSymbols = '$projectRoot/build/symbols/android/apk';
    const aabSymbols = '$projectRoot/build/symbols/android/aab';
    const apkMap = '$apkSymbols/obfuscation.map.json';
    const aabMap = '$aabSymbols/obfuscation.map.json';
    late DateTime now;
    late _FakeAndroidBuildFileSystem fileSystem;
    late _CachedFlutterRunner runner;

    setUp(() {
      now = DateTime.utc(2026, 8, 3, 12);
      fileSystem = _FakeAndroidBuildFileSystem(projectRoot);
      runner = _CachedFlutterRunner(fileSystem, now: () => now);
    });

    Future<void> build(String target, String symbolDir) async {
      now = now.add(const Duration(seconds: 1));
      await buildObfuscatedAndroidTarget(
        projectRoot: projectRoot,
        target: target,
        backendProfile: DeploymentFixtures.production,
        symbolDir: symbolDir,
        fileSystem: fileSystem,
        flutterRunner: runner.call,
        clock: () => now,
      );
    }

    test(
      '--bundle then --release produces both fresh maps from one cache',
      () async {
        await build('appbundle', aabSymbols);
        await build('apk', apkSymbols);
        await build('appbundle', aabSymbols);

        expect(fileSystem.readFile(apkMap), 'fresh map 2');
        expect(fileSystem.readFile(aabMap), 'fresh map 3');
        expect(fileSystem.fileExists(fileSystem.debugAotStamp), isTrue);
        expect(fileSystem.fileExists(fileSystem.kernelStamp), isTrue);
      },
    );

    test(
      'release then bundle and repeated builds cannot reuse a map',
      () async {
        await build('apk', apkSymbols);
        await build('appbundle', aabSymbols);
        final firstApkMap = fileSystem.readFile(apkMap);
        final firstAabMap = fileSystem.readFile(aabMap);

        await build('appbundle', aabSymbols);
        await build('apk', apkSymbols);

        expect(fileSystem.readFile(aabMap), isNot(firstAabMap));
        expect(fileSystem.readFile(apkMap), isNot(firstApkMap));
      },
    );

    test(
      'a stale pre-existing map cannot satisfy the build contract',
      () async {
        fileSystem.writeFile(aabMap, 'stale map', fileSystem.initialTime);
        runner = _CachedFlutterRunner(
          fileSystem,
          now: () => now,
          emitStaleMap: true,
        );

        await expectLater(
          build('appbundle', aabSymbols),
          throwsA(
            isA<BuildFailure>().having(
              (error) => error.message,
              'message',
              contains('was not refreshed by this build'),
            ),
          ),
        );
      },
    );

    test('a missing map still refuses the release build', () async {
      runner = _CachedFlutterRunner(fileSystem, now: () => now, emitMap: false);

      await expectLater(
        build('appbundle', aabSymbols),
        throwsA(
          isA<BuildFailure>().having(
            (error) => error.message,
            'message',
            contains('Obfuscation map not found'),
          ),
        ),
      );
    });

    test('Store settings are rejected before files or cache are touched', () {
      var flutterRan = false;

      expect(
        () => buildObfuscatedAndroidTarget(
          projectRoot: projectRoot,
          target: 'appbundle',
          backendProfile: DeploymentFixtures.production,
          symbolDir: aabSymbols,
          hermesEnvironment: HermesBuildEnvironment.staging,
          fileSystem: fileSystem,
          flutterRunner: (projectRoot, arguments) async {
            flutterRan = true;
          },
        ),
        throwsA(isA<HermesBuildSettingsException>()),
      );
      expect(fileSystem.fileSystemReadCount, 0);
      expect(fileSystem.gradleDepfileInvalidated, isFalse);
      expect(fileSystem.releaseAotStampInvalidated, isFalse);
      expect(flutterRan, isFalse);
    });
  });

  group('Hermes Flutter arguments', () {
    const projectRoot = '/workspace';
    const apkSymbols = '$projectRoot/build/symbols/android/apk';
    const aabSymbols = '$projectRoot/build/symbols/android/aab';

    Future<List<List<String>>> emittedArguments(List<String> arguments) async {
      final selection = BuildSelection.fromArguments(arguments);
      final staging =
          selection.hermesEnvironment == HermesBuildEnvironment.staging;
      final plan = AndroidBuildPlan.resolve(
        selection,
        backendProfile: staging ? _syntheticInternalProfile() : null,
        definesFilePath: staging
            ? '$projectRoot/$internalStagingDefinesRelativePath'
            : null,
      );
      final fileSystem = _FakeAndroidBuildFileSystem(projectRoot);
      var now = DateTime.utc(2026, 8, 3, 12);
      final runner = _CachedFlutterRunner(fileSystem, now: () => now);

      for (final target in plan.targets) {
        now = now.add(const Duration(seconds: 1));
        await buildAndroidTarget(
          projectRoot: projectRoot,
          target: target,
          symbolDirApk: apkSymbols,
          symbolDirAab: aabSymbols,
          fileSystem: fileSystem,
          flutterRunner: runner.call,
          clock: () => now,
        );
      }
      return runner.calls;
    }

    for (final mode in ['--debug', '--release', '--bundle']) {
      for (final enabled in [false, true]) {
        test('$mode compiler receives explicit Guest=$enabled', () async {
          final calls = await emittedArguments([
            mode,
            '--hermes-environment=production',
            '--guest-admission=$enabled',
          ]);
          expect(calls, isNotEmpty);
          for (final arguments in calls) {
            expect(
              arguments.contains('--dart-define=UNBOUND_GUEST_ADMISSION=true'),
              enabled,
            );
          }
        });
      }
    }

    test('staging loads the fixed profile before executor starts', () async {
      var loaderCalls = 0;
      var executorCalls = 0;
      await runAndroidBuild(
        const ['--debug', '--hermes-environment=staging'],
        projectRoot: projectRoot,
        profileLoader: (path) {
          loaderCalls++;
          expect(path, '$projectRoot/$internalStagingDefinesRelativePath');
          return _syntheticInternalProfile();
        },
        executor: (plan) async {
          executorCalls++;
          expect(plan.targets, hasLength(1));
          expect(
            plan.targets.single.hermesSettings.environment,
            HermesBuildEnvironment.staging,
          );
        },
      );

      expect(loaderCalls, 1);
      expect(executorCalls, 1);
    });

    test('staging profile failure stops before executor', () {
      var executorCalls = 0;

      expect(
        () => runAndroidBuild(
          const ['--debug', '--hermes-environment=staging'],
          projectRoot: projectRoot,
          profileLoader: (_) => throw const BackendBuildProfileException(
            BackendBuildProfileFailure.identityMismatch,
          ),
          executor: (plan) async {
            executorCalls++;
          },
        ),
        throwsA(isA<BackendBuildProfileException>()),
      );
      expect(executorCalls, 0);
    });

    test('debug gets the exact staging defines', () async {
      expect(
        await emittedArguments(const [
          '--debug',
          '--hermes-environment=staging',
        ]),
        const [
          [
            'build',
            'apk',
            '--debug',
            '--flavor',
            'playInternalStaging',
            '--dart-define-from-file='
                '/workspace/config/staging.json',
          ],
        ],
      );
    });

    test('staging debug archive is distinct from public debug', () async {
      final fixture = await _createOrchestrationFixture();
      try {
        final plan = AndroidBuildPlan.resolve(
          BuildSelection.fromArguments(const [
            '--debug',
            '--hermes-environment=staging',
          ]),
          backendProfile: _syntheticInternalProfile(),
          definesFilePath:
              '${fixture.path}/$internalStagingDefinesRelativePath',
        );

        await executeAndroidBuildPlan(
          releaseInputsPreparer: _fixtureReleaseInputs,
          plan,
          projectRoot: fixture.path,
          targetExecutor: _emitTargetOutputs,
        );

        expect(
          File(
            '${fixture.path}/releases/v1.2.3/android/'
            'UnboundChat-1.2.3-internal-staging-debug.apk',
          ).existsSync(),
          isTrue,
        );
        expect(
          File(
            '${fixture.path}/releases/v1.2.3/android/'
            'UnboundChat-1.2.3-debug.apk',
          ).existsSync(),
          isFalse,
        );
      } finally {
        if (fixture.existsSync()) fixture.deleteSync(recursive: true);
      }
    });

    test('release gets exact off defines on its APK and AAB', () async {
      expect(
        await emittedArguments(const ['--release', '--hermes-environment=off']),
        const [
          [
            'build',
            'apk',
            '--release',
            '--obfuscate',
            '--split-debug-info=$apkSymbols',
            '--extra-gen-snapshot-options=--save-obfuscation-map='
                '$apkSymbols/obfuscation.map.json',
            '--dart-define=UNBOUND_AI_SAFETY_POLICY=store',
            '--flavor',
            'playPublic',
            '--dart-define-from-file=config/production.json',
            '--dart-define=UNBOUND_DISABLE_HERMES=true',
          ],
          [
            'build',
            'appbundle',
            '--release',
            '--obfuscate',
            '--split-debug-info=$aabSymbols',
            '--extra-gen-snapshot-options=--save-obfuscation-map='
                '$aabSymbols/obfuscation.map.json',
            '--dart-define=UNBOUND_AI_SAFETY_POLICY=store',
            '--flavor',
            'playPublic',
            '--dart-define-from-file=config/production.json',
            '--dart-define=UNBOUND_DISABLE_HERMES=true',
          ],
        ],
      );
    });

    test('direct APK is a separate build and AAB direct is rejected', () async {
      final arguments = await emittedArguments(const [
        '--release',
        '--apk-only',
        '--safety-mode=direct',
      ]);
      expect(arguments, hasLength(1));
      expect(
        arguments.single,
        contains('--dart-define=UNBOUND_AI_SAFETY_POLICY=direct'),
      );
      expect(
        arguments.single,
        contains('--dart-define=UNBOUND_UPDATE_SOURCE=direct'),
      );
      expect(arguments.single, contains('apk'));
      expect(
        () => BuildSelection.fromArguments(const [
          '--bundle',
          '--safety-mode=direct',
        ]),
        throwsFormatException,
      );
      expect(
        () => BuildSelection.fromArguments(const [
          '--release',
          '--safety-mode=direct',
        ]),
        throwsFormatException,
      );
    });

    test('store builds carry no update-source define', () async {
      final calls = await emittedArguments(const [
        '--release',
        '--hermes-environment=off',
      ]);
      expect(calls, hasLength(2));
      for (final arguments in calls) {
        expect(
          arguments.where(
            (argument) => argument.contains('UNBOUND_UPDATE_SOURCE'),
          ),
          isEmpty,
        );
      }
    });

    test('bundle gets the exact off define', () async {
      expect(await emittedArguments(const ['--bundle']), const [
        [
          'build',
          'appbundle',
          '--release',
          '--obfuscate',
          '--split-debug-info=$aabSymbols',
          '--extra-gen-snapshot-options=--save-obfuscation-map='
              '$aabSymbols/obfuscation.map.json',
          '--dart-define=UNBOUND_AI_SAFETY_POLICY=store',
          '--flavor',
          'playPublic',
          '--dart-define-from-file=config/production.json',
          '--dart-define=UNBOUND_DISABLE_HERMES=true',
        ],
      ]);
    });

    test('all gets exact off defines on all three targets', () async {
      expect(await emittedArguments(const ['--all']), const [
        [
          'build',
          'apk',
          '--debug',
          '--flavor',
          'playPublic',
          '--dart-define-from-file=config/production.json',
          '--dart-define=UNBOUND_DISABLE_HERMES=true',
        ],
        [
          'build',
          'apk',
          '--release',
          '--obfuscate',
          '--split-debug-info=$apkSymbols',
          '--extra-gen-snapshot-options=--save-obfuscation-map='
              '$apkSymbols/obfuscation.map.json',
          '--dart-define=UNBOUND_AI_SAFETY_POLICY=store',
          '--flavor',
          'playPublic',
          '--dart-define-from-file=config/production.json',
          '--dart-define=UNBOUND_DISABLE_HERMES=true',
        ],
        [
          'build',
          'appbundle',
          '--release',
          '--obfuscate',
          '--split-debug-info=$aabSymbols',
          '--extra-gen-snapshot-options=--save-obfuscation-map='
              '$aabSymbols/obfuscation.map.json',
          '--dart-define=UNBOUND_AI_SAFETY_POLICY=store',
          '--flavor',
          'playPublic',
          '--dart-define-from-file=config/production.json',
          '--dart-define=UNBOUND_DISABLE_HERMES=true',
        ],
      ]);
    });

    test('staging rejects every shippable selection before execution', () {
      for (final buildFlag in ['--release', '--bundle', '--all']) {
        var executorRan = false;

        expect(
          () => runAndroidBuild(
            [buildFlag, '--hermes-environment=staging'],
            executor: (plan) async {
              executorRan = true;
            },
            projectRoot: projectRoot,
            profileLoader: (_) => _syntheticInternalProfile(),
          ),
          throwsA(isA<HermesBuildSettingsException>()),
          reason: buildFlag,
        );
        expect(executorRan, isFalse, reason: buildFlag);
      }
    });
  });

  test('CLI mode errors are bounded and never repeat caller input', () async {
    final fixture = await _createIsolatedBuildAndroidCliFixture();
    try {
      final dartExecutable = await _resolveDartExecutable();
      final copiedTool = File('${fixture.path}/tool/build_android.dart');
      expect(
        copiedTool.readAsBytesSync(),
        File('tool/build_android.dart').readAsBytesSync(),
      );
      expect(File('${fixture.path}/pubspec.yaml').existsSync(), isFalse);
      expect(Directory('${fixture.path}/android').existsSync(), isFalse);
      expect(Directory('${fixture.path}/assets').existsSync(), isFalse);
      expect(
        File('${fixture.path}/scripts/.sentryconfig').existsSync(),
        isFalse,
      );

      for (final arguments in [
        const ['--hermes-environment=private-do-not-repeat'],
        const [
          '--hermes-environment=off',
          '--hermes-environment=private-do-not-repeat',
        ],
      ]) {
        final result = await Process.run(
          dartExecutable,
          [copiedTool.absolute.path, ...arguments],
          workingDirectory: fixture.path,
          runInShell: Platform.isWindows,
        );
        final output = result.stdout as String;
        final error = result.stderr as String;

        expect(result.exitCode, 2);
        expect(output, isEmpty);
        expect(error, startsWith('ERROR: '));
        expect(error, isNot(contains('private-do-not-repeat')));
        expect(error.length, lessThanOrEqualTo(180));
        expect(Directory('${fixture.path}/build').existsSync(), isFalse);
        expect(Directory('${fixture.path}/releases').existsSync(), isFalse);
      }
    } finally {
      if (fixture.existsSync()) fixture.deleteSync(recursive: true);
    }
  });

  test('the tool carries no absolute developer path', () {
    // The PowerShell original hardcoded one developer's Windows home, which
    // is exactly why it could not run on this machine.
    final source = File('tool/build_android.dart').readAsStringSync();
    expect(source, isNot(contains(RegExp(r'[A-Za-z]:\\Users'))));
    expect(source, isNot(contains('/home/')));
  });

  test(
    'build planning uses the selected project outside the checkout',
    () async {
      final fixture = Directory.systemTemp.createTempSync('android-project-');
      addTearDown(() => fixture.deleteSync(recursive: true));
      final config = File('${fixture.path}/config/production.json');
      config.parent.createSync();
      config.writeAsStringSync(
        jsonEncode(DeploymentFixtures.values('production')),
      );
      AndroidBuildPlan? executed;
      await runAndroidBuild(
        const ['--debug'],
        projectRoot: fixture.path,
        executor: (plan) async {
          executed = plan;
        },
      );
      expect(executed, isNotNull);
      expect(executed!.targets.single.target, AndroidBuildTarget.debugApk);
      expect(
        executed!.targets.single.hermesSettings.definesFilePath,
        config.path,
      );
      config.writeAsStringSync('{}');
      var executedInvalid = false;
      await expectLater(
        () => runAndroidBuild(
          const ['--debug'],
          projectRoot: fixture.path,
          executor: (_) async {
            executedInvalid = true;
          },
        ),
        throwsA(isA<BackendBuildProfileException>()),
      );
      expect(executedInvalid, isFalse);
      expect(Directory('${fixture.path}/build').existsSync(), isFalse);
      expect(Directory('${fixture.path}/releases').existsSync(), isFalse);
    },
  );
}

class _CacheProcessFiles extends ReleaseInputFiles {
  _CacheProcessFiles(this.procRoot);
  @override
  final String procRoot;
  final messages = <String>[];
  @override
  void report(String message) => messages.add(message);
}
