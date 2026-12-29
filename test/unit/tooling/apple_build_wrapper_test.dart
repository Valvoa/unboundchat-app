// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  group(
    'Apple build wrapper command contracts',
    () {
      for (final platform in ['ios', 'macos']) {
        test(
          '$platform forwards explicit Guest through the resolver',
          () async {
            for (final enabled in [false, true]) {
              for (final environment in ['off', 'production']) {
                for (final mode in ['--debug', '--archive-only']) {
                  final fixture = await _Fixture.create(platform);
                  final result = await fixture.run([
                    mode,
                    '--hermes-environment=$environment',
                    '--guest-admission=$enabled',
                  ]);
                  expect(result.exitCode, 0, reason: '${result.stderr}');
                  fixture.expectDefine(
                    environment,
                    mode == '--debug' ? 'development' : 'store',
                    guestAdmission: enabled,
                  );
                }
              }
            }
          },
        );

        test(
          '$platform rejects malformed options before any build side effects',
          () async {
            for (final options in <List<String>>[
              ['--hermes-environment=staging'],
              ['--hermes-environment=Production'],
              ['--hermes-environment='],
              ['--hermes-environment=off', '--hermes-environment=production'],
              ['--guest-admission'],
              ['--guest-admission='],
              ['--guest-admission=yes'],
              ['--guest-admission=True'],
              ['--guest-admission=true', '--guest-admission=false'],
              ['--guest-admission=false', '--guest-admission=false'],
              ['--unknown'],
              ['--debug', '--upload'],
              ['--archive-only', '--upload'],
              ['--upload', '--archive-only'],
              ['--archive-only', '--debug'],
              ['--archive-only', '--simulator'],
              ['--archive-only', '--skip-sentry-upload'],
              if (platform == 'ios') ['--simulator', '--upload'],
              if (platform == 'macos') ...[
                ['--debug', '--export'],
                ['--export', '--upload'],
                ['--archive-only', '--export'],
              ],
            ]) {
              final fixture = await _Fixture.create(platform);
              final sentinel = File(
                '${fixture.root.path}/build/$platform/archive/sentinel',
              )..createSync(recursive: true);
              final result = await fixture.run(options);
              expect(result.exitCode, isNot(0), reason: '$platform $options');
              expect(fixture.calls, isEmpty);
              expect(sentinel.existsSync(), isTrue);
            }
          },
        );

        test(
          '$platform preserves selected SDK and forwards debug Hermes without flavor',
          () async {
            for (final environment in [null, 'off', 'production']) {
              final fixture = await _Fixture.create(platform);
              fixture.rejectCredentials();
              final result = await fixture.run([
                '--debug',
                if (environment != null) '--hermes-environment=$environment',
              ]);
              expect(result.exitCode, 0, reason: '${result.stderr}');
              fixture.expectDefine(environment ?? 'off', 'development');
              expect(
                fixture.calls.where((c) => c.first == 'xcodebuild'),
                isEmpty,
              );
              expect(fixture.calls.where((c) => c.first == 'xcrun'), isEmpty);
            }
          },
        );

        test(
          '$platform archive-only exports with installed profiles and required symbols',
          () async {
            for (final absentConfig in [false, true]) {
              final fixture = await _Fixture.create(platform);
              if (absentConfig) {
                File(
                  '${fixture.root.path}/scripts/.appstoreconnect',
                ).deleteSync();
              } else {
                fixture.rejectCredentials();
              }
              Directory(
                '${fixture.root.path}/fixture-keys',
              ).deleteSync(recursive: true);
              final result = await fixture.run(['--archive-only']);
              expect(
                result.exitCode,
                0,
                reason: '${result.stdout}\n${result.stderr}',
              );
              fixture.expectDefine('off', 'store');
              expect(fixture.flutterCall, contains('--obfuscate'));
              expect(
                fixture.flutterCall,
                contains(platform == 'ios' ? '--no-codesign' : '--config-only'),
              );
              final xcode = fixture.calls
                  .where((c) => c.first == 'xcodebuild')
                  .toList();
              expect(xcode.map((c) => c[1]), ['archive', '-exportArchive']);
              for (final call in xcode) {
                expect(call, isNot(contains('')));
                expect(
                  call.any(
                    (a) =>
                        a.contains('allowProvisioning') ||
                        a.contains('authenticationKey'),
                  ),
                  isFalse,
                );
              }
              expect(fixture.calls.where((c) => c.first == 'xcrun'), isEmpty);
              final sentry = fixture.calls
                  .where((c) => c.first == 'sentry-cli')
                  .toList();
              expect(sentry, hasLength(3));
              expect(sentry.map((c) => c.last), [
                '${fixture.root.path}/build/symbols/$platform',
                '${fixture.root.path}/build/symbols/$platform/obfuscation.map.json',
                '${fixture.root.path}/build/$platform/archive/Runner.xcarchive/dSYMs',
              ]);
              for (final path in [
                'UnboundChat-1.2.3.${platform == 'ios' ? 'ipa' : 'pkg'}',
                'symbols/obfuscation.map.json',
                'symbols/app.symbols',
                'dSYMs/fixture.dSYM',
              ]) {
                expect(
                  File(
                    '${fixture.root.path}/releases/v1.2.3/$platform/$path',
                  ).existsSync(),
                  isTrue,
                  reason: path,
                );
              }
              final plist = File(
                '$platform/ExportOptions.plist',
              ).readAsStringSync();
              expect(
                RegExp(
                  r'<key>destination</key>\s*<string>export</string>',
                ).hasMatch(plist),
                isTrue,
              );
            }
          },
        );

        test('$platform archive-only rebuilds a cached AOT snapshot', () async {
          final fixture = await _Fixture.create(platform);
          File('${fixture.root.path}/.dart_tool/flutter_build/stale')
            ..createSync(recursive: true)
            ..writeAsStringSync('cached snapshot');
          final result = await fixture.run(['--archive-only']);
          expect(
            result.exitCode,
            0,
            reason: '${result.stdout}\n${result.stderr}',
          );
          expect(
            File(
              '${fixture.root.path}/.dart_tool/flutter_build/stale',
            ).existsSync(),
            isFalse,
          );
          expect(
            File(
              '${fixture.root.path}/build/symbols/$platform/obfuscation.map.json',
            ).existsSync(),
            isTrue,
          );
        });

        test(
          '$platform archive-only propagates build/export/Sentry failures',
          () async {
            for (final stage in [
              'flutter',
              'archive',
              'export',
              'sentry-cli',
            ]) {
              final fixture = await _Fixture.create(platform);
              final result = await fixture.run(
                ['--archive-only'],
                environment: {'MOCK_FAIL_STAGE': stage},
              );
              expect(
                result.exitCode,
                23,
                reason: '$stage ${result.stdout}\n${result.stderr}',
              );
              expect(fixture.calls.where((c) => c.first == 'xcrun'), isEmpty);
              final calls = fixture.calls;
              expect(
                calls.last.first,
                stage == 'flutter' || stage == 'sentry-cli'
                    ? stage
                    : 'xcodebuild',
              );
              if (stage == 'archive' || stage == 'export') {
                expect(
                  calls.last[1],
                  stage == 'archive' ? 'archive' : '-exportArchive',
                );
              }
            }
          },
        );

        test(
          '$platform archive-only rejects missing outputs despite stale files and skip-clean',
          () async {
            for (final missing in ['map', 'symbols', 'dsyms', 'package']) {
              final fixture = await _Fixture.create(platform);
              for (final relative in [
                'symbols/$platform/obfuscation.map.json',
                'symbols/$platform/app.symbols',
                '$platform/archive/Runner.xcarchive/dSYMs/old.dSYM',
                '$platform/${platform == 'ios' ? 'ipa/stale.ipa' : 'pkg/stale.pkg'}',
              ]) {
                File('${fixture.root.path}/build/$relative')
                  ..createSync(recursive: true)
                  ..writeAsStringSync('stale');
              }
              final result = await fixture.run(
                ['--archive-only', '--skip-clean'],
                environment: {'MOCK_MISSING': missing},
              );
              expect(
                result.exitCode,
                isNot(0),
                reason: '$missing ${result.stdout}\n${result.stderr}',
              );
              expect(
                fixture.calls.where(
                  (c) => c.first == 'sentry-cli' || c.first == 'xcrun',
                ),
                isEmpty,
              );
              expect(
                Directory('${fixture.root.path}/releases').existsSync(),
                isFalse,
              );
            }
          },
        );

        test(
          '$platform archive-only still requires export and Sentry configuration',
          () async {
            for (final config in [
              '$platform/ExportOptions.plist',
              'scripts/.sentryconfig',
            ]) {
              final fixture = await _Fixture.create(platform);
              File('${fixture.root.path}/$config').deleteSync();
              final result = await fixture.run(['--archive-only']);
              expect(result.exitCode, isNot(0), reason: config);
              expect(
                fixture.calls.where(
                  (c) => c.first == 'sentry-cli' || c.first == 'xcrun',
                ),
                isEmpty,
              );
              if (config.endsWith('.plist')) {
                expect(
                  fixture.calls.where(
                    (c) => c.first == 'flutter' || c.first == 'xcodebuild',
                  ),
                  isEmpty,
                );
              }
            }
          },
        );

        test(
          '$platform default release stays off and preserves symbols/Sentry',
          () async {
            final fixture = await _Fixture.create(platform);
            final result = await fixture.run([]);
            expect(result.exitCode, 0, reason: '${result.stderr}');
            fixture.expectDefine('off', 'store');
            expect(fixture.flutterCall, contains('--obfuscate'));
            expect(
              fixture.flutterCall.any(
                (a) => a.startsWith('--split-debug-info='),
              ),
              isTrue,
            );
            for (final call in fixture.calls.where(
              (c) => c.first == 'sentry-cli',
            )) {
              expect(call.take(3), ['sentry-cli', 'debug-files', 'upload']);
              expect(call, isNot(contains('')));
              expect(call, isNot(contains('--url')));
            }
            expect(
              fixture.calls.where((c) => c.first == 'sentry-cli').length,
              greaterThanOrEqualTo(2),
            );
            expect(fixture.calls.where((c) => c.first == 'xcrun'), isEmpty);
          },
        );

        test(
          '$platform resolver failure stops before cleaning or compilation',
          () async {
            final fixture = await _Fixture.create(platform);
            final sentinel = File(
              '${fixture.root.path}/build/$platform/${platform == 'ios' ? 'archive' : 'Build/Products/Release'}/sentinel',
            )..createSync(recursive: true);
            final result = await fixture.run(
              [],
              environment: {'MOCK_RESOLVER_FAIL': '1'},
            );
            expect(result.exitCode, isNot(0));
            expect(sentinel.existsSync(), isTrue);
            expect(fixture.calls.map((c) => c.first), ['dart']);
          },
        );
      }

      for (final platform in ['ios', 'macos']) {
        test(
          '$platform preserves custom Sentry URL as one optional argument',
          () async {
            const url = 'https://sentry.example.invalid/a path?one=1&two=2';
            final fixture = await _Fixture.create(platform);
            File(
              '${fixture.root.path}/scripts/.sentryconfig',
            ).writeAsStringSync("SENTRY_URL='$url'\n", mode: FileMode.append);
            final result = await fixture.run([
              if (platform == 'macos') '--export',
            ]);
            expect(result.exitCode, 0, reason: '${result.stderr}');
            final uploads = fixture.calls.where((c) => c.first == 'sentry-cli');
            expect(uploads.length, greaterThanOrEqualTo(2));
            for (final call in uploads) {
              expect(call.take(5), [
                'sentry-cli',
                '--url',
                url,
                'debug-files',
                'upload',
              ]);
            }
          },
        );
      }

      for (final platform in ['ios', 'macos']) {
        test(
          '$platform bootstraps missing SDK commands through Homebrew',
          () async {
            final fixture = await _Fixture.create(platform);
            final toolPath = fixture.coreToolPath();
            final result = await fixture.run(
              ['--debug'],
              environment: {'PATH': toolPath},
            );
            expect(result.exitCode, 0, reason: '${result.stderr}');
            expect(fixture.calls.map((c) => c.first), [
              'brew',
              'dart',
              'flutter',
            ]);
            expect(
              fixture.flutterCall,
              contains('--dart-define=UNBOUND_DISABLE_HERMES=true'),
            );
          },
        );

        test('$platform bootstrap failure preserves build artifacts', () async {
          final fixture = await _Fixture.create(platform);
          final toolPath = fixture.coreToolPath();
          final sentinel = File(
            '${fixture.root.path}/build/$platform/${platform == 'ios' ? 'archive' : 'Build/Products/Release'}/sentinel',
          )..createSync(recursive: true);
          final result = await fixture.run(
            [],
            environment: {'PATH': toolPath, 'MOCK_BREW_FAIL': '1'},
          );
          expect(result.exitCode, isNot(0));
          expect(result.stderr, contains('Homebrew could not prepare'));
          expect(fixture.calls.map((c) => c.first), ['brew']);
          expect(sentinel.existsSync(), isTrue);
        });
      }

      test(
        'iOS simulator receives production defines without loading signing credentials',
        () async {
          final fixture = await _Fixture.create('ios');
          fixture.rejectCredentials();
          final result = await fixture.run([
            '--simulator',
            '--hermes-environment=production',
          ]);
          expect(result.exitCode, 0, reason: '${result.stderr}');
          fixture.expectDefine('production', 'development');
          expect(fixture.flutterCall, contains('--simulator'));
        },
      );

      test(
        'macOS export creates signed artifact path without publishing',
        () async {
          final fixture = await _Fixture.create('macos');
          final result = await fixture.run([
            '--export',
            '--hermes-environment=production',
          ]);
          expect(result.exitCode, 0, reason: '${result.stderr}');
          fixture.expectDefine('production', 'store');
          expect(fixture.flutterCall, contains('--config-only'));
          expect(
            fixture.calls
                .where((c) => c.first == 'xcodebuild')
                .map((c) => c[1]),
            ['archive', '-exportArchive'],
          );
          expect(fixture.calls.where((c) => c.first == 'xcrun'), isEmpty);
          expect(
            File(
              '${fixture.root.path}/releases/v1.2.3/macos/UnboundChat-1.2.3.pkg',
            ).existsSync(),
            isTrue,
          );
          expect(
            File(
              '${fixture.root.path}/releases/v1.2.3/macos/symbols/obfuscation.map.json',
            ).existsSync(),
            isTrue,
          );
          expect(
            Directory(
              '${fixture.root.path}/releases/v1.2.3/macos/dSYMs',
            ).existsSync(),
            isTrue,
          );
          final plist = File('macos/ExportOptions.plist').readAsStringSync();
          expect(
            RegExp(
              r'<key>destination</key>\s*<string>export</string>',
            ).hasMatch(plist),
            isTrue,
          );
        },
      );

      for (final platform in ['ios', 'macos']) {
        test(
          '$platform only explicit upload publishes, after successful Sentry upload',
          () async {
            final fixture = await _Fixture.create(platform);
            final result = await fixture.run([
              '--upload',
              '--hermes-environment=production',
            ]);
            expect(result.exitCode, 0, reason: '${result.stderr}');
            fixture.expectDefine('production', 'store');
            final calls = fixture.calls;
            final upload = calls.indexWhere((c) => c.first == 'xcrun');
            expect(
              upload,
              greaterThan(calls.lastIndexWhere((c) => c.first == 'sentry-cli')),
            );
            expect(calls[upload], contains('--upload-app'));
            for (final call in calls.where((c) => c.first == 'xcodebuild')) {
              expect(call, contains('-allowProvisioningUpdates'));
              expect(call, contains('-authenticationKeyPath'));
              expect(call, contains('-authenticationKeyID'));
              expect(call, contains('-authenticationKeyIssuerID'));
            }
            expect(calls.where((c) => c.first == 'xcrun'), hasLength(1));

            final failed = await _Fixture.create(platform);
            final failure = await failed.run(
              ['--upload'],
              environment: {'MOCK_SENTRY_FAIL': '1'},
            );
            expect(failure.exitCode, isNot(0));
            expect(failed.calls.where((c) => c.first == 'xcrun'), isEmpty);
          },
        );
      }

      for (final platform in ['ios', 'macos']) {
        test(
          '$platform hides an inherited Sentry token from every native command',
          () async {
            for (final options in <List<String>>[
              if (platform == 'ios') ['--simulator'],
              ['--debug'],
              [],
              if (platform == 'macos') ['--export'],
              ['--archive-only'],
              ['--upload'],
            ]) {
              final fixture = await _Fixture.create(platform);
              final result = await fixture.run(options);
              expect(
                result.exitCode,
                0,
                reason: '$options ${result.stdout}\n${result.stderr}',
              );

              final native = fixture.tokenClassesFor(const [
                'flutter',
                'xcodebuild',
                'xcrun',
                'codesign',
              ]).toList();
              expect(native, isNotEmpty, reason: '$options');
              for (final row in native) {
                expect(
                  row.last,
                  'absent',
                  reason: '${row.first} saw a token for $platform $options',
                );
              }

              final uploads = fixture.tokenClassesFor(const [
                'sentry-cli',
              ]).toList();
              final skipsSentry =
                  options.contains('--debug') ||
                  options.contains('--simulator');
              if (skipsSentry) {
                expect(uploads, isEmpty, reason: '$options');
              } else {
                expect(
                  uploads.length,
                  greaterThanOrEqualTo(2),
                  reason: '$options',
                );
                for (final row in uploads) {
                  expect(row.last, 'config', reason: '$options');
                }
              }

              expect(
                fixture.sentinelLeaks(result),
                isEmpty,
                reason: '$options',
              );
            }
          },
        );

        test(
          '$platform fails the build when the scoped Sentry upload fails',
          () async {
            final fixture = await _Fixture.create(platform);
            final result = await fixture.run(
              ['--archive-only'],
              environment: {'MOCK_SENTRY_FAIL': '1'},
            );
            expect(result.exitCode, isNot(0));
            expect(
              fixture.tokenClassesFor(const ['sentry-cli']).first.last,
              'config',
            );
            for (final row in fixture.tokenClassesFor(const [
              'flutter',
              'xcodebuild',
              'xcrun',
              'codesign',
            ])) {
              expect(row.last, 'absent', reason: row.first);
            }
            expect(fixture.sentinelLeaks(result), isEmpty);
          },
        );
      }
    },
    skip: Platform.isWindows
        ? 'Apple shell wrappers require a POSIX host; native Apple validation is separate.'
        : false,
  );
}

/// Synthetic stand-in for a token an outer caller already exported. It is not
/// a credential and must never reach a Flutter or Xcode child process.
const _inheritedToken = 'inherited-sentinel-not-a-real-token';

/// Synthetic stand-in for the value `scripts/.sentryconfig` supplies. Only the
/// Sentry upload steps may see it.
const _configToken = 'sentryconfig-synthetic-not-a-real-token';

class _Fixture {
  _Fixture(this.root, this.platform);
  final Directory root;
  final String platform;

  static Future<_Fixture> create(String platform) async {
    final fixtureRoot = Directory('build/test-apple-build-wrapper')
      ..createSync(recursive: true);
    final root = fixtureRoot.absolute.createTempSync('apple-build-wrapper-');
    addTearDown(() => root.deleteSync(recursive: true));
    void write(String path, String content) {
      File('${root.path}/$path')
        ..createSync(recursive: true)
        ..writeAsStringSync(content);
    }

    // Redirect only the bootstrap executable and private-key directory in this
    // disposable script copy; keep the actual SDK-selection logic under test.
    final source = File('scripts/build_$platform.sh')
        .readAsStringSync()
        .replaceAll(r'$HOME/.appstoreconnect', '${root.path}/fixture-keys')
        .replaceAll('/opt/homebrew/bin/brew', '${root.path}/bin/brew');
    write('scripts/build_$platform.sh', source);
    write(
      'scripts/sentry_cli.sh',
      File('scripts/sentry_cli.sh').readAsStringSync(),
    );
    write('pubspec.yaml', 'version: 1.2.3+4\n');
    write(
      'scripts/.appstoreconnect',
      'ASC_KEY_ID=fixture\nASC_ISSUER_ID=fixture\n',
    );
    write(
      'fixture-keys/private_keys/AuthKey_fixture.p8',
      'synthetic fixture, not a key',
    );
    write(
      'scripts/.sentryconfig',
      'SENTRY_ORG=fixture\nSENTRY_PROJECT=fixture\n'
          'SENTRY_AUTH_TOKEN=$_configToken\n',
    );
    write(
      '$platform/ExportOptions.plist',
      File('$platform/ExportOptions.plist').readAsStringSync(),
    );
    for (final command in [
      'brew',
      'dart',
      'flutter',
      'xcodebuild',
      'xcrun',
      'sentry-cli',
      'codesign',
      'ditto',
      'hdiutil',
    ]) {
      write('bin/$command', _mockCommand);
      final chmod = await Process.run('chmod', [
        '+x',
        '${root.path}/bin/$command',
      ]);
      expect(chmod.exitCode, 0);
    }
    for (final command in ['dart', 'flutter']) {
      write('bootstrap-bin/$command', _mockCommand);
      final chmod = await Process.run('chmod', [
        '+x',
        '${root.path}/bootstrap-bin/$command',
      ]);
      expect(chmod.exitCode, 0);
    }
    return _Fixture(root, platform);
  }

  String coreToolPath() {
    final directory = Directory('${root.path}/core-tools')..createSync();
    for (final command in [
      'bash',
      'basename',
      'env',
      'dirname',
      'grep',
      'sed',
      'rm',
      'mkdir',
      'touch',
    ]) {
      final source = [
        '/usr/bin/$command',
        '/bin/$command',
      ].firstWhere((path) => File(path).existsSync());
      Link('${directory.path}/$command').createSync(source);
    }
    return directory.path;
  }

  void rejectCredentials() => File(
    '${root.path}/scripts/.appstoreconnect',
  ).writeAsStringSync('exit 77\n');

  Future<ProcessResult> run(
    List<String> options, {
    Map<String, String> environment = const {},
  }) => Process.run(
    'bash',
    ['${root.path}/scripts/build_$platform.sh', ...options],
    environment: {
      'PATH': '${root.path}/bin:${Platform.environment['PATH']}',
      'MOCK_ROOT': root.path,
      // Every wrapper run starts from a caller that already exported a token,
      // which is the situation the isolation must survive.
      'SENTRY_AUTH_TOKEN': _inheritedToken,
      'MOCK_SENTINEL': _inheritedToken,
      'MOCK_CONFIG_TOKEN': _configToken,
      ...environment,
    },
  );

  List<List<String>> get calls {
    final file = File('${root.path}/commands.log');
    if (!file.existsSync()) return [];
    return file
        .readAsLinesSync()
        .map((line) => line.split('\u0000')..removeLast())
        .toList();
  }

  List<String> get flutterCall =>
      calls.singleWhere((c) => c.first == 'flutter');

  /// One `[command, tokenClass]` row per mock invocation, where `tokenClass`
  /// is `absent`, `config`, `sentinel` or `other`. The recorded classes are
  /// derived inside the mock so no token value is ever written to disk.
  List<List<String>> get tokenClasses {
    final file = File('${root.path}/tokens.log');
    if (!file.existsSync()) return [];
    return file
        .readAsLinesSync()
        .map((line) => line.split('\u0000')..removeLast())
        .toList();
  }

  Iterable<List<String>> tokenClassesFor(Iterable<String> commands) =>
      tokenClasses.where((row) => commands.contains(row.first));

  /// Every fixture path (plus the captured streams) that contains the
  /// inherited sentinel, which must always be empty.
  List<String> sentinelLeaks(ProcessResult result) {
    final leaks = <String>[
      if ('${result.stdout}'.contains(_inheritedToken)) '<stdout>',
      if ('${result.stderr}'.contains(_inheritedToken)) '<stderr>',
    ];
    for (final entity in root.listSync(recursive: true)) {
      if (entity is! File) continue;
      String contents;
      try {
        contents = entity.readAsStringSync();
      } on FileSystemException {
        continue;
      }
      if (contents.contains(_inheritedToken)) leaks.add(entity.path);
    }
    return leaks;
  }

  void expectDefine(
    String environment,
    String artifact, {
    bool? guestAdmission,
  }) {
    expect(calls.first, [
      'dart',
      'run',
      'tool/resolve_hermes_build_settings.dart',
      '--environment=$environment',
      '--artifact=$artifact',
      '--defines-file=config/production.json',
      '--dart-defines-only',
      if (guestAdmission != null) '--guest-admission=$guestAdmission',
    ]);
    expect(
      flutterCall,
      contains('--dart-define-from-file=config/production.json'),
    );
    expect(
      flutterCall.contains('--dart-define=UNBOUND_DISABLE_HERMES=true'),
      environment == 'off',
    );
    expect(flutterCall, isNot(contains('--flavor')));
    expect(
      flutterCall.where(
        (a) => a.startsWith('--dart-define=UNBOUND_GUEST_ADMISSION='),
      ),
      guestAdmission == true
          ? ['--dart-define=UNBOUND_GUEST_ADMISSION=true']
          : isEmpty,
    );
  }
}

const _mockCommand = r'''#!/bin/bash
set -eu
name="$(basename "$0")"
printf '%s\0' "$name" "$@" >> "$MOCK_ROOT/commands.log"
printf '\n' >> "$MOCK_ROOT/commands.log"
# Record only which synthetic value this process inherited, never the value
# itself, so a leak can be asserted without writing a credential anywhere.
token_class=absent
if [ -n "${SENTRY_AUTH_TOKEN+set}" ]; then
  token_class=other
  if [ "$SENTRY_AUTH_TOKEN" = "${MOCK_SENTINEL-}" ]; then
    token_class=sentinel
  elif [ "$SENTRY_AUTH_TOKEN" = "${MOCK_CONFIG_TOKEN-}" ]; then
    token_class=config
  fi
fi
printf '%s\0%s\0\n' "$name" "$token_class" >> "$MOCK_ROOT/tokens.log"
stage="$name"
if [ "$name" = xcodebuild ]; then
  case "$1" in archive) stage=archive ;; -exportArchive) stage=export ;; esac
fi
[ "${MOCK_FAIL_STAGE:-}" != "$stage" ] || exit 23
write_symbols() {
  [ ! -f "$MOCK_ROOT/.dart_tool/flutter_build/stale" ] || return 0
  mkdir -p "$symbols"
  [ "${MOCK_MISSING:-}" = map ] || printf '{}' > "$symbols/obfuscation.map.json"
  [ "${MOCK_MISSING:-}" = symbols ] || touch "$symbols/app.symbols"
}
case "$name" in
  brew)
    [ "${MOCK_BREW_FAIL:-0}" != 1 ] || exit 3
    printf '%s\n' 'export PATH="$MOCK_ROOT/bootstrap-bin:$PATH"'
    ;;
  dart)
    [ "${MOCK_RESOLVER_FAIL:-0}" != 1 ] || exit 3
    printf '%s\n' '--dart-define-from-file=config/production.json'
    for arg do
      case "$arg" in
        --environment=off) printf '%s\n' '--dart-define=UNBOUND_DISABLE_HERMES=true' ;;
        --guest-admission=true) printf '%s\n' '--dart-define=UNBOUND_GUEST_ADMISSION=true' ;;
      esac
    done
    ;;
  flutter)
    platform="$2"
    symbols=''
    config_only=false
    for arg do
      case "$arg" in
        --split-debug-info=*) symbols="${arg#--split-debug-info=}" ;;
        --config-only) config_only=true ;;
      esac
    done
    if [ -n "$symbols" ]; then
      if [ "$config_only" = true ]; then
        printf '%s' "$symbols" > "$MOCK_ROOT/symbol-path"
      else
        write_symbols
      fi
    fi
    mkdir -p "$MOCK_ROOT/build/$platform/Build/Products/Release/unboundchat.app"
    ;;
  xcodebuild)
    previous=''
    for arg do
      if [ "$previous" = -archivePath ] && [ "$1" = archive ]; then
        mkdir -p "$arg"
        if [ "${MOCK_MISSING:-}" != dsyms ]; then
          mkdir -p "$arg/dSYMs"; touch "$arg/dSYMs/fixture.dSYM"
        fi
        if [ -f "$MOCK_ROOT/symbol-path" ]; then
          symbols="$(cat "$MOCK_ROOT/symbol-path")"
          write_symbols
        fi
      fi
      if [ "$previous" = -exportPath ] && [ "${MOCK_MISSING:-}" != package ]; then
        mkdir -p "$arg"
        case "$arg" in */ios/*) touch "$arg/fixture.ipa" ;; *) touch "$arg/fixture.pkg" ;; esac
      fi
      previous="$arg"
    done
    ;;
  sentry-cli) [ "${MOCK_SENTRY_FAIL:-0}" != 1 ] || exit 3 ;;
  codesign) echo 'Authority=fixture' ;;
  ditto|hdiutil) for arg do output="$arg"; done; touch "$output" ;;
esac
''';
