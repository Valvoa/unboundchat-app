// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/runtime/skills/skill_package_io.dart';

const _source = '---\nname: demo\ndescription: A demo skill.\n---\nDo it.\n';
const _io = SkillPackageIo();

Uint8List _zip({Map<String, String> files = const {}, bool stored = false}) {
  final archive = Archive();
  for (final entry in {'SKILL.md': _source, ...files}.entries) {
    final file = ArchiveFile.string(entry.key, entry.value);
    if (stored) file.compression = CompressionType.none;
    archive.addFile(file);
  }
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

List<int> _centralOffsets(Uint8List bytes) {
  final data = ByteData.sublistView(bytes);
  final end = bytes.length - 22;
  var at = data.getUint32(end + 16, Endian.little);
  final count = data.getUint16(end + 10, Endian.little);
  final result = <int>[];
  for (var i = 0; i < count; i++) {
    result.add(at);
    at +=
        46 +
        data.getUint16(at + 28, Endian.little) +
        data.getUint16(at + 30, Endian.little) +
        data.getUint16(at + 32, Endian.little);
  }
  return result;
}

void _patchBoth(
  Uint8List bytes,
  int centralField,
  int localField,
  int value, {
  bool short = false,
  int entry = 1,
}) {
  final data = ByteData.sublistView(bytes);
  final central = _centralOffsets(bytes)[entry];
  final local = data.getUint32(central + 42, Endian.little);
  if (short) {
    data.setUint16(central + centralField, value, Endian.little);
    data.setUint16(local + localField, value, Endian.little);
  } else {
    data.setUint32(central + centralField, value, Endian.little);
    data.setUint32(local + localField, value, Endian.little);
  }
}

void _rename(Uint8List bytes, int entry, String name) {
  final data = ByteData.sublistView(bytes);
  final central = _centralOffsets(bytes)[entry];
  final local = data.getUint32(central + 42, Endian.little);
  final encoded = utf8.encode(name);
  expect(encoded.length, data.getUint16(central + 28, Endian.little));
  bytes.setRange(central + 46, central + 46 + encoded.length, encoded);
  bytes.setRange(local + 30, local + 30 + encoded.length, encoded);
}

void main() {
  test('bounded inflater preserves stored and high-ratio valid content', () {
    final text = 'abcdefgh' * 131072;
    for (final stored in [false, true]) {
      final bytes = _zip(files: {'references/large.md': text}, stored: stored);
      expect(_io.importZip(bytes).files['references/large.md']!.content, text);
    }
  });

  test('ordinary explicit directories are accepted', () {
    final archive = Archive()
      ..addFile(ArchiveFile.directory('demo/'))
      ..addFile(ArchiveFile.directory('demo/references/'))
      ..addFile(ArchiveFile.string('demo/SKILL.md', _source))
      ..addFile(ArchiveFile.string('demo/references/a.md', 'A'));
    expect(
      _io
          .importZip(Uint8List.fromList(ZipEncoder().encode(archive)))
          .files['references/a.md']!
          .content,
      'A',
    );
  });

  test('aggregate and file-count budgets are enforced', () {
    expect(
      () => _io.importZip(
        _zip(
          files: {
            for (var i = 0; i < 5; i++) 'references/$i.md': 'a' * 1048576,
          },
        ),
      ),
      throwsFormatException,
    );
    expect(
      () => _io.importZip(
        _zip(files: {for (var i = 0; i < 100; i++) 'references/$i.md': 'a'}),
      ),
      throwsFormatException,
    );
  });

  test('actual expansion cannot exceed a forged smaller declaration', () {
    final bytes = _zip(files: {'references/large.md': 'a' * 1048576});
    _patchBoth(bytes, 24, 22, 1);
    expect(() => _io.importZip(bytes), throwsFormatException);
  });

  test('actual size must equal an overstated declaration', () {
    final bytes = _zip(files: {'references/large.md': 'text'});
    _patchBoth(bytes, 24, 22, 8);
    expect(() => _io.importZip(bytes), throwsFormatException);
  });

  test('content CRC is checked after bounded inflation', () {
    final bytes = _zip(files: {'references/large.md': 'text'});
    _patchBoth(bytes, 16, 14, 0);
    expect(() => _io.importZip(bytes), throwsFormatException);
  });

  test('local and central promises must agree', () {
    final bytes = _zip();
    ByteData.sublistView(bytes).setUint32(22, 3, Endian.little);
    expect(() => _io.importZip(bytes), throwsFormatException);
  });

  test('central directory count cannot hide extra records', () {
    final bytes = _zip(files: {'references/a.md': 'A'});
    final view = ByteData.sublistView(bytes);
    final end = bytes.length - 22;
    view.setUint16(end + 8, 1, Endian.little);
    view.setUint16(end + 10, 1, Endian.little);
    expect(() => _io.importZip(bytes), throwsFormatException);
  });

  test('duplicates and slash aliases are rejected before decoding content', () {
    for (final alias in ['references/a.md', r'references\a.md']) {
      final bytes = _zip(
        files: {'references/a.md': 'A', 'references/b.md': 'B'},
      );
      _rename(bytes, 2, alias);
      expect(() => _io.importZip(bytes), throwsFormatException);
    }
  });

  test('links and Unix special files are rejected in metadata', () {
    for (final mode in [0xa000, 0x1000, 0x2000, 0x6000]) {
      final bytes = _zip(files: {'references/a.md': 'A'});
      final view = ByteData.sublistView(bytes);
      view.setUint32(_centralOffsets(bytes)[1] + 38, mode << 16, Endian.little);
      expect(() => _io.importZip(bytes), throwsFormatException);
    }
  });

  test('traversal, roots and controls are refused', () {
    for (final path in [
      '../SKILL.md',
      '/SKILL.md',
      'C:/SKILL.md',
      'references/../a.md',
      'references/./a.md',
      'references//a.md',
      'references/\u0000.md',
    ]) {
      expect(
        () => _io.importZip(_zip(files: {path: 'A'})),
        throwsFormatException,
      );
    }
  });

  test(
    'unsupported compression, encryption, ZIP64 and volumes are refused',
    () {
      for (final flags in [1, 0x40, 0x2000]) {
        final bytes = _zip(files: {'references/a.md': 'A'});
        _patchBoth(bytes, 8, 6, flags, short: true);
        expect(() => _io.importZip(bytes), throwsFormatException);
      }
      final method = _zip(files: {'references/a.md': 'A'});
      _patchBoth(method, 10, 8, 99, short: true);
      expect(() => _io.importZip(method), throwsFormatException);
      for (final field in [4, 10]) {
        final bytes = _zip();
        ByteData.sublistView(bytes).setUint16(
          bytes.length - 22 + field,
          field == 4 ? 1 : 0xffff,
          Endian.little,
        );
        expect(() => _io.importZip(bytes), throwsFormatException);
      }
    },
  );

  test(
    'metadata and compressed input are bounded before worker startup',
    () async {
      final bytes = _zip();
      final view = ByteData.sublistView(bytes);
      view.setUint16(bytes.length - 14, 401, Endian.little);
      view.setUint16(bytes.length - 12, 401, Endian.little);
      await expectLater(_io.importBytes(bytes), throwsFormatException);
      await expectLater(
        _io.importBytes(Uint8List(SkillPackageIo.maxArchiveBytes + 1)),
        throwsFormatException,
      );
    },
  );

  test(
    'worker imports ZIP and plain text and sanitizes parser failures',
    () async {
      expect((await _io.importBytes(_zip())).name, 'demo');
      expect(
        (await _io.importBytes(Uint8List.fromList(utf8.encode(_source)))).name,
        'demo',
      );
      await expectLater(
        _io.importBytes(Uint8List.fromList(utf8.encode('private secret'))),
        throwsA(
          isA<FormatException>().having(
            (error) => error.toString(),
            'sanitized error',
            isNot(contains('private secret')),
          ),
        ),
      );
    },
  );

  test(
    'cancellation before and during startup stops the owned worker',
    () async {
      final cancelled = SkillImportCancellation()..cancel();
      await expectLater(
        _io.importBytes(_zip(), cancellation: cancelled),
        throwsA(isA<SkillImportCancelledException>()),
      );
      final active = SkillImportCancellation();
      final pending = _io.importBytes(_zip(), cancellation: active);
      active.cancel();
      active.cancel();
      await expectLater(pending, throwsA(isA<SkillImportCancelledException>()));
      expect((await _io.importBytes(_zip())).name, 'demo');
    },
  );

  test('cancelling an inflating worker preserves another import', () async {
    final bytes = _zip(
      files: {for (var i = 0; i < 4; i++) 'references/$i.md': 'a' * 1048576},
    );
    final cancellation = SkillImportCancellation();
    final cancelled = _io.importBytes(bytes, cancellation: cancellation);
    final independent = _io.importBytes(_zip());
    final signal = Timer(const Duration(milliseconds: 10), cancellation.cancel);
    try {
      await expectLater(
        cancelled,
        throwsA(isA<SkillImportCancelledException>()),
      );
      expect((await independent).name, 'demo');
    } finally {
      signal.cancel();
    }
  });

  test('deadline ends import and subsequent imports still work', () async {
    await expectLater(
      _io.importBytes(_zip(), deadline: Duration.zero),
      throwsA(isA<TimeoutException>()),
    );
    await expectLater(
      _io.importBytes(_zip(), deadline: const Duration(microseconds: 1)),
      throwsA(isA<TimeoutException>()),
    );
    expect((await _io.importBytes(_zip())).name, 'demo');
  });

  test(
    'caller event loop progresses while worker inflates valid package',
    () async {
      final bytes = _zip(
        files: {for (var i = 0; i < 4; i++) 'references/$i.md': 'a' * 1048576},
      );
      var ticks = 0;
      final heartbeat = Timer.periodic(
        const Duration(milliseconds: 1),
        (_) => ticks++,
      );
      try {
        final package = await _io.importBytes(bytes);
        expect(package.files.length, 4);
        expect(ticks, greaterThan(2));
      } finally {
        heartbeat.cancel();
      }
    },
  );
}
