// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/data/providers/chat_attachment_text_extractor_provider.dart';
import 'package:unboundchat/services/file/bounded_text_reader.dart';
import 'package:unboundchat/services/file/docx_text_extractor.dart';
import 'package:unboundchat/services/file/file_picker_service.dart';
import 'package:unboundchat/services/file/stored_file_text_extractor.dart';

void main() {
  late Directory tempDirectory;

  setUp(() async {
    tempDirectory = await Directory.systemTemp.createTemp(
      'bounded-text-reader-test-',
    );
  });

  tearDown(() async {
    if (await tempDirectory.exists()) {
      await tempDirectory.delete(recursive: true);
    }
  });

  test('accepts a real file at its exact multi-byte UTF-8 limit', () async {
    const content = 'Čakovec 😀 東京';
    final file = File('${tempDirectory.path}/unicode.txt');
    await file.writeAsString(content);

    final result = await readBoundedTextFile(
      file,
      maxBytes: await file.length(),
      maxCharacters: content.length,
    );

    expect(result, content);
  });

  test('rejects a real file one byte above the byte limit', () async {
    final file = File('${tempDirectory.path}/bytes.txt');
    await file.writeAsString('four');

    await expectLater(
      readBoundedTextFile(file, maxBytes: 3, maxCharacters: 100),
      throwsA(
        isA<BoundedTextReadException>().having(
          (error) => error.failure,
          'failure',
          BoundedTextReadFailure.byteLimitExceeded,
        ),
      ),
    );
  });

  test('rejects decoded text above the character limit', () async {
    final file = File('${tempDirectory.path}/characters.txt');
    await file.writeAsString('four');

    await expectLater(
      readBoundedTextFile(file, maxBytes: 100, maxCharacters: 3),
      throwsA(
        isA<BoundedTextReadException>().having(
          (error) => error.failure,
          'failure',
          BoundedTextReadFailure.characterLimitExceeded,
        ),
      ),
    );
  });

  test('chat attachment rejects plain text above the text limit', () async {
    final file = File('${tempDirectory.path}/large.txt');
    await file.writeAsString('a' * (docxMaxExtractedCharacters + 1));
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final extractor = container.read(chatAttachmentTextExtractorProvider);
    final attachment = PickedAttachment(
      path: file.path,
      name: 'large.txt',
      size: await file.length(),
      mimeType: 'text/plain',
      type: AttachmentType.document,
    );

    await expectLater(
      extractor.extractInlineText(attachment),
      throwsA(
        isA<BoundedTextReadException>().having(
          (error) => error.failure,
          'failure',
          BoundedTextReadFailure.characterLimitExceeded,
        ),
      ),
    );
  });

  test(
    'stored file records an oversized extraction as failed without partial text',
    () async {
      final file = File('${tempDirectory.path}/large.txt');
      await file.writeAsString('a' * (docxMaxExtractedCharacters + 1));
      final result = await const StoredFileTextExtractor().extractText(
        file.path,
      );
      expect(result.status, StoredFileExtractionStatus.failed);
      expect(result.text, isNull);
    },
  );

  test('stored file keeps its malformed UTF-8 fallback', () async {
    final file = File('${tempDirectory.path}/malformed.txt');
    await file.writeAsBytes(const [0x66, 0x6f, 0x80]);

    final result = await const StoredFileTextExtractor().extractText(file.path);

    expect(result.status, StoredFileExtractionStatus.extracted);
    expect(result.text, 'fo\u{fffd}');
  });

  test('chat attachment keeps strict UTF-8 decoding', () async {
    final file = File('${tempDirectory.path}/malformed-chat.txt');
    await file.writeAsBytes(const [0x66, 0x6f, 0x80]);
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final attachment = PickedAttachment(
      path: file.path,
      name: 'malformed-chat.txt',
      size: await file.length(),
      mimeType: 'text/plain',
      type: AttachmentType.document,
    );

    await expectLater(
      container
          .read(chatAttachmentTextExtractorProvider)
          .extractInlineText(attachment),
      throwsA(isA<FormatException>()),
    );
  });

  test('stored file keeps unreadable files as failed results', () async {
    final missingPath = '${tempDirectory.path}/missing.txt';

    final result = await const StoredFileTextExtractor().extractText(
      missingPath,
    );

    expect(result.text, isNull);
    expect(result.status, StoredFileExtractionStatus.failed);
  });
}
