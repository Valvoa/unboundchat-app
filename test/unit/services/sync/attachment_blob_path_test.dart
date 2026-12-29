// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/sync/attachment_blob_path.dart';

void main() {
  const owner = '11111111-1111-4111-8111-111111111111';
  const upload = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
  const generation = '$owner/.sync-generation/0/$upload';
  for (final prefix in [owner, generation]) {
    for (final (suffix, format) in [
      ('attachment/file.bin', 1),
      ('attachment/v2/file.bin', 2),
      ('attachment/v3/file.bin', 3),
    ]) {
      test('published shape $prefix/$suffix', () {
        expect(
          AttachmentBlobPath.cipherFormat('$prefix/$suffix', owner: owner),
          format,
        );
      });
    }
  }
  for (final (index, key) in [
    'other/attachment/v3/file.bin',
    '$owner-other/attachment/file.bin',
    '$owner/../file.bin',
    '$owner/./file.bin',
    '$owner//file.bin',
    '$owner/attachment/../file.bin',
    '$owner/attachment/v1/file.bin',
    '$owner/attachment/v4/file.bin',
    '$owner/attachment/nested/v3/file.bin',
    '$owner/attachment/file.bin/extra',
    '$owner/attachment/file.bin\n',
    '$owner/attachment/file.bin?query',
    '$owner/attachment/file.bin#fragment',
    '$owner/%2e%2e/file.bin',
    '$owner/back\\slash/file.bin',
    '$owner/control\u0000/file.bin',
    '$owner/.sync-generation/file.bin',
    '$owner/.sync-generation/00/$upload/attachment/v3/file.bin',
    '$owner/.sync-generation/-1/$upload/attachment/v3/file.bin',
    '$owner/.sync-generation/9223372036854775808/$upload/attachment/file.bin',
    '$owner/.sync-generation/0/------------------------------------/attachment/file.bin',
    '$owner/.sync-generation/0/aaaaaaaa-aaaa-1aaa-8aaa-aaaaaaaaaaaa/attachment/file.bin',
    '$generation/.sync-generation/file.bin',
    '$generation/../file.bin',
    'https://example.com/$owner/attachment/file.bin',
    '/$owner/attachment/file.bin',
    '$owner/workspace/id/1/v3/file.bin',
  ].indexed) {
    test('refuses unsafe or unshipped shape $index', () {
      expect(AttachmentBlobPath.cipherFormat(key, owner: owner), isNull);
    });
  }
  // Early clients stored the object under its original name, before every
  // object became `file.bin`. Such keys must stay readable.
  for (final name in [
    'pasted_image_1700000000000_1700000000001.png',
    'Invoice_2026_1700000000002.pdf',
    'voice_1700000000003.wav',
    'IMG_0001_1700000000004.JPG',
  ]) {
    test('original-name key $name is legacy v1', () {
      expect(
        AttachmentBlobPath.cipherFormat('$owner/$upload/$name', owner: owner),
        1,
      );
    });
  }
  for (final (index, key) in [
    // The legacy name needs the attachment id in front of it.
    '$owner/attachment/photo.png',
    '$owner/photo.png',
    '$owner/$upload/nested/photo.png',
    // Generation keys never carried an original name.
    '$generation/$upload/photo.png',
    '$owner/$upload/photo .png',
    '$owner/$upload/photo%2Fx.png',
    '$owner/$upload/..',
    'other/$upload/photo.png',
  ].indexed) {
    test('refuses a non-legacy original-name shape $index', () {
      expect(AttachmentBlobPath.cipherFormat(key, owner: owner), isNull);
    });
  }
  test('generation accepts the server bigint maximum', () {
    expect(
      AttachmentBlobPath.cipherFormat(
        '$owner/.sync-generation/9223372036854775807/$upload/id/v3/file.bin',
        owner: owner,
      ),
      3,
    );
  });
}
