// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Selects the project whose resolved plugins will be registered.
String androidPluginProjectRoot(List<String> args, String currentDirectory) {
  if (args.isEmpty) return currentDirectory;
  if (args.length == 2 &&
      args.first == '--project' &&
      args.last.isNotEmpty &&
      !args.last.startsWith('-')) {
    return args.last;
  }
  throw const FormatException(
    'Usage: dart run tool/prepare_android_plugins.dart [--project <dir>]',
  );
}

/// Prepares the release registrant for a subsequent no-pub Android build.
Future<void> main(List<String> args) async {
  final String projectRoot;
  try {
    projectRoot = androidPluginProjectRoot(args, Directory.current.path);
  } on FormatException catch (error) {
    stderr.writeln(error.message);
    exitCode = 64;
    return;
  }

  try {
    await prepareAndroidPlugins(p.absolute(projectRoot), releaseMode: true);
  } on FileSystemException catch (error) {
    stderr.writeln('Android plugin preparation failed: ${error.message}');
    exitCode = 1;
  } on ProcessException catch (error) {
    stderr.writeln('Android plugin preparation failed: ${error.message}');
    exitCode = 1;
  } catch (error) {
    stderr.writeln('Android plugin preparation failed (${error.runtimeType}).');
    exitCode = 1;
  }
}

/// Finds the Flutter SDK selected by the existing package resolution.
Directory resolvedAndroidFlutterSdk(String projectRoot) {
  final configuration = File(
    p.join(projectRoot, '.dart_tool/package_config.json'),
  );
  final data = jsonDecode(configuration.readAsStringSync()) as Map;
  final flutter = (data['packages'] as List).cast<Map>().singleWhere(
    (package) => package['name'] == 'flutter',
  );
  return Directory.fromUri(
    configuration.uri.resolve(flutter['rootUri'] as String),
  ).parent.parent;
}

/// Rebuilds Android's registrant from the selected, already resolved pub graph.
///
/// Flutter's --no-pub also skips plugin injection. A previous debug registrant
/// can therefore reference dev plugins that Gradle omits from release builds.
/// Use the selected SDK's generator, including its dev-dependency rules, without
/// resolving packages or changing the app's lockfile.
Future<void> prepareAndroidPlugins(
  String projectRoot, {
  required bool releaseMode,
}) async {
  final sdk = resolvedAndroidFlutterSdk(projectRoot);
  // SDK-tool imports use the SDK's package config, not the app's analyzer.
  final scratch = Directory(
    p.join(projectRoot, 'build', '.android-plugin-tool'),
  )..createSync(recursive: true);
  final temporary = scratch.createTempSync('prepare-');
  try {
    final driver = File(p.join(temporary.path, 'prepare_plugins.dart'))
      ..writeAsStringSync(_registrantDriver);
    final process = await Process.start(
      p.join(
        sdk.path,
        'bin/cache/dart-sdk/bin',
        Platform.isWindows ? 'dart.exe' : 'dart',
      ),
      [
        '--packages=${p.join(sdk.path, 'packages/flutter_tools/.dart_tool/package_config.json')}',
        driver.path,
        p.absolute(projectRoot),
        sdk.path,
        releaseMode.toString(),
      ],
      workingDirectory: projectRoot,
      environment: const {'FLUTTER_SUPPRESS_ANALYTICS': 'true'},
      mode: ProcessStartMode.inheritStdio,
    );
    final code = await process.exitCode;
    if (code != 0) {
      throw ProcessException(
        'dart',
        const [],
        'Android plugin generation failed.',
        code,
      );
    }
  } finally {
    temporary.deleteSync(recursive: true);
  }
}

const _registrantDriver = '''
import 'package:flutter_tools/src/base/template.dart';
import 'package:flutter_tools/src/cache.dart';
import 'package:flutter_tools/src/context_runner.dart';
import 'package:flutter_tools/src/flutter_plugins.dart';
import 'package:flutter_tools/src/globals.dart' as globals;
import 'package:flutter_tools/src/isolated/mustache_template.dart';
import 'package:flutter_tools/src/project.dart';

Future<void> main(List<String> args) async {
  Cache.flutterRoot = args[1];
  await runInContext(() async {
    final project = FlutterProject.fromDirectory(globals.fs.directory(args[0]));
    await injectPlugins(
      project, releaseMode: args[2] == 'true', androidPlatform: true,
    );
  }, overrides: {TemplateRenderer: () => const MustacheTemplateRenderer()});
}
''';
