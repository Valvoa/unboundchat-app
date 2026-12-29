// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:async';

import 'package:archive/archive.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/data/providers/chat_attachment_text_extractor_provider.dart';
import 'package:unboundchat/services/file/docx_text_extractor.dart';
import 'package:unboundchat/services/file/file_picker_service.dart';

void main() {
  group('ChatAttachmentTextExtractor', () {
    late Directory tempDir;
    late ProviderContainer container;

    setUp(() async {
      tempDir = await Directory(
        'build',
      ).createTemp('chat_attachment_text_extractor_test_');
      container = ProviderContainer();
    });

    tearDown(() async {
      container.dispose();
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('returns exact text file contents', () async {
      final file = File('${tempDir.path}/notes.txt');
      await file.writeAsString('line one\nline two');

      final result = await container
          .read(chatAttachmentTextExtractorProvider)
          .extractInlineText(_attachment(file, 'notes.txt', 'text/plain'));

      expect(result, 'line one\nline two');
    });

    test('extracts DOCX Unicode, entities, and paragraph breaks', () async {
      final file = File('${tempDir.path}/notes.docx');
      await file.writeAsBytes(
        _docxBytes('Čakovec &amp; Zagreb 😀', '東京 &lt;3'),
      );

      final result = await container
          .read(chatAttachmentTextExtractorProvider)
          .extractInlineText(
            _attachment(
              file,
              'notes.docx',
              'application/vnd.openxmlformats-officedocument'
                  '.wordprocessingml.document',
            ),
          );

      expect(result, 'Čakovec & Zagreb 😀\n東京 <3');
    });

    test(
      'throws for invalid DOCX content instead of hiding the failure',
      () async {
        final file = File('${tempDir.path}/broken.docx');
        await file.writeAsBytes(ZipEncoder().encode(Archive()));

        await expectLater(
          container
              .read(chatAttachmentTextExtractorProvider)
              .extractInlineText(
                _attachment(
                  file,
                  'broken.docx',
                  'application/vnd.openxmlformats-officedocument'
                      '.wordprocessingml.document',
                ),
              ),
          throwsA(isA<Exception>()),
        );
      },
    );

    test('throws for an empty DOCX document', () async {
      final file = File('${tempDir.path}/empty.docx');
      await file.writeAsBytes(_docxBytes('', ''));

      await expectLater(
        container
            .read(chatAttachmentTextExtractorProvider)
            .extractInlineText(
              _attachment(
                file,
                'empty.docx',
                'application/vnd.openxmlformats-officedocument'
                    '.wordprocessingml.document',
              ),
            ),
        throwsA(isA<DocxTextExtractionException>()),
      );
    });

    test('throws for malformed document XML', () async {
      final file = File('${tempDir.path}/malformed.docx');
      await file.writeAsBytes(_docxBytesFromXmlBytes('<w:document>'.codeUnits));

      await expectLater(
        container
            .read(chatAttachmentTextExtractorProvider)
            .extractInlineText(
              _attachment(
                file,
                'malformed.docx',
                'application/vnd.openxmlformats-officedocument'
                    '.wordprocessingml.document',
              ),
            ),
        throwsA(isA<DocxTextExtractionException>()),
      );
    });

    test('decodes declared UTF-16 XML', () async {
      final file = File('${tempDir.path}/utf16.docx');
      const xml =
          '<?xml version="1.0" encoding="UTF-16"?>'
          '<w:document xmlns:w="urn:test"><w:body>'
          '<w:p><w:r><w:t>Čakovec 東京 😀</w:t></w:r></w:p>'
          '</w:body></w:document>';
      final xmlBytes = <int>[0xfe, 0xff];
      for (final codeUnit in xml.codeUnits) {
        xmlBytes
          ..add(codeUnit >> 8)
          ..add(codeUnit & 0xff);
      }
      await file.writeAsBytes(_docxBytesFromXmlBytes(xmlBytes));

      final result = await container
          .read(chatAttachmentTextExtractorProvider)
          .extractInlineText(
            _attachment(
              file,
              'utf16.docx',
              'application/vnd.openxmlformats-officedocument'
                  '.wordprocessingml.document',
            ),
          );

      expect(result, 'Čakovec 東京 😀');
    });

    test('reports ZIP expansion limits before extracting XML', () async {
      final file = File('${tempDir.path}/expanded.docx');
      await file.writeAsBytes(_docxBytes('more than ten bytes', 'second'));

      final result = await DocxTextExtractor.extract(
        file.path,
        limits: const DocxExtractionLimits(maxExpandedBytes: 10),
      );

      expect(result, isA<DocxTextExtractionFailed>());
      expect(
        (result as DocxTextExtractionFailed).reason,
        DocxTextExtractionFailure.expansionTooLarge,
      );
    });

    test('uses inflated size when the ZIP directory lies about size', () async {
      final file = File('${tempDir.path}/forged-size.docx');
      final bytes = _docxBytes('A' * 2048, 'second');
      await file.writeAsBytes(_withCentralDirectorySize(bytes, 1));

      final result = await DocxTextExtractor.extract(
        file.path,
        limits: const DocxExtractionLimits(maxExpandedBytes: 256),
      );

      expect(result, isA<DocxTextExtractionFailed>());
      expect(
        (result as DocxTextExtractionFailed).reason,
        DocxTextExtractionFailure.expansionTooLarge,
      );
    });

    test(
      'rejects a ZIP directory size that differs from inflated data',
      () async {
        final file = File('${tempDir.path}/size-mismatch.docx');
        final bytes = _docxBytes('small document', 'second');
        await file.writeAsBytes(_withCentralDirectorySize(bytes, 1));

        final result = await DocxTextExtractor.extract(file.path);

        expect(result, isA<DocxTextExtractionFailed>());
        expect(
          (result as DocxTextExtractionFailed).reason,
          DocxTextExtractionFailure.malformedPackage,
        );
      },
    );

    test('reports malformed compressed data as a typed failure', () async {
      final file = File('${tempDir.path}/malformed-compression.docx');
      await file.writeAsBytes(
        _withMalformedCompressedData(_docxBytes('valid text', 'second')),
      );

      final result = await DocxTextExtractor.extract(file.path);

      expect(result, isA<DocxTextExtractionFailed>());
      expect(
        (result as DocxTextExtractionFailed).reason,
        DocxTextExtractionFailure.malformedPackage,
      );
    });

    test('rejects inflated data with a false ZIP checksum', () async {
      final file = File('${tempDir.path}/false-checksum.docx');
      await file.writeAsBytes(
        _withChecksum(_docxBytes('valid text', 'second'), 0),
      );

      final result = await DocxTextExtractor.extract(file.path);

      expect(result, isA<DocxTextExtractionFailed>());
      expect(
        (result as DocxTextExtractionFailed).reason,
        DocxTextExtractionFailure.malformedPackage,
      );
    });

    test('reports a package limit smaller than the first read chunk', () async {
      final file = File('${tempDir.path}/package-limit.docx');
      await file.writeAsBytes(_docxBytes('valid text', 'second'));

      final result = await DocxTextExtractor.extract(
        file.path,
        limits: const DocxExtractionLimits(maxPackageBytes: 8),
      );

      expect(result, isA<DocxTextExtractionFailed>());
      expect(
        (result as DocxTextExtractionFailed).reason,
        DocxTextExtractionFailure.packageTooLarge,
      );
    });

    test(
      'compressed DOCX yields the event loop before extraction finishes',
      () async {
        final bytes = _docxBytes('A' * 300000, 'second');
        expect(bytes.length, lessThan(256 * 1024));
        var yielded = false;
        Timer.run(() => yielded = true);
        final result = await DocxTextExtractor.extractBytes(bytes);
        expect(result, isA<DocxTextExtractionSuccess>());
        expect(yielded, isTrue);
      },
    );

    test('reports extracted text limits without truncating silently', () async {
      final file = File('${tempDir.path}/long.docx');
      await file.writeAsBytes(_docxBytes('long text', 'second'));

      final result = await DocxTextExtractor.extract(
        file.path,
        limits: const DocxExtractionLimits(maxExtractedCharacters: 4),
      );

      expect(result, isA<DocxTextExtractionFailed>());
      expect(
        (result as DocxTextExtractionFailed).reason,
        DocxTextExtractionFailure.extractedTextTooLarge,
      );
    });
  });
}

PickedAttachment _attachment(File file, String name, String mimeType) {
  return PickedAttachment(
    path: file.path,
    name: name,
    size: file.lengthSync(),
    mimeType: mimeType,
    type: AttachmentType.document,
  );
}

List<int> _docxBytes(String first, String second) {
  return _docxBytesFromXmlBytes(
    ArchiveFile.string(
      'document.xml',
      '<w:document xmlns:w="urn:test"><w:body>'
          '<w:p><w:r><w:t>$first</w:t></w:r></w:p>'
          '<w:p><w:r><w:t>$second</w:t></w:r></w:p>'
          '</w:body></w:document>',
    ).readBytes()!,
  );
}

List<int> _docxBytesFromXmlBytes(List<int> xmlBytes) {
  final archive = Archive()
    ..addFile(ArchiveFile.bytes('word/document.xml', xmlBytes));
  return ZipEncoder().encode(archive);
}

List<int> _withCentralDirectorySize(List<int> source, int size) {
  final bytes = List<int>.of(source);
  final header = _findSignature(bytes, const [0x50, 0x4b, 0x01, 0x02]);
  _writeUint32LittleEndian(bytes, header + 24, size);
  return bytes;
}

List<int> _withMalformedCompressedData(List<int> source) {
  final bytes = List<int>.of(source);
  final header = _findSignature(bytes, const [0x50, 0x4b, 0x03, 0x04]);
  final compressedSize = _readUint32LittleEndian(bytes, header + 18);
  final nameLength = _readUint16LittleEndian(bytes, header + 26);
  final extraLength = _readUint16LittleEndian(bytes, header + 28);
  final dataStart = header + 30 + nameLength + extraLength;
  for (var index = dataStart; index < dataStart + compressedSize; index++) {
    bytes[index] = 0xff;
  }
  return bytes;
}

List<int> _withChecksum(List<int> source, int checksum) {
  final bytes = List<int>.of(source);
  final localHeader = _findSignature(bytes, const [0x50, 0x4b, 0x03, 0x04]);
  final centralHeader = _findSignature(bytes, const [0x50, 0x4b, 0x01, 0x02]);
  _writeUint32LittleEndian(bytes, localHeader + 14, checksum);
  _writeUint32LittleEndian(bytes, centralHeader + 16, checksum);
  return bytes;
}

int _findSignature(List<int> bytes, List<int> signature) {
  for (var index = 0; index <= bytes.length - signature.length; index++) {
    var matches = true;
    for (var offset = 0; offset < signature.length; offset++) {
      if (bytes[index + offset] != signature[offset]) {
        matches = false;
        break;
      }
    }
    if (matches) return index;
  }
  throw StateError('ZIP signature was not found.');
}

void _writeUint32LittleEndian(List<int> bytes, int offset, int value) {
  for (var index = 0; index < 4; index++) {
    bytes[offset + index] = (value >> (index * 8)) & 0xff;
  }
}

int _readUint16LittleEndian(List<int> bytes, int offset) =>
    bytes[offset] | (bytes[offset + 1] << 8);

int _readUint32LittleEndian(List<int> bytes, int offset) =>
    bytes[offset] |
    (bytes[offset + 1] << 8) |
    (bytes[offset + 2] << 16) |
    (bytes[offset + 3] << 24);
