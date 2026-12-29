// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_model.dart';
import 'package:unboundchat/services/agent/runtime/skills/skill_package_io.dart';

void main() {
  const io = SkillPackageIo();
  final package =
      SkillPackage.fromSkillMd(
        '---\nname: portable\ndescription: Portable test\n---\nUse this skill.',
      ).copyWith(
        files: const {
          'references/guide.md': SkillFile(
            content: 'Guide text',
            kind: SkillFileKind.references,
          ),
        },
      );

  test('ZIP round trip keeps SKILL.md and support files', () {
    final imported = io.importZip(io.exportZip(package));
    expect(imported.name, 'portable');
    expect(imported.body, 'Use this skill.');
    expect(imported.files['references/guide.md']?.content, 'Guide text');
  });

  test('ZIP rejects understated expansion before importing oversized text', () {
    final archive = Archive()
      ..addFile(ArchiveFile.string('SKILL.md', package.toSkillMd()))
      ..addFile(ArchiveFile.string('references/large.md', 'x' * 2097152));
    final bytes = Uint8List.fromList(ZipEncoder().encode(archive));
    final view = ByteData.sublistView(bytes);
    for (var offset = 0; offset + 46 <= bytes.length; offset++) {
      final signature = view.getUint32(offset, Endian.little);
      final local = signature == 0x04034b50;
      final central = signature == 0x02014b50;
      if (!local && !central) continue;
      final nameLength = view.getUint16(
        offset + (local ? 26 : 28),
        Endian.little,
      );
      final nameOffset = offset + (local ? 30 : 46);
      final name = String.fromCharCodes(
        bytes.sublist(nameOffset, nameOffset + nameLength),
      );
      if (name == 'references/large.md') {
        view.setUint32(offset + (local ? 22 : 24), 8, Endian.little);
      }
    }
    expect(() => io.importZip(bytes), throwsFormatException);
  });

  test('ZIP import accepts one containing skill folder', () {
    final archive = Archive()
      ..addFile(ArchiveFile.string('portable/SKILL.md', package.toSkillMd()))
      ..addFile(
        ArchiveFile.string('portable/references/guide.md', 'Guide text'),
      );
    final imported = io.importZip(
      Uint8List.fromList(ZipEncoder().encode(archive)),
    );
    expect(imported.name, 'portable');
    expect(imported.files['references/guide.md']?.content, 'Guide text');
  });

  test('ZIP import rejects traversal', () {
    final archive = Archive()
      ..addFile(ArchiveFile.string('../SKILL.md', package.toSkillMd()));
    expect(
      () => io.importZip(Uint8List.fromList(ZipEncoder().encode(archive))),
      throwsFormatException,
    );
  });

  test('folder round trip keeps SKILL.md and support files', () async {
    final root = Directory('build/skill-package-io-test');
    if (await root.exists()) await root.delete(recursive: true);
    await root.create(recursive: true);
    addTearDown(() => root.delete(recursive: true));
    final folder = Directory('${root.path}/portable');
    await io.exportFolder(package, folder);
    final imported = await io.importFolder(folder);
    expect(imported.toSkillMd(), package.toSkillMd());
    expect(imported.files['references/guide.md']?.content, 'Guide text');
  });
}
