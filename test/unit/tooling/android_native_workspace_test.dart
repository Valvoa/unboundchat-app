// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../../tool/android_native_workspace.dart';
import '../../../tool/check_android_native_compile.dart';

void main() {
  late Directory fixture;
  late Directory source;
  late Directory sdk;

  void write(String relative, String text) {
    File(p.join(fixture.path, relative))
      ..createSync(recursive: true)
      ..writeAsStringSync(text);
  }

  setUp(() {
    fixture = Directory.systemTemp.createTempSync('native_workspace.');
    source = Directory(p.join(fixture.path, 'source'))..createSync();
    sdk = Directory(p.join(fixture.path, 'sdk'));
    write(
      'source/android/settings.gradle',
      'includeBuild("\$flutterSdkPath/packages/flutter_tools/gradle")',
    );
    write('source/android/app/src/main/Example.kt', 'native source');
    write('source/android/.gradle/old', 'stale');
    write('source/android/app/build/old', 'stale');
    write('source/android/local.properties', 'flutter.sdk=${sdk.path}');
    write('source/pubspec.yaml', 'name: app');
    write(
      'source/.flutter-plugins-dependencies',
      jsonEncode({
        'plugins': {
          'android': [
            {
              'name': 'cached_plugin',
              'path': 'old-cache-path',
              'dev_dependency': false,
            },
            {
              'name': 'local_plugin',
              'path': 'old-local-path',
              'dev_dependency': false,
            },
          ],
        },
      }),
    );
    write('source/.dart_tool/package_graph.json', '{"packages": []}');
    write('source/packages/platform_play/lib/platform.dart', 'local package');
    write('source/third_party/plugin/android/build.gradle', 'local plugin');
    write('cached_plugin/android/build.gradle', 'external plugin');
    write('cached_plugin/.gradle/old', 'stale');
    write('dart_only/lib/a.dart', 'read-only dependency');
    write('sdk/packages/flutter_tools/gradle/build.gradle.kts', 'SDK plugin');
    write('sdk/packages/flutter_tools/gradle/.gradle/old', 'stale SDK state');
    write(
      'source/.dart_tool/package_config.json',
      jsonEncode({
        'configVersion': 2,
        'packages': [
          {'name': 'app', 'rootUri': '../', 'packageUri': 'lib/'},
          {'name': 'platform', 'rootUri': '../packages/platform_play'},
          {
            'name': 'local_plugin',
            'rootUri': Directory(
              p.join(source.path, 'third_party/plugin'),
            ).uri.toString(),
          },
          {'name': 'cached_plugin', 'rootUri': '../../cached_plugin'},
          {'name': 'dart_only', 'rootUri': '../../dart_only'},
        ],
      }),
    );
  });
  tearDown(() => fixture.deleteSync(recursive: true));

  test(
    'two overlapping writers cannot mutate source, SDK or each other',
    () async {
      final roots = [
        for (final name in ['a', 'b']) Directory(p.join(fixture.path, name)),
      ];
      for (final root in roots) {
        prepareAndroidNativeWorkspace(source, root, sdk);
        final pluginManifest =
            jsonDecode(
                  File(
                    p.join(root.path, '.flutter-plugins-dependencies'),
                  ).readAsStringSync(),
                )
                as Map;
        for (final plugin
            in ((pluginManifest['plugins'] as Map)['android'] as List)
                .cast<Map>()) {
          expect(p.isWithin(root.path, plugin['path'] as String), isTrue);
        }
        expect(
          File(
            p.join(root.path, '.dart_tool/package_graph.json'),
          ).readAsStringSync(),
          '{"packages": []}',
        );
        expect(
          File(p.join(root.path, 'android/.gradle/old')).existsSync(),
          isFalse,
        );
        expect(
          File(p.join(root.path, 'android/app/build/old')).existsSync(),
          isFalse,
        );
        expect(
          File(
            p.join(root.path, '.android-tooling/gradle/.gradle/old'),
          ).existsSync(),
          isFalse,
        );
        expect(
          File(
            p.join(root.path, '.android-packages/cached_plugin/.gradle/old'),
          ).existsSync(),
          isFalse,
        );
        expect(
          File(p.join(root.path, 'android/settings.gradle')).readAsStringSync(),
          'includeBuild("../.android-tooling/gradle")',
        );
        final configuration =
            jsonDecode(
                  File(
                    p.join(root.path, '.dart_tool/package_config.json'),
                  ).readAsStringSync(),
                )
                as Map;
        final packages = (configuration['packages'] as List).cast<Map>();
        for (final package in packages.where(
          (package) => package['name'] != 'dart_only',
        )) {
          expect(
            p.isWithin(
                  root.path,
                  Directory.fromUri(
                    Uri.parse(package['rootUri'] as String),
                  ).path,
                ) ||
                p.equals(
                  root.path,
                  Directory.fromUri(
                    Uri.parse(package['rootUri'] as String),
                  ).path,
                ),
            isTrue,
          );
        }
        expect(
          packages.last['rootUri'],
          Directory(p.join(fixture.path, 'dart_only')).uri.toString(),
        );
      }
      await Future.wait([
        for (final root in roots)
          Future(() async {
            for (final file in [
              'android/app/src/main/Example.kt',
              '.android-packages/cached_plugin/android/build.gradle',
              '.android-tooling/gradle/build.gradle.kts',
              'build/output',
              '.flutter-plugins-dependencies',
            ]) {
              final output = File(p.join(root.path, file));
              await output.parent.create(recursive: true);
              await output.writeAsString(root.path);
            }
          }),
      ]);
      for (final root in roots) {
        expect(
          File(p.join(root.path, 'build/output')).readAsStringSync(),
          root.path,
        );
      }
      expect(
        File(
          p.join(source.path, 'android/app/src/main/Example.kt'),
        ).readAsStringSync(),
        'native source',
      );
      expect(
        File(
          p.join(fixture.path, 'cached_plugin/android/build.gradle'),
        ).readAsStringSync(),
        'external plugin',
      );
      expect(
        File(
          p.join(sdk.path, 'packages/flutter_tools/gradle/build.gradle.kts'),
        ).readAsStringSync(),
        'SDK plugin',
      );
      expect(
        File(
          p.join(source.path, '.flutter-plugins-dependencies'),
        ).readAsStringSync(),
        contains('old-cache-path'),
      );
    },
  );

  test(
    'refuses reused workspace and unexpected SDK include instead of sharing state',
    () {
      expect(
        () => prepareAndroidNativeWorkspace(source, source, sdk),
        throwsA(isA<FileSystemException>()),
      );
      write('source/android/settings.gradle', 'includeBuild("unexpected")');
      expect(
        () => prepareAndroidNativeWorkspace(
          source,
          Directory(p.join(fixture.path, 'bad')),
          sdk,
        ),
        throwsFormatException,
      );
    },
  );

  test('refuses source links instead of following a writable escape', () {
    Link(
      p.join(source.path, 'android/escape'),
    ).createSync(p.join(fixture.path, 'cached_plugin'));
    expect(
      () => prepareAndroidNativeWorkspace(
        source,
        Directory(p.join(fixture.path, 'linked')),
        sdk,
      ),
      throwsA(isA<FileSystemException>()),
    );
  });

  test(
    'git pub subpackages preserve sibling inputs and materialize internal links',
    () {
      write('git_dependency/.git/HEAD', 'not used');
      write('git_dependency/LICENSE', 'license');
      write('git_dependency/pkg/android/build.gradle', 'native build');
      Link(
        p.join(fixture.path, 'git_dependency/pkg/LICENSE'),
      ).createSync('../LICENSE');
      final configFile = File(
        p.join(source.path, '.dart_tool/package_config.json'),
      );
      final config = jsonDecode(configFile.readAsStringSync()) as Map;
      (config['packages'] as List).add({
        'name': 'nested',
        'rootUri': '../../git_dependency/pkg',
      });
      configFile.writeAsStringSync(jsonEncode(config));
      final output = Directory(p.join(fixture.path, 'nested-output'));
      prepareAndroidNativeWorkspace(source, output, sdk);
      final copied = File(
        p.join(output.path, '.android-packages/nested/pkg/LICENSE'),
      );
      expect(
        FileSystemEntity.typeSync(copied.path, followLinks: false),
        FileSystemEntityType.file,
      );
      expect(copied.readAsStringSync(), 'license');
      expect(
        Directory(
          p.join(output.path, '.android-packages/nested/.git'),
        ).existsSync(),
        isFalse,
      );
      final packages =
          ((jsonDecode(
                        File(
                          p.join(output.path, '.dart_tool/package_config.json'),
                        ).readAsStringSync(),
                      )
                      as Map)['packages']
                  as List)
              .cast<Map>();
      expect(
        packages.last['rootUri'],
        Directory(
          p.join(output.path, '.android-packages/nested/pkg'),
        ).uri.toString(),
      );
    },
  );

  test('missing plugin resolution and cyclic source links fail closed', () {
    write(
      'source/.flutter-plugins-dependencies',
      jsonEncode({
        'plugins': {
          'android': [
            {'name': 'missing_plugin', 'path': 'unowned'},
          ],
        },
      }),
    );
    expect(
      () => prepareAndroidNativeWorkspace(
        source,
        Directory(p.join(fixture.path, 'missing-plugin')),
        sdk,
      ),
      throwsFormatException,
    );
    Link(p.join(source.path, 'android/cycle')).createSync('.');
    expect(
      () => prepareAndroidNativeWorkspace(
        source,
        Directory(p.join(fixture.path, 'cycle')),
        sdk,
      ),
      throwsA(isA<FileSystemException>()),
    );
  });

  test('isolated selector preserves the entire old native verification graph', () {
    // Both entry points use this single command list; no variant or file slicing.
    expect(
      androidNativeCompileArgumentsFor(['--isolated']),
      orderedEquals(androidNativeCompileArgumentsFor([])),
    );
    expect(
      () => androidNativeCompileArgumentsFor(['--unknown']),
      throwsFormatException,
    );
    expect(
      () => androidNativeCompileArgumentsFor(['--isolated', '--isolated']),
      throwsFormatException,
    );
    expect(
      androidNativeCompileArguments
          .where((arg) => arg.startsWith(':'))
          .toList(),
      [':app:verifyPublicReleaseNativeCompile'],
    );
    final gradle = File('android/app/build.gradle').readAsStringSync();
    final dependencies = RegExp(
      r"tasks.register\('verifyPublicReleaseNativeCompile'\)[\s\S]*?dependsOn\(([\s\S]*?)\)",
    ).firstMatch(gradle)!.group(1)!;
    final tasks = RegExp(
      "'([^']+)'",
    ).allMatches(dependencies).map((match) => match.group(1)).toList();
    expect(
      tasks,
      unorderedEquals([
        'validatePublicBackendProfile',
        'compilePlayPublicNativeVerificationKotlin',
        'compilePlayPublicNativeVerificationJavaWithJavac',
        'processPlayPublicNativeVerificationResources',
      ]),
    );
  });
}
