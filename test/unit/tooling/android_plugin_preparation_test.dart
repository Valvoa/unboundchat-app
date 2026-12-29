// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../../tool/build_android.dart';
import '../../../tool/prepare_android_plugins.dart';

void main() {
  const currentDirectory = '/checkout';

  test('plugin preparation CLI selects the current or explicit project', () {
    expect(androidPluginProjectRoot([], currentDirectory), currentDirectory);
    expect(
      androidPluginProjectRoot([
        '--project',
        'staged project',
      ], currentDirectory),
      'staged project',
    );
  });

  test('plugin preparation CLI rejects invalid arguments', () {
    for (final args in [
      ['--unknown'],
      ['--project'],
      ['--project', ''],
      ['--project', '--unknown'],
      ['--project', '.', '--unknown'],
    ]) {
      expect(
        () => androidPluginProjectRoot(args, currentDirectory),
        throwsFormatException,
        reason: 'Arguments: $args',
      );
    }
  });

  test(
    'no-pub builds prepare plugins first and propagate preparation errors',
    () async {
      for (final release in [true, false]) {
        final calls = <String>[];
        await runAndroidFlutterBuild(
          '/fixture',
          ['build', 'apk', release ? '--release' : '--debug'],
          pluginPreparer: (root, {required releaseMode}) async {
            expect(root, '/fixture');
            expect(releaseMode, release);
            calls.add('plugins');
          },
          commandRunner: (root, arguments) async {
            expect(calls, ['plugins']);
            expect(arguments.where((a) => a == '--no-pub'), hasLength(1));
            calls.add('build');
          },
        );
        expect(calls, ['plugins', 'build']);
      }
      await expectLater(
        runAndroidFlutterBuild(
          '/fixture',
          ['build', 'appbundle', '--release', '--no-pub'],
          pluginPreparer: (_, {required releaseMode}) async {
            throw const ProcessException(
              'dart',
              [],
              'plugin generation failed',
              1,
            );
          },
          commandRunner: (_, _) async => fail('Build ran after plugin failure'),
        ),
        throwsA(isA<ProcessException>()),
      );
    },
  );

  test(
    'SDK generator drops test-only plugins in release and restores debug',
    () async {
      final scratch = Directory('build/test')..createSync(recursive: true);
      final root = scratch.createTempSync('android-plugins-').absolute;
      addTearDown(() => root.deleteSync(recursive: true));
      File('pubspec.yaml').copySync('${root.path}/pubspec.yaml');
      Directory(
        '${root.path}/android/app/src/main',
      ).createSync(recursive: true);
      final original = File('.dart_tool/package_config.json').absolute;
      final data = jsonDecode(original.readAsStringSync()) as Map;
      for (final package in (data['packages'] as List).cast<Map>()) {
        package['rootUri'] = package['name'] == 'unboundchat'
            ? root.uri.toString()
            : original.uri.resolve(package['rootUri'] as String).toString();
      }
      File('${root.path}/.dart_tool/package_config.json')
        ..createSync(recursive: true)
        ..writeAsStringSync(jsonEncode(data));
      File(
        '.dart_tool/package_graph.json',
      ).copySync('${root.path}/.dart_tool/package_graph.json');
      final registrant = File(
        '${root.path}/android/app/src/main/java/io/flutter/plugins/GeneratedPluginRegistrant.java',
      );
      for (final release in [false, true, false]) {
        await prepareAndroidPlugins(root.path, releaseMode: release);
        final source = registrant.readAsStringSync();
        expect(source.contains('IntegrationTestPlugin'), !release);
        expect(source, contains('GoogleSignInPlugin'));
        expect(source, contains('PurchasesFlutterPlugin'));
        expect(source, contains('SentryFlutterPlugin'));
      }
      expect(
        Directory('${root.path}/build/.android-plugin-tool').listSync(),
        isEmpty,
      );
      expect(File('${root.path}/pubspec.lock').existsSync(), isFalse);
    },
    // Three cold SDK-tool launches compile Flutter's own tooling each time.
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
