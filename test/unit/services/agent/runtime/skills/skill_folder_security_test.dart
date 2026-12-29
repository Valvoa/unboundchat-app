// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/runtime/skills/skill_package_io.dart';

const _source = '---\nname: demo\ndescription: A demo skill.\n---\nDo it.\n';
const _io = SkillPackageIo();

Future<Directory> _folder() async {
  final root = await Directory.systemTemp.createTemp('skill-folder-budget-');
  addTearDown(() => root.delete(recursive: true));
  await File('${root.path}/SKILL.md').writeAsString(_source);
  await Directory('${root.path}/references').create();
  return root;
}

void main() {
  test('folder import rejects actual cumulative text over five MiB', () async {
    final root = await _folder();
    final archive = Archive()..addFile(ArchiveFile.string('SKILL.md', _source));
    for (var i = 0; i < 5; i++) {
      final text = 'a' * 1048576;
      await File('${root.path}/references/$i.md').writeAsString(text);
      archive.addFile(ArchiveFile.string('references/$i.md', text));
    }
    await expectLater(_io.importFolder(root), throwsFormatException);
    expect(
      () => _io.importZip(Uint8List.fromList(ZipEncoder().encode(archive))),
      throwsFormatException,
    );
  });

  test('exact per-file and total byte boundaries are accepted', () async {
    final root = await _folder();
    for (var i = 0; i < 5; i++) {
      final length = i == 4 ? 1048576 - utf8.encode(_source).length : 1048576;
      await File('${root.path}/references/$i.md').writeAsString('a' * length);
    }
    final package = await _io.importFolder(root);
    expect(package.files.length, 5);
    expect(package.files['references/0.md']!.content.length, 1048576);
    expect(
      package.files.values.fold<int>(
        utf8.encode(_source).length,
        (total, file) => total + utf8.encode(file.content).length,
      ),
      SkillPackageIo.maxTotalTextBytes,
    );
  });

  test(
    'safe sparse oversized file is rejected before materializing its bytes',
    () async {
      final root = await _folder();
      final opened = await File(
        '${root.path}/references/sparse.md',
      ).open(mode: FileMode.write);
      try {
        await opened.setPosition(16 * 1048576);
        await opened.writeByte(0);
      } finally {
        await opened.close();
      }
      await expectLater(_io.importFolder(root), throwsFormatException);
    },
  );

  test('file count and directory metadata are bounded', () async {
    final root = await _folder();
    for (var i = 0; i < 100; i++) {
      await File('${root.path}/references/$i.md').writeAsString('a');
    }
    await expectLater(_io.importFolder(root), throwsFormatException);
    await Directory('${root.path}/references').delete(recursive: true);
    for (var i = 0; i < 400; i++) {
      await Directory('${root.path}/empty-$i').create();
    }
    await expectLater(_io.importFolder(root), throwsFormatException);
  });

  test(
    'root, child-file and child-directory links are rejected',
    () async {
      final root = await _folder();
      final sibling = await Directory.systemTemp.createTemp(
        'skill-folder-link-',
      );
      addTearDown(() => sibling.delete(recursive: true));
      final outside = File('${sibling.path}/outside.md');
      await outside.writeAsString('Outside');
      final rootLink = await Link(
        '${sibling.path}/root-link',
      ).create(root.path);
      await expectLater(
        _io.importFolder(Directory(rootLink.path)),
        throwsFormatException,
      );
      final fileLink = await Link(
        '${root.path}/references/link.md',
      ).create(outside.path);
      await expectLater(_io.importFolder(root), throwsFormatException);
      await fileLink.delete();
      await Link('${root.path}/references/linked-dir').create(sibling.path);
      await expectLater(_io.importFolder(root), throwsFormatException);
    },
    skip: Platform.isWindows
        ? 'Windows link privilege is environment-specific.'
        : false,
  );

  test(
    'Unix special nodes are rejected before an open can block',
    () async {
      final root = await _folder();
      final result = await Process.run('mkfifo', [
        '${root.path}/references/pipe.md',
      ]);
      expect(result.exitCode, 0);
      await expectLater(
        _io.importFolder(root, deadline: const Duration(seconds: 1)),
        throwsFormatException,
      );
    },
    skip: Platform.isWindows ? 'POSIX named pipes are unavailable.' : false,
  );

  test(
    'invalid UTF8 and unsupported package paths fail without partial result',
    () async {
      final root = await _folder();
      final invalid = File('${root.path}/references/invalid.md');
      await invalid.writeAsBytes([0xff]);
      await expectLater(_io.importFolder(root), throwsFormatException);
      await invalid.delete();
      await File('${root.path}/unsupported.txt').writeAsString('x');
      await expectLater(_io.importFolder(root), throwsFormatException);
    },
  );

  test(
    'cancellation and deadline leave independent folder import usable',
    () async {
      final root = await _folder();
      final cancellation = SkillImportCancellation();
      final pending = _io.importFolder(root, cancellation: cancellation);
      cancellation.cancel();
      await expectLater(pending, throwsA(isA<SkillImportCancelledException>()));
      await expectLater(
        _io.importFolder(root, deadline: const Duration(microseconds: 1)),
        throwsA(isA<TimeoutException>()),
      );
      expect((await _io.importFolder(root)).name, 'demo');
    },
  );

  test(
    'folder parsing runs away from caller and can be cancelled during reads',
    () async {
      final root = await _folder();
      for (var i = 0; i < 4; i++) {
        await File(
          '${root.path}/references/$i.md',
        ).writeAsString('a' * 1048576);
      }
      var ticks = 0;
      final heartbeat = Timer.periodic(
        const Duration(milliseconds: 1),
        (_) => ticks++,
      );
      try {
        expect((await _io.importFolder(root)).files.length, 4);
        expect(ticks, greaterThan(2));
        final cancellation = SkillImportCancellation();
        final pending = _io.importFolder(root, cancellation: cancellation);
        final signal = Timer(
          const Duration(milliseconds: 2),
          cancellation.cancel,
        );
        try {
          await expectLater(
            pending,
            throwsA(isA<SkillImportCancelledException>()),
          );
        } finally {
          signal.cancel();
        }
        expect((await _io.importFolder(root)).name, 'demo');
      } finally {
        heartbeat.cancel();
      }
    },
  );
}
