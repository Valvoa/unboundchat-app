// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/storage/private_file_store.dart';

void main() {
  final invalid = throwsA(
    isA<PrivateFileException>().having(
      (e) => e.errorCode,
      'sanitized code',
      AppErrorCode.privateFileBindingInvalid,
    ),
  );
  test('locator carries only a validated opaque reference', () {
    final locator = PrivateFileLocator.parse(
      'private-file:v1:attachment_123_body',
    );
    expect(locator.referenceId, 'attachment_123_body');
    expect(locator.value, 'private-file:v1:attachment_123_body');
    expect(
      PrivateFileLocator.fromReferenceId('a' * 128).referenceId,
      hasLength(128),
    );
  });
  for (final input in [
    'private-file:v2:ref',
    'private-file:v0:ref',
    'private-file:v01:ref',
    'PRIVATE-FILE:v1:ref',
    ' private-file:v1:ref',
    '\tprivate-file:v1:ref',
    'private-file:v1:ref\n',
    'private-file:v1:',
    'private-file:v1:${'a' * 129}',
    'private-file:v1:guest:object:1',
    'private-file:v1:../ref',
    'private-file:v1:ref?account=foreign',
    'private-file:v1:ref#object',
    'private-file:v1:%72ef',
    'private-file:v1:名',
    'private-file://v1/ref',
    'private-file',
    'private-filex:v1:ref',
  ]) {
    test('reserved malformed tag refuses rather than falling back: $input', () {
      expect(() => PrivateFileLocator.parseIfPrivate(input), invalid);
    });
  }
  test('nonprivate parsing result grants no reference or path permission', () {
    expect(PrivateFileLocator.parseIfPrivate('relative/blob.bin'), isNull);
    expect(PrivateFileLocator.parseIfPrivate('/foreign/blob.bin'), isNull);
    expect(() => PrivateFileLocator.parse('/foreign/blob.bin'), invalid);
    expect(() => PrivateFileLocator.fromReferenceId('foreign/object'), invalid);
  });
}
