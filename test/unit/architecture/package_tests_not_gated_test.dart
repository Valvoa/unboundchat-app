// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

const _layoutProblem =
    'The package layout changed. This test must be updated. '
    'Expected a manifest at packages/<name>/pubspec.yaml.';

List<String> _problems(Directory packages) {
  if (!packages.existsSync()) return [_layoutProblem];

  final entries = <({String path, bool isLink})>[
    for (final entry in packages.listSync(recursive: true, followLinks: false))
      if (entry is Link || entry.path.endsWith('_test.dart'))
        (
          path: p.posix.joinAll([
            'packages',
            ...p.split(p.relative(entry.path, from: packages.path)),
          ]),
          isLink: entry is Link,
        ),
  ]..sort((a, b) => a.path.compareTo(b.path));

  final hasPackageManifest = packages
      .listSync(followLinks: false)
      .whereType<Directory>()
      .any(
        (package) =>
            FileSystemEntity.typeSync(
              p.join(package.path, 'pubspec.yaml'),
              followLinks: false,
            ) ==
            FileSystemEntityType.file,
      );

  return [
    for (final entry in entries)
      entry.isLink
          ? '${entry.path}: symlink under packages/ is not scanned'
          : entry.path,
    if (!hasPackageManifest) _layoutProblem,
  ];
}

void main() {
  test('package tests cannot be added before the gate runs them', () {
    final problems = _problems(Directory('packages'));
    if (problems.isNotEmpty) {
      fail(
        'The gate does not run package tests yet. Put these tests under the '
        'root test/ tree, or wire package tests into the gate first.\n'
        '${problems.join('\n')}',
      );
    }
  });

  group('package test scan', () {
    late Directory root;
    late Directory packages;
    final skipLinkTests = Platform.isWindows
        ? 'Creating symlinks requires Windows privileges.'
        : false;

    setUp(() {
      root = Directory.systemTemp.createTempSync();
      addTearDown(() => root.deleteSync(recursive: true));
      packages = Directory('${root.path}/packages');
    });

    File writeFixture(String path) =>
        File('${root.path}/$path')..createSync(recursive: true);

    test('reports a regular package test by its repository path', () {
      writeFixture('packages/a/pubspec.yaml');
      writeFixture('packages/a/test/x_test.dart');

      expect(_problems(packages), ['packages/a/test/x_test.dart']);
    });

    test('reports a symlink that hides a directory of tests', () {
      writeFixture('packages/a/pubspec.yaml');
      final target = writeFixture('target/x_test.dart').parent;
      Link('${packages.path}/a/test').createSync(target.path);

      expect(_problems(packages), [
        'packages/a/test: symlink under packages/ is not scanned',
      ]);
    }, skip: skipLinkTests);

    test('reports a symlink named like a package test', () {
      writeFixture('packages/a/pubspec.yaml');
      final target = writeFixture('target/regular.dart');
      Directory('${packages.path}/a/test').createSync();
      Link('${packages.path}/a/test/y_test.dart').createSync(target.path);

      expect(_problems(packages), [
        'packages/a/test/y_test.dart: symlink under packages/ is not scanned',
      ]);
    }, skip: skipLinkTests);

    test('reports a test path before the missing manifest problem', () {
      writeFixture('packages/scratch/x_test.dart');

      expect(_problems(packages), [
        'packages/scratch/x_test.dart',
        _layoutProblem,
      ]);
    });

    test('accepts a package manifest without tests', () {
      writeFixture('packages/a/pubspec.yaml');

      expect(_problems(packages), isEmpty);
    });

    test('reports only the layout problem when packages is missing', () {
      expect(_problems(packages), [_layoutProblem]);
    });
  });
}
