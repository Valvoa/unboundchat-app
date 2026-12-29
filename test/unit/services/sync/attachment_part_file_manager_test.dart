// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;
import 'package:unboundchat/services/sync/attachment_part_file_manager.dart';

const _attachmentId = '11111111-1111-4111-8111-111111111111';
const _letteredAttachmentId = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
const _tempId = '22222222-2222-4222-8222-222222222222';
const _otherTempId = '33333333-3333-4333-8333-333333333333';
const _thirdTempId = '44444444-4444-4444-8444-444444444444';

String _partName(String tempId) => '.$_attachmentId-$tempId.part';

Future<File> _writePart(
  Directory directory,
  String name,
  DateTime modified,
) async {
  final file = File(path.join(directory.path, name));
  await file.writeAsBytes([1, 2, 3]);
  await file.setLastModified(modified);
  return file;
}

void main() {
  late Directory directory;
  late DateTime now;
  late AttachmentPartFileManager manager;

  setUp(() {
    directory = Directory.systemTemp.createTempSync('attachment_parts_');
    now = DateTime.utc(2026, 7, 31, 12);
    manager = AttachmentPartFileManager(now: () => now);
  });

  tearDown(() {
    if (directory.existsSync()) {
      directory.deleteSync(recursive: true);
    }
  });

  test('fresh owned part survives until it becomes stale', () async {
    final part = await _writePart(directory, _partName(_tempId), now);

    expect(await manager.purgeStaleFiles(directory), 0);
    expect(await part.exists(), isTrue);

    now = now.add(
      AttachmentPartFileManager.staleThreshold + const Duration(seconds: 1),
    );

    expect(await manager.purgeStaleFiles(directory), 1);
    expect(await part.exists(), isFalse);
  });

  test('registered active path is never deleted', () async {
    final part = await _writePart(
      directory,
      _partName(_tempId),
      now.subtract(
        AttachmentPartFileManager.staleThreshold + const Duration(minutes: 1),
      ),
    );
    AttachmentPartFileManager.registerActive(part.path);
    addTearDown(() {
      AttachmentPartFileManager.unregisterActive(part.path);
    });

    expect(await manager.purgeStaleFiles(directory), 0);
    expect(await part.exists(), isTrue);
  });

  test(
    'foreign files, malformed names, directories, and links survive',
    () async {
      final old = now.subtract(
        AttachmentPartFileManager.staleThreshold + const Duration(minutes: 1),
      );
      final foreignPart = await _writePart(directory, 'foreign.part', old);
      final malformed = await _writePart(
        directory,
        '.$_attachmentId-not-a-uuid.part',
        old,
      );
      final uppercase = await _writePart(
        directory,
        '.${_letteredAttachmentId.toUpperCase()}-$_tempId.part',
        old,
      );
      final finalPrefixPart = await _writePart(
        directory,
        '$_attachmentId-name.part',
        old,
      );
      final ownedNameDirectory = Directory(
        path.join(directory.path, _partName(_otherTempId)),
      );
      await ownedNameDirectory.create();
      final linkTarget = await _writePart(directory, 'link-target.bin', old);
      final ownedNameLink = Link(
        path.join(directory.path, _partName(_thirdTempId)),
      );
      await ownedNameLink.create(linkTarget.path);

      expect(await manager.purgeStaleFiles(directory), 0);
      expect(await foreignPart.exists(), isTrue);
      expect(await malformed.exists(), isTrue);
      expect(await uppercase.exists(), isTrue);
      expect(await finalPrefixPart.exists(), isTrue);
      expect(await ownedNameDirectory.exists(), isTrue);
      expect(await ownedNameLink.exists(), isTrue);
      expect(await linkTarget.exists(), isTrue);
    },
  );

  test('removes every stale owned part in one purge', () async {
    final old = now.subtract(
      AttachmentPartFileManager.staleThreshold + const Duration(minutes: 1),
    );
    final parts = [
      await _writePart(directory, _partName(_tempId), old),
      await _writePart(directory, _partName(_otherTempId), old),
      await _writePart(directory, _partName(_thirdTempId), old),
    ];

    expect(await manager.purgeStaleFiles(directory), parts.length);
    for (final part in parts) {
      expect(await part.exists(), isFalse);
    }
  });
}
