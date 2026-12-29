// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../../support/private_file_io_scan.dart';

void main() {
  scannerBehaviorTests();
  stableIdentityTests();
  inventoryUpdateTests();
  test('rejects a synthetic unlisted writer at its exact line', () {
    final root = Directory.systemTemp.createTempSync('private_file_contract.');
    addTearDown(() => root.deleteSync(recursive: true));
    Directory('${root.path}/lib').createSync();
    File('${root.path}/lib/sample.dart').writeAsStringSync("""
import 'dart:io';
void save() {
  File('synthetic-private.bin').writeAsBytes([1, 2]);
}
""");
    final errors = checkPrivateFileIo(
      sourceRoot: root,
      inventory: {'version': 2, 'classes': [], 'entries': []},
    );
    expect(
      errors,
      contains(contains('lib/sample.dart:3')),
      reason: 'The unlisted synthetic-private.bin writer must fail the guard',
    );
    expect(errors, contains(contains('writeAsBytes')));
  });
}

Map<String, dynamic> _inventory([
  List<Map<String, dynamic>> entries = const [],
]) => {
  'version': 2,
  'classes': [
    {
      'id': 'fixture',
      'payload': 'Synthetic bytes only',
      'ownership': 'Synthetic account and Guest test roots',
      'lifetime': 'Test duration',
      'protection': 'Plain in the source fixture; never executed',
      'treatment': 'Route through storage in phase 5',
    },
  ],
  'entries': entries,
};

Directory _tree(String source, {String file = 'sample.dart'}) {
  final root = Directory.systemTemp.createTempSync('private_file_contract.');
  addTearDown(() => root.deleteSync(recursive: true));
  final target = File('${root.path}/lib/$file');
  target.parent.createSync(recursive: true);
  target.writeAsStringSync(source);
  return root;
}

Map<String, dynamic> _allowed(
  PrivateIoSite site, {
  String disposition = 'route',
}) => {
  ...site.toJson(),
  'classes': ['fixture'],
  'reason': 'Reviewed synthetic call; never executes file I/O',
  'disposition': disposition,
  'phases': disposition == 'route' ? [5] : <int>[],
};

void scannerBehaviorTests() {
  const writer = """
import 'dart:io';
void save() {
  File('synthetic-private.bin').writeAsBytes([1, 2]);
}
""";
  test('symbols include class, mixin, extension and top-level owners', () {
    final root = _tree('''
class A { void save() { File('a').writeAsBytes([1]); } }
class B { void save() { File('a').writeAsBytes([1]); } }
mixin C { void save() { File('a').writeAsBytes([1]); } }
extension D on String { void save() { File('a').writeAsBytes([1]); } }
void save() { File('a').writeAsBytes([1]); }
''');
    final sites = scanPrivateFileIo(sourceRoot: root);
    expect(
      sites.map((s) => s.declaration),
      containsAll(['A.save', 'B.save', 'C.save', 'D.save', 'save']),
    );
    expect(sites.every((s) => s.ordinal == 1), isTrue);
    expect(sites.map((s) => s.identity).toSet(), hasLength(5));
  });

  test('exact permission passes; another call in its method fails', () {
    final root = _tree(writer);
    final allowed = _allowed(scanPrivateFileIo(sourceRoot: root).single);
    expect(
      checkPrivateFileIo(sourceRoot: root, inventory: _inventory([allowed])),
      isEmpty,
    );
    File('${root.path}/lib/sample.dart').writeAsStringSync(
      writer.replaceFirst(
        '\n}',
        "\n  File('second.bin').writeAsBytes([3]);\n}",
      ),
    );
    final errors = checkPrivateFileIo(
      sourceRoot: root,
      inventory: _inventory([allowed]),
    );
    expect(errors, hasLength(1));
    expect(errors.single, contains('second.bin'));
    expect(errors.single, contains('lib/sample.dart:4'));
  });

  test('a changed call cannot inherit the allowed line', () {
    final root = _tree(writer);
    final allowed = _allowed(scanPrivateFileIo(sourceRoot: root).single);
    File(
      '${root.path}/lib/sample.dart',
    ).writeAsStringSync(writer.replaceFirst('[1, 2]', '[7, 8]'));
    final errors = checkPrivateFileIo(
      sourceRoot: root,
      inventory: _inventory([allowed]),
    );
    expect(errors.where((e) => e.contains('UNLISTED')), hasLength(1));
    expect(errors.where((e) => e.contains('STALE')), hasLength(1));
  });

  test('removed calls leave stale permissions; duplicate permissions fail', () {
    final root = _tree(writer);
    final allowed = _allowed(scanPrivateFileIo(sourceRoot: root).single);
    expect(
      checkPrivateFileIo(
        sourceRoot: root,
        inventory: _inventory([allowed, allowed]),
      ),
      contains(contains('duplicate exact permission')),
    );
    File('${root.path}/lib/sample.dart').writeAsStringSync('void save() {}');
    final errors = checkPrivateFileIo(
      sourceRoot: root,
      inventory: _inventory([allowed]),
    );
    expect(errors.single, contains('STALE'));
    expect(errors.single, contains('fixture'));
    expect(errors.single, contains('Reviewed synthetic call'));
  });

  test('identical calls on one line require separate permissions', () {
    final root = _tree(
      "void f() { File('x').writeAsBytes([1]); File('x').writeAsBytes([1]); }",
    );
    final sites = scanPrivateFileIo(sourceRoot: root);
    expect(sites, hasLength(2));
    expect(sites.first.ordinal, isNot(sites.last.ordinal));
    expect(
      checkPrivateFileIo(
        sourceRoot: root,
        inventory: _inventory([_allowed(sites.first)]),
      ),
      hasLength(1),
    );
    expect(
      checkPrivateFileIo(
        sourceRoot: root,
        inventory: _inventory(sites.map(_allowed).toList()),
      ),
      isEmpty,
    );
  });

  test('covers copies, rename, sync, cascades, aliases, handles and sinks', () {
    final root = _tree(r"""
import 'dart:io' as io;
Future<void> exercise(io.File typed, io.RandomAccessFile handle, io.IOSink sink) async {
  final file = io.File('x');
  await file.copy('y');
  file.copySync('z');
  await file.rename('next');
  file.renameSync('next2');
  file.writeAsBytesSync([1]);
  file.writeAsStringSync('x');
  file..writeAsBytes([2])..writeAsString('b');
  (await file.copy('a')).writeAsBytes([3]);
  typed.writeAsString('c');
  final output = file.openWrite();
  output.add([4]);
  output.addStream(Stream.value([5]));
  sink.write('x');
  sink.writeln('y');
  sink.writeAll(['a', 'b']);
  final random = await file.open(mode: io.FileMode.append);
  random.writeFrom([1]);
  random.writeByte(2);
  handle.writeString('c');
  handle.writeFromSync([3]);
  handle.writeByteSync(3);
  handle.writeStringSync('d');
  handle.truncate(0);
  handle.truncateSync(0);
  file.openSync(mode: io.FileMode.write);
  io.Directory('stage').rename('final');
}
""");
    final sites = scanPrivateFileIo(sourceRoot: root);
    expect(
      sites.map((s) => s.operation),
      containsAll([
        'copy',
        'copySync',
        'rename',
        'renameSync',
        'writeAsBytesSync',
        'writeAsStringSync',
        'writeAsBytes',
        'writeAsString',
        'openWrite',
        'add',
        'addStream',
        'write',
        'writeln',
        'writeAll',
        'open',
        'writeFrom',
        'writeByte',
        'writeString',
        'writeFromSync',
        'writeByteSync',
        'writeStringSync',
        'truncate',
        'truncateSync',
        'openSync',
      ]),
    );
    expect(sites.where((s) => s.operation == 'writeAsBytes'), hasLength(2));
    final errors = checkPrivateFileIo(
      sourceRoot: root,
      inventory: _inventory(),
    );
    expect(errors, hasLength(sites.length));
    expect(errors.every((e) => e.contains('UNLISTED')), isTrue);
  });

  test('reads, native output paths and preference callers are reviewed', () {
    final root = _tree(r"""
import 'dart:io';
Future<void> example(dynamic prefs, dynamic recorder) async {
  File('x').readAsBytes();
  File('x').readAsBytesSync();
  File('x').readAsString();
  File('x').readAsStringSync();
  File('x').openRead();
  Image.file(File('x'));
  FileImage(File('x'));
  VideoPlayerController.file(File('x'));
  DeviceFileSource('x');
  recorder.start(config, path: 'synthetic.wav');
  FlutterImageCompress.compressAndGetFile('in', 'out');
  prefs.setString('draft_new', 'synthetic');
}
""");
    final sites = scanPrivateFileIo(sourceRoot: root);
    expect(
      sites.map((s) => s.operation),
      containsAll([
        'readAsBytes',
        'readAsBytesSync',
        'readAsString',
        'readAsStringSync',
        'openRead',
        'Image.file',
        'FileImage',
        'VideoPlayerController.file',
        'DeviceFileSource',
        'start',
        'compressAndGetFile',
        'setString',
      ]),
    );
    expect(
      checkPrivateFileIo(sourceRoot: root, inventory: _inventory()),
      hasLength(12),
    );
    expect(
      sites.singleWhere((s) => s.operation == 'setString').keyExpression,
      "'draft_new'",
    );
  });

  test('wrapper approval cannot hide a new preference caller', () {
    final root = _tree("""
void forward(dynamic prefs, String key, String value) {
  prefs.setString(key, value);
}
void caller(dynamic wrapper) {
  wrapper.setString('draft_new', 'synthetic');
}
""");
    final sites = scanPrivateFileIo(sourceRoot: root);
    final entry = _allowed(sites.first)
      ..['preference'] = {
        'domain': "Reviewed synthetic 'draft_new' only",
        'classification': 'content',
        'definitions': ['fixture-key'],
        'keys': ['draft_new'],
        'keyClassifications': {'draft_new': 'content'},
      };
    final inventory = _inventory([entry])
      ..['evidence'] = [
        {
          'id': 'fixture-key',
          'file': 'lib/sample.dart',
          'source': "  wrapper.setString('draft_new', 'synthetic');",
          'declaration': 'caller',
          'reason': 'Exact synthetic preference key',
          'kind': 'key-definition',
          'classes': ['fixture'],
          'disposition': 'route',
          'phases': [10],
          'status': 'source-confirmed',
        },
      ];
    final errors = checkPrivateFileIo(sourceRoot: root, inventory: inventory);
    expect(errors, contains(contains('UNLISTED')));
  });

  test('public and protected calls need explicit retained reasons', () {
    for (final source in [
      "void f() { File('public-installer').readAsBytes(); }",
      "void f() { sqlite.sqlite3.open('encrypted-main'); }",
      "void f() { File('existing.uhm').rename('retained.uhm'); }",
    ]) {
      final root = _tree(source);
      expect(
        checkPrivateFileIo(sourceRoot: root, inventory: _inventory()),
        isNotEmpty,
      );
      final site = scanPrivateFileIo(sourceRoot: root).single;
      expect(
        checkPrivateFileIo(
          sourceRoot: root,
          inventory: _inventory([_allowed(site, disposition: 'retained')]),
        ),
        isEmpty,
      );
    }
  });

  test(
    'File construction, comments, literals and memory do not imply disk I/O',
    () {
      final root = _tree(r"""
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
void f() {
  // File('x').writeAsBytes([1]);
  const text = "File('x').writeAsString('not executed')";
  final file = File('synthetic');
  file.exists();
  final buffer = StringBuffer();
  buffer.write(text);
  buffer..writeln('memory')..writeAll(['only']);
  final bytes = BytesBuilder();
  bytes.add([1]);
  final controller = StreamController<List<int>>();
  controller.add([2]);
  controller.addStream(Stream.value([3]));
  controller.sink.addStream(Stream.value([4]));
}
""");
      expect(
        checkPrivateFileIo(sourceRoot: root, inventory: _inventory()),
        isEmpty,
      );
    },
  );

  test('unresolved XML copy and domain rename get narrow non-file review', () {
    final root = _tree("""
void f(dynamic xml, dynamic domain) {
  xml.copy();
  domain.rename('logical title');
}
""");
    final sites = scanPrivateFileIo(sourceRoot: root);
    // No name-based permission: these are ambiguous, not proven private writes.
    expect(sites.every((s) => s.kind == 'disk-or-review'), isTrue);
    final entries = sites
        .map(
          (site) => _allowed(site, disposition: 'retained')
            ..['reason'] =
                'Synthetic non-file API; exact lookalike, no raw File call',
        )
        .toList();
    expect(
      checkPrivateFileIo(sourceRoot: root, inventory: _inventory(entries)),
      isEmpty,
    );
  });

  test('parts and generated Dart are scanned; diagnostics are stable', () {
    final root = _tree(
      "part of 'owner.dart';\nvoid f() { File('x').openRead(); }",
      file: 'z/part.g.dart',
    );
    File(
      '${root.path}/lib/a.dart',
    ).writeAsStringSync("void f() { File('z').writeAsBytes([1]); }");
    final first = checkPrivateFileIo(sourceRoot: root, inventory: _inventory());
    expect(first, hasLength(2));
    expect(first, orderedEquals([...first]..sort()));
    expect(
      checkPrivateFileIo(sourceRoot: root, inventory: _inventory()),
      first,
    );
    expect(
      normalizePrivateIoPath(r'lib\nested\..\sample.dart'),
      'lib/sample.dart',
    );
    final sites = scanPrivateFileIo(sourceRoot: root);
    final entries = sites.map(_allowed).toList();
    entries.first['file'] = entries.first['file'].toString().replaceAll(
      '/',
      r'\',
    );
    // Input paths normalize before matching. Fixtures may come from Windows.
    expect(
      checkPrivateFileIo(sourceRoot: root, inventory: _inventory(entries)),
      isEmpty,
    );
  });

  test('new helper callers are not raw sinks; a copy beside one is', () {
    final root = _tree("""
void save(dynamic service) {
  service.copyToAppStorage(attachment);
  service.copyAudioToAppStorage(audio);
}
""");
    expect(
      checkPrivateFileIo(sourceRoot: root, inventory: _inventory()),
      isEmpty,
    );
    File('${root.path}/lib/sample.dart').writeAsStringSync("""
void save(dynamic service) {
  service.copyToAppStorage(attachment);
  File('private').copy('durable');
}
""");
    final errors = checkPrivateFileIo(
      sourceRoot: root,
      inventory: _inventory(),
    );
    expect(errors, hasLength(1));
    expect(errors.single, contains('lib/sample.dart:3'));
    expect(errors.single, contains('copy'));
  });

  test('changing a key definition cannot reuse a caller permission', () {
    final root = _tree("""
const key = 'draft_new';
void save(dynamic prefs) { prefs.setString(key, 'synthetic'); }
""");
    final site = scanPrivateFileIo(sourceRoot: root).single;
    final evidence = <String, dynamic>{
      'id': 'key-definition',
      'file': 'lib/sample.dart',
      'source': "const key = 'draft_new';",
      'declaration': 'key',
      'reason': 'Synthetic literal key domain',
      'kind': 'key-definition',
      'classes': ['fixture'],
      'disposition': 'route',
      'phases': [10],
      'status': 'source-confirmed',
    };
    final entry = _allowed(site)
      ..['preference'] = {
        'domain': 'draft_new',
        'classification': 'content',
        'keys': ['draft_new'],
        'keyClassifications': {'draft_new': 'content'},
        'definitions': ['key-definition'],
      };
    final inventory = _inventory([entry])..['evidence'] = [evidence];
    expect(checkPrivateFileIo(sourceRoot: root, inventory: inventory), isEmpty);
    File('${root.path}/lib/sample.dart').writeAsStringSync("""
const key = 'new_private_domain';
void save(dynamic prefs) { prefs.setString(key, 'synthetic'); }
""");
    final errors = checkPrivateFileIo(sourceRoot: root, inventory: inventory);
    expect(errors.single, contains('STALE source evidence key-definition'));
    expect(errors.single, contains('lib/sample.dart'));
    expect(
      validatePrivateFileInventory({
        ...inventory,
        'evidence': [
          {...evidence, 'kind': 'native', 'status': 'encrypted'},
        ],
      }),
      contains(contains('native proof is unverified')),
    );
    expect(
      validatePrivateFileInventory({
        ...inventory,
        'evidence': [
          {...evidence, 'source': ''},
        ],
      }),
      contains(contains('exact source evidence required')),
    );
    expect(
      validatePrivateFileInventory({...inventory, 'evidence': []}),
      contains(contains('preference needs a key domain')),
    );
  });

  test('rejects malformed and broad permissions', () {
    final root = _tree(writer);
    final entry = _allowed(scanPrivateFileIo(sourceRoot: root).single);
    for (final mutation in <Map<String, dynamic>>[
      {'reason': ''},
      {'phases': []},
      {
        'phases': [0],
      },
      {
        'phases': [16],
      },
      {
        'phases': ['5'],
      },
      {
        'classes': ['missing'],
      },
      {'file': 'lib/**'},
      {'file': '../outside.dart'},
      {'operation': '*'},
      {'declaration': '*'},
      {'anchor': ''},
      {'line': 0},
      {'column': 0},
      {'ordinal': 0},
      {'ordinal': '1'},
      {'disposition': 'ignore'},
      {'count': 50},
      {'kind': 'unknown'},
    ]) {
      expect(
        validatePrivateFileInventory(
          _inventory([
            {...entry, ...mutation},
          ]),
        ),
        isNotEmpty,
        reason: mutation.toString(),
      );
    }
    final missingPhase = {...entry}..remove('phases');
    expect(
      validatePrivateFileInventory(_inventory([missingPhase])),
      isNotEmpty,
    );
  });
}

void stableIdentityTests() {
  const path = 'lib/services/voice/tts_audio_cache.dart';
  final original = File(path).readAsStringSync();
  const call = 'await file.writeAsBytes(wavBytes);';

  Map<String, dynamic> inventory() {
    final full = loadPrivateFileInventory(
      File('test/fixtures/private_file_io_inventory.json'),
    );
    return {
      ...full,
      'entries': (full['entries'] as List)
          .where((row) => (row as Map)['file'] == path)
          .toList(),
      'evidence': (full['evidence'] as List)
          .where((row) => (row as Map)['file'] == path)
          .toList(),
    };
  }

  test('real-file copy tolerates blank lines and comments', () {
    final shifted = original
        .replaceFirst(call, '\n// harmless comment\n$call')
        .replaceFirst(
          'if (_cacheDir != null)',
          '// comment inside source evidence\n    if (_cacheDir != null)',
        );
    final root = _tree(
      '\n// harmless file comment\n$shifted',
      file: path.substring(4),
    );
    final errors = checkPrivateFileIo(sourceRoot: root, inventory: inventory());
    expect(errors, isEmpty, reason: errors.join('\n'));
  });

  test('real-file copy rejects a new write with file, method and API', () {
    final root = _tree(
      original.replaceFirst(
        call,
        "$call\n    File('synthetic-bypass').writeAsBytes([1]);",
      ),
      file: path.substring(4),
    );
    final errors = checkPrivateFileIo(sourceRoot: root, inventory: inventory());
    expect(errors, hasLength(1));
    expect(errors.single, contains(path));
    expect(errors.single, contains('TtsAudioCache.store'));
    expect(errors.single, contains('writeAsBytes'));
    expect(errors.single, contains('synthetic-bypass'));
  });

  test('real-file copy rejects moving the call to a different method', () {
    final root = _tree(
      original
          .replaceFirst(call, '')
          .replaceFirst(
            '  Future<void> _evict() async {',
            '  Future<void> moved(File file, Uint8List wavBytes) async {\n'
                '    $call\n'
                '  }\n\n'
                '  Future<void> _evict() async {',
          ),
      file: path.substring(4),
    );
    final errors = checkPrivateFileIo(sourceRoot: root, inventory: inventory());
    expect(errors.where((e) => e.contains('UNLISTED')), hasLength(1));
    expect(errors.where((e) => e.contains('STALE')), hasLength(1));
    expect(errors.join('\n'), contains('TtsAudioCache.moved'));
    expect(errors.join('\n'), contains('TtsAudioCache.store'));
  });
}

void inventoryUpdateTests() {
  const source = """
import 'dart:io';
void save() {
  File('synthetic-private.bin').writeAsBytes([1, 2]);
}
""";

  Map<String, dynamic> reviewed(Directory root) =>
      _inventory([_allowed(scanPrivateFileIo(sourceRoot: root).single)]);

  PrivateFileInventoryUpdate refresh(
    Directory root,
    Map<String, dynamic> inventory,
  ) => updatePrivateFileInventory(sourceRoot: root, inventory: inventory);

  test('a new write gets a failing placeholder, never a permission', () {
    final root = _tree(
      source.replaceFirst(
        '\n}',
        "\n  File('added.bin').writeAsString('x');\n}",
      ),
    );
    final base = scanPrivateFileIo(sourceRoot: root).first;
    final update = refresh(root, _inventory([_allowed(base)]));
    expect(update.added.single, contains('writeAsString'));
    final added = (update.inventory['entries'] as List)
        .cast<Map<String, dynamic>>()
        .singleWhere((row) => row.containsKey(privateFileReviewField));
    expect(added['classes'], isEmpty);
    expect(added['reason'], isEmpty);
    expect(added['disposition'], isEmpty);
    final errors = checkPrivateFileIo(
      sourceRoot: root,
      inventory: update.inventory,
    );
    expect(errors.single, contains('NEEDS REVIEW'));
    expect(errors.single, contains('classify this entry'));
    expect(errors.single, contains("File ( 'added.bin' )"));
    expect(update.remaining, errors);
    final message = privateFileInventoryFailure(errors);
    expect(message, contains(privateFileInventoryUpdateCommand));
    expect(message, contains('AGENTS.md'));
    expect(message, contains("'added.bin'"));
  });

  test('a new preference placeholder also blocks until classified', () {
    final root = _tree("void f(dynamic p) { p.setString('k', 'v'); }");
    final update = refresh(root, _inventory());
    final row = (update.inventory['entries'] as List).single as Map;
    expect(row['keyExpression'], "'k'");
    expect((row['preference'] as Map)['definitions'], isEmpty);
    expect(update.remaining.single, contains('NEEDS REVIEW'));
    row.remove(privateFileReviewField);
    // Removing the marker without classifying cannot pass either.
    expect(
      checkPrivateFileIo(sourceRoot: root, inventory: update.inventory),
      isNotEmpty,
    );
  });

  test('an identical call that moved keeps its reviewed classification', () {
    final root = _tree(source);
    final inventory = reviewed(root);
    ((inventory['entries'] as List).single as Map)['reason'] =
        'Reviewed synthetic call. Enclosing entry: save.';
    File(
      '${root.path}/lib/sample.dart',
    ).writeAsStringSync(source.replaceFirst('void save()', 'void persist()'));
    expect(
      checkPrivateFileIo(sourceRoot: root, inventory: inventory),
      hasLength(2),
    );
    final update = refresh(root, inventory);
    expect(update.moved.single, contains('persist'));
    expect(update.added, isEmpty);
    expect(update.removed, isEmpty);
    expect(update.remaining, isEmpty);
    final row = (update.inventory['entries'] as List).single as Map;
    expect(row['declaration'], 'persist');
    expect(row['classes'], ['fixture']);
    expect(row['reason'], 'Reviewed synthetic call. Enclosing entry: persist.');
  });

  test('an edited call carries its class but needs confirmation', () {
    final root = _tree(source);
    final inventory = reviewed(root);
    File(
      '${root.path}/lib/sample.dart',
    ).writeAsStringSync(source.replaceFirst('[1, 2]', '[7, 8]'));
    final update = refresh(root, inventory);
    expect(update.changed.single, contains('[ 7 , 8 ]'));
    final row = (update.inventory['entries'] as List).single as Map;
    expect(row['classes'], ['fixture']);
    expect(row[privateFileReviewField], contains('CHANGED'));
    expect(update.remaining.single, contains('NEEDS REVIEW'));
    row.remove(privateFileReviewField);
    expect(
      checkPrivateFileIo(sourceRoot: root, inventory: update.inventory),
      isEmpty,
    );
  });

  test('removed calls drop out; output is stable and in source order', () {
    final root = _tree("""
void b() { File('b').writeAsBytes([1]); }
void a() { File('a').writeAsBytes([1]); }
""");
    final sites = scanPrivateFileIo(sourceRoot: root);
    final inventory = _inventory([
      for (final site in sites) _allowed(site),
      _allowed(sites.first)..['declaration'] = 'gone',
    ]);
    final update = refresh(root, inventory);
    expect(update.removed.single, contains('gone'));
    expect(
      (update.inventory['entries'] as List).map((row) => row['declaration']),
      ['b', 'a'],
    );
    final encoded = encodePrivateFileInventory(update.inventory);
    expect(encoded, endsWith('}\n'));
    expect(
      encodePrivateFileInventory(refresh(root, update.inventory).inventory),
      encoded,
    );
  });
}
