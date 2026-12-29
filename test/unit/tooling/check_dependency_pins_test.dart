// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../../tool/check_dependency_pins.dart';
import '../../helpers/public_copy.dart';

void main() {
  final checkout = Directory.current;
  late Directory root;

  void write(String path, String contents) {
    File(p.join(root.path, path))
      ..createSync(recursive: true)
      ..writeAsStringSync(contents);
  }

  void npm(Map<String, Object?> data) =>
      write('admin/package.json', jsonEncode(data));

  List<Map<String, Object?>> entries() => [
    {
      'key': 'pubspec.yaml#/dependencies/pinned',
      'spec': '1.2.3',
      'owner': 'UnboundChat maintainer',
      'rationale': 'Reproducible release pin.',
      'removal': 'Replace after a reviewed upgrade passes analysis and tests.',
    },
  ];

  void register(List<Map<String, Object?>> rows) => write(
    'docs/dependency_pin_owners.md',
    '```yaml\n${jsonEncode(rows)}\n```\n',
  );

  int check(StringBuffer output) =>
      runDependencyPinCheck(const [], root: root, output: output);

  Future<ProcessResult> cli() => Process.run(
    'dart',
    [
      '--packages=${p.join(checkout.path, '.dart_tool/package_config.json')}',
      p.join(checkout.path, 'tool/check_dependency_pins.dart'),
      '--root',
      root.path,
    ],
    workingDirectory: checkout.path,
    runInShell: Platform.isWindows,
  );

  setUp(() {
    final fixtures = Directory(p.join(checkout.path, 'build/pin-fixtures'))
      ..createSync(recursive: true);
    root = fixtures.createTempSync('case.');
    write('pubspec.yaml', 'name: fixture\ndependencies:\n  pinned: 1.2.3\n');
    for (final app in firstPartyNpmWorkspaces) {
      write('$app/package.json', '{}');
    }
    Directory(p.join(root.path, 'third_party')).createSync();
    register(entries());
  });

  tearDown(() => root.deleteSync(recursive: true));

  final dartCases = <String, Object>{
    'exact': '1.2.3',
    'device_range': '>=12.3.0 <12.4.0',
    'analyzer_range': '>=10.0.0 <13.0.0',
    'unknown': 'future:constraint',
    'git': {
      'git': {
        'url': 'https://example.invalid/repo',
        'ref': 'abc',
        'path': 'pkg',
      },
    },
    'path': {'path': 'third_party/pkg'},
  };
  for (final entry in dartCases.entries) {
    test('discovers Dart ${entry.key}', () {
      write(
        'pubspec.yaml',
        jsonEncode({
          'dependencies': {'pkg': entry.value},
          'dev_dependencies': {'pkg': entry.value},
        }),
      );
      final found = discoverDependencyPins(root);
      expect(found.keys, [
        'pubspec.yaml#/dependencies/pkg',
        'pubspec.yaml#/dev_dependencies/pkg',
      ]);
      expect(
        found.values.first,
        entry.value is String
            ? entry.value
            : entry.key == 'path'
            ? '{"path":"third_party/pkg"}'
            : '{"git":{"path":"pkg","ref":"abc","url":"https://example.invalid/repo"}}',
      );
    });
  }

  test('all five override shapes remain obligations', () {
    write('pubspec.yaml', '''
dependency_overrides:
  device_info_plus: '>=12.3.0 <12.4.0'
  irondash_engine_context:
    git:
      url: https://github.com/Sabbar-Engineering/irondash
      ref: 3c8667f62ab0643361f4d9b393ab2b6229d28801
      path: engine_context/dart
  phosphor_flutter:
    path: third_party/phosphor_flutter
  lucide_icons:
    path: third_party/lucide_icons
  scrollable_positioned_list:
    path: third_party/scrollable_positioned_list
''');
    final found = discoverDependencyPins(root);
    expect(found, hasLength(5));
    for (final name in [
      'device_info_plus',
      'irondash_engine_context',
      'phosphor_flutter',
      'lucide_icons',
      'scrollable_positioned_list',
    ]) {
      expect(found, contains('pubspec.yaml#/dependency_overrides/$name'));
    }
    expect(
      found['pubspec.yaml#/dependency_overrides/irondash_engine_context'],
      '{"git":{"path":"engine_context/dart","ref":"3c8667f62ab0643361f4d9b393ab2b6229d28801","url":"https://github.com/Sabbar-Engineering/irondash"}}',
    );
  });

  test('caret SDK and project metadata are ignored', () {
    write('pubspec.yaml', '''
version: 1.2.3
dependencies:
  flutter:
    sdk: flutter
  ordinary: ^1.2.3
dev_dependencies:
  ordinary: ^1.2.3+4
''');
    npm({
      'version': '1.2.3',
      'engines': {'node': '22.0.0'},
      'scripts': {'build': '1.2.3'},
      'dependencies': {'ordinary': '^1.2.3', 'range': '>=1.0.0 <2.0.0'},
    });
    expect(discoverDependencyPins(root), isEmpty);
  });

  for (final section in [
    'dependencies',
    'devDependencies',
    'optionalDependencies',
    'peerDependencies',
  ]) {
    for (final spec in [
      '1.2.3',
      '1.2.3-beta.1+build',
      'git+https://host/repo#ref',
      'file:../pkg',
      'link:../pkg',
      'github:org/repo#ref',
    ]) {
      test('discovers npm $section $spec', () {
        npm({
          section: {'@scope/pkg': spec},
        });
        expect(
          discoverDependencyPins(
            root,
          )['admin/package.json#/$section/@scope~1pkg'],
          spec,
        );
      });
    }
  }

  for (final spec in [
    '1.2.3',
    '=1.2.3',
    '= 1.2.3',
    'v1.2.3',
    '1.2.3-beta.1',
    '1.2.3+build.4',
    '= 1.2.3-beta.1+build.4',
    'v1.2.3-beta.1+build.4',
    'git+https://host/repo#ref',
    'https://host/pkg.tgz',
    'git://host/repo',
    'github:org/repo#ref',
    'file:../pkg',
    'link:../pkg',
  ]) {
    test('npm review obligation $spec fails without an owner', () {
      npm({
        'dependencies': {'fresh': spec},
      });
      final output = StringBuffer();
      expect(check(output), isNonZero, reason: output.toString());
      expect(
        output.toString(),
        contains('admin/package.json#/dependencies/fresh'),
      );
      final row = Map<String, Object?>.of(entries().single)
        ..['key'] = 'admin/package.json#/dependencies/fresh'
        ..['spec'] = spec;
      register([...entries(), row]);
      expect(check(StringBuffer()), 0);
    });
  }

  for (final spec in [
    '^1.2.3',
    '~1.2.3',
    '>=1.2.3',
    '1.2.x',
    '*',
    '1.2.3 || 2.3.4',
    '1.2.3 - 2.3.4',
    'latest',
    'v-next',
    'workspace:*',
    'workspace:^1.2.3',
  ]) {
    test('npm non-pin $spec needs no pin entry', () {
      npm({
        'dependencies': {'ordinary': spec},
      });
      expect(check(StringBuffer()), 0);
    });
  }

  test('nested scoped overrides and Bun have stable separate keys', () {
    npm({
      'dependencies': {'same': '1.0.0'},
      'devDependencies': {'same': '2.0.0'},
      'packageManager': 'bun@1.3.14',
      'overrides': {
        '@scope/parent': {
          '.': '^2.0.0',
          '@other/child': {'leaf': '>=3.0.0'},
        },
        'same': '~1.0.0',
      },
    });
    expect(discoverDependencyPins(root), {
      'pubspec.yaml#/dependencies/pinned': '1.2.3',
      'admin/package.json#/dependencies/same': '1.0.0',
      'admin/package.json#/devDependencies/same': '2.0.0',
      'admin/package.json#/packageManager': 'bun@1.3.14',
      'admin/package.json#/overrides/@scope~1parent/.': '^2.0.0',
      'admin/package.json#/overrides/@scope~1parent/@other~1child/leaf':
          '>=3.0.0',
      'admin/package.json#/overrides/same': '~1.0.0',
    });
  });

  test('direct vendor manifests count once and nested examples do not', () {
    for (final name in [
      'lucide_icons',
      'phosphor_flutter',
      'scrollable_positioned_list',
    ]) {
      write('third_party/$name/pubspec.yaml', 'name: $name\nversion: 1.0.0\n');
      write('third_party/$name/example/pubspec.yaml', 'name: example');
    }
    write('third_party/js/package.json', '{"name":"js","version":"2.0.0"}');
    final found = discoverDependencyPins(root);
    expect(found, hasLength(5));
    expect(
      found['third_party/js'],
      '{"package.json":{"name":"js","version":"2.0.0"}}',
    );
    expect(
      found['third_party/lucide_icons'],
      '{"pubspec.yaml":{"name":"lucide_icons","version":"1.0.0"}}',
    );
  });

  test('matching register and clean child CLI pass', () async {
    final output = StringBuffer();
    expect(check(output), 0, reason: output.toString());
    final result = await cli();
    expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
  });

  for (final change in [
    'missing',
    'owner',
    'removal',
    'rationale',
    'duplicate',
    'spec',
    'stale',
    'placeholder owner',
    'placeholder removal',
  ]) {
    test('rejects $change with entry key', () {
      final rows = entries();
      switch (change) {
        case 'missing':
          rows.clear();
        case 'owner':
          rows.single.remove('owner');
        case 'removal':
          rows.single['removal'] = ' ';
        case 'rationale':
          rows.single['rationale'] = '';
        case 'duplicate':
          rows.add(Map.of(rows.single));
        case 'spec':
          rows.single['spec'] = '1.2.4';
        case 'stale':
          rows.single['key'] = 'pubspec.yaml#/dependencies/stale';
        case 'placeholder owner':
          rows.single['owner'] = 'TBD';
        case 'placeholder removal':
          rows.single['removal'] = 'TODO: decide later';
      }
      register(rows);
      final output = StringBuffer();
      expect(check(output), isNonZero);
      expect(output.toString(), contains('pubspec.yaml#/dependencies/'));
    });
  }

  test('new pin and new vendor require new entries', () {
    npm({
      'dependencies': {'fresh': '2.3.4'},
    });
    write('third_party/fresh/pubspec.yaml', 'name: fresh\nversion: 1.0.0');
    final output = StringBuffer();
    expect(check(output), isNonZero);
    expect(
      output.toString(),
      contains('admin/package.json#/dependencies/fresh'),
    );
    expect(output.toString(), contains('third_party/fresh'));
  });

  final invalid = <String, String>{
    'pubspec.yaml': '[',
    'admin/package.json': '{',
    'website/package.json': '[]',
    'relay/package.json': '{"dependencies":{"bad":12}}',
    'linux/browser/package.json': '{"overrides":{"bad":12}}',
    'docs/dependency_pin_owners.md': '```yaml\nnot-a-list\n```',
    'third_party/unknown/README.md': 'No manifest',
    'third_party/bad/pubspec.yaml': '[',
    'third_party/bad/package.json': '{',
  };
  for (final entry in invalid.entries) {
    test('bad input ${entry.key} fails in child CLI', () async {
      write(entry.key, entry.value);
      final result = await cli();
      expect(result.exitCode, isNonZero);
      expect(
        result.stdout.toString(),
        contains(entry.key.split('/').take(2).join('/')),
      );
    });
  }

  for (final path in [
    'pubspec.yaml',
    'admin/package.json',
    'website/package.json',
    'relay/package.json',
    'linux/browser/package.json',
    'docs/dependency_pin_owners.md',
  ]) {
    test('missing $path fails in child CLI', () async {
      File(p.join(root.path, path)).deleteSync();
      final result = await cli();
      expect(result.exitCode, isNonZero);
      expect(result.stdout.toString(), contains(path));
    });
  }

  for (final spec in [
    null,
    12,
    [],
    {},
    {'git': {}},
    {'path': ''},
    {'sdk': 'flutter', 'path': 'x'},
    {
      'git': {'url': 'x', 'ref': 42},
    },
  ]) {
    test('malformed Dart spec ${jsonEncode(spec)} fails closed', () {
      write(
        'pubspec.yaml',
        jsonEncode({
          'dependencies': {'bad': spec},
        }),
      );
      final output = StringBuffer();
      expect(check(output), isNonZero);
      expect(output.toString(), contains('pubspec.yaml#/dependencies/bad'));
    });
  }

  test(
    'source maps ignore indentation and key order but track ref changes',
    () {
      write(
        'pubspec.yaml',
        'dependencies:\n  pinned:\n    git:\n      url: repo\n      ref: abc\n',
      );
      final rows = entries();
      rows.single['spec'] = {
        'git': {'ref': 'abc', 'url': 'repo'},
      };
      register(rows);
      expect(check(StringBuffer()), 0);
      write(
        'pubspec.yaml',
        '{"dependencies":{"pinned":{"git":{"ref":"def","url":"repo"}}}}',
      );
      final output = StringBuffer();
      expect(check(output), isNonZero);
      expect(output.toString(), contains('spec mismatch'));
    },
  );

  test('browser exact source and override pins need owned entries', () {
    const source = 'linux/browser/package.json';
    write(
      source,
      jsonEncode({
        'dependencies': {
          'playwright-core': '1.63.0',
          'local': 'file:../native',
        },
        'overrides': {'transitive': '2.3.4'},
      }),
    );
    const expected = {
      '$source#/dependencies/playwright-core': '1.63.0',
      '$source#/dependencies/local': 'file:../native',
      '$source#/overrides/transitive': '2.3.4',
    };
    final found = discoverDependencyPins(root);
    for (final entry in expected.entries) {
      expect(found[entry.key], entry.value);
    }
    final missing = StringBuffer();
    expect(check(missing), isNonZero);
    for (final key in expected.keys) {
      expect(missing.toString(), contains('$key: missing register entry'));
    }
    final browserRows = [
      for (final entry in expected.entries)
        Map<String, Object?>.of(entries().single)
          ..['key'] = entry.key
          ..['spec'] = entry.value,
    ];
    register([...entries(), ...browserRows]);
    expect(check(StringBuffer()), 0);
    write(
      source,
      jsonEncode({
        'dependencies': {
          'playwright-core': '1.64.0',
          'local': 'file:../native',
        },
        'overrides': {'transitive': '2.3.4'},
      }),
    );
    final changed = StringBuffer();
    expect(check(changed), isNonZero);
    expect(changed.toString(), contains('playwright-core: spec mismatch'));
    write(source, '{}');
    final stale = StringBuffer();
    expect(check(stale), isNonZero);
    expect(stale.toString(), contains('playwright-core: stale entry'));
  });

  test(
    'every tracked first-party npm manifest has reviewed coverage',
    () async {
      final result = await Process.run('git', [
        'ls-files',
        '-z',
        '*package.json',
      ], workingDirectory: checkout.path);
      expect(result.exitCode, 0, reason: result.stderr.toString());
      final manifests = result.stdout
          .toString()
          .split('\u0000')
          .where((path) => path.isNotEmpty && !path.startsWith('third_party/'))
          .toSet();
      // This is the frozen static design/token lab, not a shipped runtime.
      final excludedLabs = {if (!isPublicCopy) 'claude_design/package.json'};
      final covered = {
        for (final app in firstPartyNpmWorkspaces) '$app/package.json',
        ...excludedLabs,
      };
      expect(
        manifests.difference(covered),
        isEmpty,
        reason:
            'Register every new shipped workspace in firstPartyNpmWorkspaces.',
      );
      expect(
        covered.difference(manifests),
        isEmpty,
        reason: 'Remove stale workspace declarations and exclusions.',
      );
    },
  );

  test('actual checkout register covers discovered sources', () {
    final output = StringBuffer();
    expect(
      runDependencyPinCheck(const [], root: checkout, output: output),
      0,
      reason: output.toString(),
    );
  });

  for (final document in [
    '',
    '```yaml\n[\n```',
    '```yaml\n[12]\n```',
    '```yaml\n[{"spec":"1.2.3"}]\n```',
    '```yaml\n[]\n```\n```yaml\n[]\n```',
  ]) {
    test('bad register schema fails in child CLI: $document', () async {
      write('docs/dependency_pin_owners.md', document);
      final result = await cli();
      expect(result.exitCode, isNonZero);
      expect(
        result.stdout.toString(),
        contains('docs/dependency_pin_owners.md'),
      );
    });
  }

  for (final data in <Map<String, Object?>>[
    {'dependencies': []},
    {
      'dependencies': {'bad': null},
    },
    {'overrides': []},
    {
      'overrides': {'parent': {}},
    },
    {
      'overrides': {
        'parent': {'child': false},
      },
    },
    {'packageManager': 12},
  ]) {
    test('malformed npm source ${jsonEncode(data)} fails closed', () {
      npm(data);
      final output = StringBuffer();
      expect(check(output), isNonZero);
      expect(output.toString(), contains('admin/package.json'));
    });
  }

  test('unreadable file type and missing vendor root fail closed', () async {
    File(p.join(root.path, 'admin/package.json')).deleteSync();
    Directory(p.join(root.path, 'admin/package.json')).createSync();
    expect((await cli()).exitCode, isNonZero);
    Directory(p.join(root.path, 'admin/package.json')).deleteSync();
    npm({});
    Directory(p.join(root.path, 'third_party')).deleteSync();
    final output = StringBuffer();
    expect(check(output), isNonZero);
    expect(output.toString(), contains('third_party'));
  });

  test('unknown CLI flags fail instead of silently checking another root', () {
    final output = StringBuffer();
    expect(
      runDependencyPinCheck(['--surprise'], root: root, output: output),
      64,
    );
    expect(output.toString(), contains('Usage:'));
  });

  for (final source in ['admin/package.json', 'third_party/linked']) {
    test('rejects symlink type at $source without reading the target', () {
      final path = p.join(root.path, source);
      if (source.startsWith('third_party/')) {
        Directory(path).createSync();
      }
      final output = StringBuffer();
      expect(
        runDependencyPinCheck(
          const [],
          root: root,
          output: output,
          fileType: (candidate) => candidate == path
              ? FileSystemEntityType.link
              : FileSystemEntity.typeSync(candidate, followLinks: false),
        ),
        isNonZero,
      );
      expect(output.toString(), contains(source));
      expect(output.toString(), contains('symlink'));
    });
  }
}
