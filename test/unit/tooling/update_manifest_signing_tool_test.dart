// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/update/update_info.dart';

void main() {
  late Directory temporaryDirectory;
  late String signingKey;

  setUp(() {
    temporaryDirectory = Directory.systemTemp.createTempSync(
      'unboundchat-manifest-tool-',
    );
    signingKey = base64Url
        .encode(Uint8List.fromList(List<int>.generate(32, (index) => index)))
        .replaceAll('=', '');
  });

  tearDown(() {
    temporaryDirectory.deleteSync(recursive: true);
  });

  Future<ProcessResult> runTool(
    List<String> arguments, {
    Map<String, String> environment = const <String, String>{},
    String? workingDirectory,
  }) {
    final toolPath = workingDirectory == null
        ? 'tool/sign_update_manifest.dart'
        : File('tool/sign_update_manifest.dart').absolute.path;
    return Process.run(
      'dart',
      <String>['run', toolPath, ...arguments],
      workingDirectory: workingDirectory,
      environment: <String, String>{
        ...Platform.environment,
        'UNBOUNDCHAT_UPDATE_MANIFEST_PRIVATE_KEY': signingKey,
        ...environment,
      },
    );
  }

  void writeKeyFile(String path) {
    File(path)
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('UPDATE_MANIFEST_PRIVATE_KEY=$signingKey\n');
  }

  test(
    'verify accepts the signed release identity',
    () async {
      final payload = File('${temporaryDirectory.path}/payload.json')
        ..writeAsStringSync(
          jsonEncode(<String, Object>{
            'manifest_version': 2,
            'version': '1.5.50',
            'build_number': 435,
          }),
        );
      final manifest = File('${temporaryDirectory.path}/manifest.json');

      final sign = await runTool(<String>[
        'sign',
        '--input',
        payload.path,
        '--output',
        manifest.path,
      ]);
      expect(sign.exitCode, 0, reason: '${sign.stdout}\n${sign.stderr}');

      final verify = await runTool(<String>[
        'verify',
        '--input',
        manifest.path,
        '--version',
        '1.5.50',
        '--build',
        '435',
      ]);
      expect(verify.exitCode, 0, reason: '${verify.stdout}\n${verify.stderr}');
      expect(verify.stdout, contains('release identity verified'));
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'verify rejects a mismatched expected release',
    () async {
      final payload = File('${temporaryDirectory.path}/payload.json')
        ..writeAsStringSync(
          jsonEncode(<String, Object>{
            'manifest_version': 2,
            'version': '1.5.50',
            'build_number': 435,
          }),
        );
      final manifest = File('${temporaryDirectory.path}/manifest.json');
      final sign = await runTool(<String>[
        'sign',
        '--input',
        payload.path,
        '--output',
        manifest.path,
      ]);
      expect(sign.exitCode, 0);

      final verify = await runTool(<String>[
        'verify',
        '--input',
        manifest.path,
        '--version',
        '1.5.51',
        '--build',
        '435',
      ]);
      expect(verify.exitCode, isNot(0));
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'public-key reads the configured key path before profile defaults',
    () async {
      final configuredPath = '${temporaryDirectory.path}/configured/key';
      writeKeyFile(configuredPath);

      final result = await runTool(
        <String>['public-key'],
        environment: <String, String>{
          'UNBOUNDCHAT_UPDATE_MANIFEST_PRIVATE_KEY': '',
          'UPDATE_MANIFEST_KEY_PATH': configuredPath,
          'HOME': '${temporaryDirectory.path}/unused-profile',
        },
      );

      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
      expect((result.stdout as String).trim(), hasLength(43));
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'public-key falls back to the profile secrets directory',
    () async {
      writeKeyFile(
        '${temporaryDirectory.path}/.config/unboundchat/'
        'update-manifest-signing',
      );

      final result = await runTool(
        <String>['public-key'],
        environment: <String, String>{
          'UNBOUNDCHAT_UPDATE_MANIFEST_PRIVATE_KEY': '',
          'UPDATE_MANIFEST_KEY_PATH': '',
          'HOME': temporaryDirectory.path,
        },
      );

      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
      expect((result.stdout as String).trim(), hasLength(43));
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'public-key warns when it uses the legacy repository path',
    () async {
      writeKeyFile(
        '${temporaryDirectory.path}/scripts/.update-manifest-signing',
      );

      final result = await runTool(
        <String>['public-key'],
        workingDirectory: temporaryDirectory.path,
        environment: <String, String>{
          'UNBOUNDCHAT_UPDATE_MANIFEST_PRIVATE_KEY': '',
          'UPDATE_MANIFEST_KEY_PATH': '',
          'HOME': '${temporaryDirectory.path}/unused-profile',
        },
      );

      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
      expect(result.stderr, contains('WARNING:'));
      expect(result.stderr, contains('deprecated'));
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test('an Android manifest keeps a legacy download_url outside the signature, '
      'so Play builds see the update', () async {
    final payload = File('${temporaryDirectory.path}/android.json')
      ..writeAsStringSync(
        jsonEncode(<String, Object?>{
          'manifest_version': 2,
          'windows_update_enabled': false,
          'version': '1.5.159',
          'build_number': 544,
          'android_version': '1.5.159',
          'android_build_number': 544,
          'android_download_url':
              'https://releases.unboundchat.net/v1.5.159/android/'
              'UnboundChat-1.5.159+544-direct.apk',
          'android_file_size': 1,
          'android_sha256': 'a' * 64,
        }),
      );
    final output = '${temporaryDirectory.path}/latest.json';
    final result = await runTool([
      'sign',
      '--input',
      payload.path,
      '--output',
      output,
    ]);
    expect(result.exitCode, 0, reason: '${result.stderr}');
    final manifest =
        jsonDecode(File(output).readAsStringSync()) as Map<String, dynamic>;

    // Play builds up to 1.5.160 parse the unsigned shape.
    final legacy = UpdateInfo.fromLegacyAndroidJson(manifest);
    expect(legacy.androidVersion, '1.5.159');
    expect(legacy.androidBuildNumber, 544);

    // The signed payload itself carries no Windows artifact.
    final signed =
        jsonDecode(
              utf8.decode(
                base64Url.decode(
                  base64Url.normalize(manifest['signed_payload'] as String),
                ),
              ),
            )
            as Map<String, dynamic>;
    expect(signed.containsKey('download_url'), isFalse);
  }, timeout: const Timeout(Duration(minutes: 2)));
}
