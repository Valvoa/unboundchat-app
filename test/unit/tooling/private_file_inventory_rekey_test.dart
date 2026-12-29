// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../support/private_file_io_scan.dart';

void main() {
  late Directory snapshotDirectory;
  late String snapshotPath;
  late Directory root;
  late File source;
  late File inventoryFile;
  late String original;
  const writer = "void save() { File('private.bin').writeAsBytes([1]); }";

  setUpAll(() async {
    snapshotDirectory = Directory.systemTemp.createTempSync(
      'inventory_rekey_snapshot.',
    );
    snapshotPath =
        '${snapshotDirectory.path}/private_file_inventory_rekey.dill';
    final compile = await Process.run('dart', [
      'compile',
      'kernel',
      'tool/private_file_inventory_rekey.dart',
      '-o',
      snapshotPath,
    ]);
    expect(
      compile.exitCode,
      0,
      reason:
          'CLI compile failed:\nstdout: ${compile.stdout}\nstderr: ${compile.stderr}',
    );
  });
  tearDownAll(() => snapshotDirectory.deleteSync(recursive: true));

  setUp(() {
    root = Directory.systemTemp.createTempSync('inventory_rekey.');
    source = File('${root.path}/lib/old.dart');
    source.parent.createSync(recursive: true);
    source.writeAsStringSync(writer);
    final inventory = {
      'version': 2,
      'classes': [
        {
          'id': 'fixture',
          for (final key in [
            'payload',
            'ownership',
            'lifetime',
            'protection',
            'treatment',
          ])
            key: 'Synthetic fixture',
        },
      ],
      'entries': [
        {
          ...scanPrivateFileIo(sourceRoot: root).single.toJson(),
          'classes': ['fixture'],
          'reason': 'Reviewed synthetic fixture',
          'disposition': 'route',
          'phases': [5],
        },
      ],
    };
    // Nonstandard layout and CRLF must survive byte for byte.
    original = '${const JsonEncoder.withIndent('   ').convert(inventory)}\n'
        .replaceAll('\n', '\r\n');
    inventoryFile = File('${root.path}/inventory.json')
      ..writeAsStringSync(original);
  });
  tearDown(() => root.deleteSync(recursive: true));

  Future<ProcessResult> run({bool write = true}) => Process.run('dart', [
    snapshotPath,
    '--root',
    root.path,
    '--inventory',
    inventoryFile.path,
    if (write) '--write',
  ]);

  test('moved writer changes only location keys and passes contract', () async {
    source.renameSync('${root.path}/lib/new.dart');
    File(
      '${root.path}/lib/new.dart',
    ).writeAsStringSync(writer.replaceFirst('save()', 'relocated()'));
    final dry = await run(write: false);
    expect(dry.exitCode, 0, reason: '${dry.stdout}\n${dry.stderr}');
    expect(dry.stdout, contains('lib/new.dart'));
    expect(inventoryFile.readAsStringSync(), original);
    final result = await run();
    expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
    expect(
      inventoryFile.readAsStringSync(),
      original
          .replaceFirst('lib/old.dart', 'lib/new.dart')
          .replaceFirst('"save"', '"relocated"'),
    );
    expect(
      checkPrivateFileIo(
        sourceRoot: root,
        inventory: loadPrivateFileInventory(inventoryFile),
      ),
      isEmpty,
    );
  });

  test('unchanged tree is a byte-stable no-op', () async {
    final result = await run();
    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect(result.stdout, contains('No planned changes.'));
    expect(inventoryFile.readAsStringSync(), original);
  });

  test('a valid move plus a new writer refuses the entire update', () async {
    source.renameSync('${root.path}/lib/new.dart');
    File('${root.path}/lib/new.dart').writeAsStringSync(
      "$writer\nvoid extra() { File('extra').writeAsBytes([2]); }",
    );
    final result = await run();
    expect(result.exitCode, isNot(0));
    expect(result.stderr, contains('lib/new.dart'));
    expect(result.stderr, contains('extra'));
    expect(inventoryFile.readAsStringSync(), original);
  });

  test('ambiguous moves cannot transfer reviewed classifications', () async {
    final second = File('${root.path}/lib/second.dart')
      ..writeAsStringSync(writer.replaceFirst('save()', 'second()'));
    final inventory = loadPrivateFileInventory(inventoryFile);
    (inventory['entries'] as List).add({
      ...(inventory['entries'] as List).single as Map,
      ...scanPrivateFileIo(sourceRoot: root).last.toJson(),
      'disposition': 'retained',
      'phases': <int>[],
    });
    original = encodePrivateFileInventory(inventory);
    inventoryFile.writeAsStringSync(original);
    source.renameSync('${root.path}/lib/new.dart');
    second.renameSync('${root.path}/lib/other.dart');
    final result = await run();
    expect(result.exitCode, isNot(0));
    expect(result.stderr, contains('AMBIGUOUS'));
    expect(result.stderr, contains('lib/new.dart'));
    expect(result.stderr, contains('lib/other.dart'));
    expect(inventoryFile.readAsStringSync(), original);
  });

  for (final change in ['new write', 'operation', 'removed site', 'anchor']) {
    test('rejects $change without writing', () async {
      source.writeAsStringSync(switch (change) {
        'new write' =>
          "$writer\nvoid extra() { File('extra').writeAsBytes([2]); }",
        'operation' => writer.replaceFirst('writeAsBytes', 'writeAsBytesSync'),
        'removed site' => '',
        _ => writer.replaceFirst('[1]', '[2]'),
      });
      final result = await run();
      expect(result.exitCode, isNot(0));
      expect(result.stderr, contains('lib/old.dart'));
      expect(result.stderr, contains('writeAsBytes'));
      expect(result.stderr, isNot(contains('No such file')));
      expect(inventoryFile.readAsStringSync(), original);
    });
  }
}
