// SPDX-License-Identifier: MIT
// Private writable inputs for the indivisible Android native compile graph.
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Copies source inputs, materializing internal links into private files.
void _copyTree(
  Directory source,
  Directory destination, {
  String? boundary,
  Set<String> ancestors = const {},
}) {
  boundary ??= source.resolveSymbolicLinksSync();
  final resolved = source.resolveSymbolicLinksSync();
  if (ancestors.contains(resolved)) {
    throw FileSystemException(
      'Native workspace input link cycle.',
      source.path,
    );
  }
  final visited = {...ancestors, resolved};
  destination.createSync(recursive: true);
  for (final entry in source.listSync(followLinks: false)) {
    final name = p.basename(entry.path);
    if ({'.git', '.gradle', '.dart_tool', 'build', '.kotlin'}.contains(name)) {
      continue;
    }
    final target = p.join(destination.path, name);
    FileSystemEntity input = entry;
    if (entry is Link) {
      final resolved = entry.resolveSymbolicLinksSync();
      if (!p.isWithin(boundary, resolved)) {
        throw FileSystemException(
          'Native workspace input link escapes snapshot.',
          entry.path,
        );
      }
      input = FileSystemEntity.isDirectorySync(resolved)
          ? Directory(resolved)
          : File(resolved);
    }
    if (input is File) {
      input.copySync(target);
    } else if (input is Directory) {
      _copyTree(
        input,
        Directory(target),
        boundary: boundary,
        ancestors: visited,
      );
    } else {
      throw FileSystemException(
        'Native workspace inputs must not be links.',
        entry.path,
      );
    }
  }
}

/// Snapshots local sources and native pub packages without pub resolution.
///
/// The caller owns [destination] and retains it on failure for diagnostics.
/// External Dart-only packages and SDK artifacts remain read-only inputs.
/// Gradle's Flutter included build is copied too: it otherwise writes into SDK.
void prepareAndroidNativeWorkspace(
  Directory source,
  Directory destination,
  Directory flutterSdk,
) {
  if (destination.existsSync()) {
    throw FileSystemException(
      'Native workspace must be new.',
      destination.path,
    );
  }
  destination.createSync(recursive: true);
  for (final name in [
    'android',
    'config',
    'lib',
    'tool',
    'packages',
    'third_party',
  ]) {
    final input = Directory(p.join(source.path, name));
    if (input.existsSync()) {
      _copyTree(input, Directory(p.join(destination.path, name)));
    }
  }
  for (final name in ['pubspec.yaml', 'pubspec.lock', '.metadata']) {
    final input = File(p.join(source.path, name));
    if (input.existsSync()) input.copySync(p.join(destination.path, name));
  }
  final inputConfig = File(
    p.join(source.path, '.dart_tool/package_config.json'),
  );
  final config =
      jsonDecode(inputConfig.readAsStringSync()) as Map<String, dynamic>;
  for (final package in (config['packages'] as List).cast<Map>()) {
    final input = Directory.fromUri(
      inputConfig.uri.resolve(package['rootUri'] as String),
    );
    final inputPath = p.normalize(input.absolute.path);
    if (p.equals(inputPath, source.absolute.path) ||
        p.isWithin(source.absolute.path, inputPath)) {
      package['rootUri'] = Directory(
        p.join(destination.path, p.relative(inputPath, from: source.path)),
      ).absolute.uri.toString();
    } else if (Directory(p.join(inputPath, 'android')).existsSync()) {
      // Native pub packages can have their own Gradle/Kotlin scratch state.
      final output = Directory(
        p.join(
          destination.path,
          '.android-packages',
          package['name'] as String,
        ),
      );
      // Git pub dependencies may place the Dart package below a checkout
      // root, with relative links and sibling native sources (e.g. Irondash).
      // Preserve that layout without copying repository metadata.
      var snapshotRoot = input;
      var ancestor = input;
      while (!p.equals(ancestor.path, ancestor.parent.path) &&
          !p.equals(ancestor.path, flutterSdk.path) &&
          !p.isWithin(ancestor.path, source.path)) {
        if (FileSystemEntity.typeSync(p.join(ancestor.path, '.git')) !=
            FileSystemEntityType.notFound) {
          snapshotRoot = ancestor;
          break;
        }
        ancestor = ancestor.parent;
      }
      _copyTree(snapshotRoot, output);
      package['rootUri'] = Directory(
        p.join(output.path, p.relative(input.path, from: snapshotRoot.path)),
      ).absolute.uri.toString();
    } else {
      package['rootUri'] = input.absolute.uri.toString();
    }
  }
  final outputConfig = File(
    p.join(destination.path, '.dart_tool/package_config.json'),
  );
  outputConfig.parent.createSync(recursive: true);
  outputConfig.writeAsStringSync(jsonEncode(config));
  File(
    p.join(source.path, '.dart_tool/package_graph.json'),
  ).copySync(p.join(destination.path, '.dart_tool/package_graph.json'));

  // Plugin injection regenerates Java, but not Gradle's plugin inventory.
  // Rebind the already resolved inventory without changing its membership.
  final plugins =
      jsonDecode(
            File(
              p.join(source.path, '.flutter-plugins-dependencies'),
            ).readAsStringSync(),
          )
          as Map;
  final packageRoots = {
    for (final package in (config['packages'] as List).cast<Map>())
      package['name'] as String: package['rootUri'] as String,
  };
  for (final platform in (plugins['plugins'] as Map).values) {
    for (final plugin in (platform as List).cast<Map>()) {
      final uri = packageRoots[plugin['name']];
      if (uri == null) {
        throw const FormatException(
          'Plugin is missing from resolved packages.',
        );
      }
      plugin['path'] = Directory.fromUri(Uri.parse(uri)).path;
    }
  }
  File(
    p.join(destination.path, '.flutter-plugins-dependencies'),
  ).writeAsStringSync(jsonEncode(plugins));

  final gradle = Directory(p.join(destination.path, '.android-tooling/gradle'));
  _copyTree(
    Directory(p.join(flutterSdk.path, 'packages/flutter_tools/gradle')),
    gradle,
  );
  final settings = File(p.join(destination.path, 'android/settings.gradle'));
  const include =
      'includeBuild("\$flutterSdkPath/packages/flutter_tools/gradle")';
  final contents = settings.readAsStringSync();
  if (include.allMatches(contents).length != 1) {
    throw const FormatException('Expected one Flutter Gradle included build.');
  }
  settings.writeAsStringSync(
    contents.replaceFirst(
      include,
      'includeBuild("../.android-tooling/gradle")',
    ),
  );
}
