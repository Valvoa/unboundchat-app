// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:xml/xml_events.dart';

import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

const docxMaxPackageBytes = 25 * 1024 * 1024;
const docxMaxExpandedBytes = 100 * 1024 * 1024;
const docxMaxArchiveEntries = 4096;
const docxMaxExtractedCharacters = 400000;

/// Resource limits enforced while reading, expanding, and extracting a DOCX.
final class DocxExtractionLimits {
  const DocxExtractionLimits({
    this.maxPackageBytes = docxMaxPackageBytes,
    this.maxExpandedBytes = docxMaxExpandedBytes,
    this.maxArchiveEntries = docxMaxArchiveEntries,
    this.maxExtractedCharacters = docxMaxExtractedCharacters,
  });

  final int maxPackageBytes;
  final int maxExpandedBytes;
  final int maxArchiveEntries;
  final int maxExtractedCharacters;
}

enum DocxTextExtractionFailure {
  packageTooLarge,
  tooManyEntries,
  expansionTooLarge,
  documentXmlMissing,
  unsupportedEncoding,
  malformedPackage,
  malformedXml,
  extractedTextTooLarge,
  emptyText,
  fileRead,
}

/// A complete text extraction or an explicit failure with no partial success.
sealed class DocxTextExtractionResult {
  const DocxTextExtractionResult();
}

/// Successfully decoded plain text from the document XML.
final class DocxTextExtractionSuccess extends DocxTextExtractionResult {
  const DocxTextExtractionSuccess(this.text);

  final String text;
}

/// A classified extraction failure suitable for a visible caller error.
final class DocxTextExtractionFailed extends DocxTextExtractionResult {
  const DocxTextExtractionFailed(this.reason, {this.cause});

  final DocxTextExtractionFailure reason;
  final Object? cause;
}

/// Adapts a classified DOCX failure to callers that require text or an error.
final class DocxTextExtractionException implements Exception {
  const DocxTextExtractionException(this.failure);

  final DocxTextExtractionFailed failure;

  @override
  String toString() => 'DOCX text extraction failed: ${failure.reason.name}';
}

/// Extracts bounded, decoded plain text from the main XML part of a DOCX.
class DocxTextExtractor {
  DocxTextExtractor._();

  static Future<DocxTextExtractionResult> extract(
    String filePath, {
    DocxExtractionLimits limits = const DocxExtractionLimits(),
  }) async {
    late final Uint8List bytes;
    try {
      final builder = BytesBuilder(copy: false);
      if (limits.maxPackageBytes < 0) {
        return _reportFailure(
          const DocxTextExtractionFailed(
            DocxTextExtractionFailure.packageTooLarge,
          ),
        );
      }
      await for (final chunk in File(
        filePath,
      ).openRead(0, limits.maxPackageBytes + 1)) {
        if (builder.length + chunk.length > limits.maxPackageBytes) {
          return _reportFailure(
            const DocxTextExtractionFailed(
              DocxTextExtractionFailure.packageTooLarge,
            ),
          );
        }
        builder.add(chunk);
      }
      bytes = builder.takeBytes();
      // log-hygiene: ignore reported by _reportFailure below
    } catch (error) {
      return _reportFailure(
        DocxTextExtractionFailed(
          DocxTextExtractionFailure.fileRead,
          cause: error,
        ),
      );
    }

    return extractBytes(bytes, limits: limits);
  }

  static Future<DocxTextExtractionResult> extractBytes(
    List<int> source, {
    DocxExtractionLimits limits = const DocxExtractionLimits(),
  }) async {
    if (source.length > limits.maxPackageBytes) {
      return _reportFailure(
        const DocxTextExtractionFailed(
          DocxTextExtractionFailure.packageTooLarge,
        ),
      );
    }
    final bytes = source is Uint8List ? source : Uint8List.fromList(source);
    // Compressed size does not predict inflation or XML parsing work.
    final result = await Isolate.run(() => _extractDocxBytes(bytes, limits));
    if (result case DocxTextExtractionSuccess(:final text)) {
      AppLogger.instance.event(
        LogEvents.storageDocxExtractionTrace,
        fields: {'charCount': LogValue.count(text.length)},
      );
      return result;
    }
    return _reportFailure(result as DocxTextExtractionFailed);
  }

  static DocxTextExtractionFailed _reportFailure(
    DocxTextExtractionFailed failure,
  ) {
    final degraded =
        failure.reason == DocxTextExtractionFailure.emptyText ||
        failure.reason == DocxTextExtractionFailure.documentXmlMissing;
    AppLogger.instance.event(
      degraded
          ? LogEvents.storageDocxExtractionDegraded
          : LogEvents.storageDocxExtractionFailed,
      fields: {'reason': LogValue.token(failure.reason.name)},
    );
    return failure;
  }
}

DocxTextExtractionResult _extractDocxBytes(
  Uint8List bytes,
  DocxExtractionLimits limits,
) {
  if (bytes.length > limits.maxPackageBytes) {
    return const DocxTextExtractionFailed(
      DocxTextExtractionFailure.packageTooLarge,
    );
  }

  late final ZipDirectory directory;
  try {
    directory = ZipDirectory()..read(InputMemoryStream(bytes));
    // log-hygiene: ignore reported by DocxTextExtractor._reportFailure
  } catch (error) {
    return DocxTextExtractionFailed(
      DocxTextExtractionFailure.malformedPackage,
      cause: error,
    );
  }

  if (directory.filePosition < 0 ||
      directory.numberOfThisDisk != 0 ||
      directory.diskWithTheStartOfTheCentralDirectory != 0 ||
      directory.fileHeaders.length != directory.totalCentralDirectoryEntries) {
    return const DocxTextExtractionFailed(
      DocxTextExtractionFailure.malformedPackage,
    );
  }
  if (directory.fileHeaders.length > limits.maxArchiveEntries) {
    return const DocxTextExtractionFailed(
      DocxTextExtractionFailure.tooManyEntries,
    );
  }
  Uint8List? documentBytes;
  var expandedBytes = 0;
  for (final header in directory.fileHeaders) {
    final entry = header.file;
    if (entry == null ||
        entry.filename != header.filename ||
        entry.crc32 != header.crc32 ||
        header.generalPurposeBitFlag & 0x1 != 0) {
      return const DocxTextExtractionFailed(
        DocxTextExtractionFailure.malformedPackage,
      );
    }
    if (header.filename.endsWith('/') || header.filename.endsWith('\\')) {
      continue;
    }
    if (header.uncompressedSize < 0 ||
        header.uncompressedSize > limits.maxExpandedBytes) {
      return const DocxTextExtractionFailed(
        DocxTextExtractionFailure.expansionTooLarge,
      );
    }

    final output = _BoundedArchiveOutput(
      maxBytes: limits.maxExpandedBytes - expandedBytes,
      collectBytes: header.filename == 'word/document.xml',
    );
    try {
      if (!_decompressZipEntry(entry, header.compressionMethod, output)) {
        return const DocxTextExtractionFailed(
          DocxTextExtractionFailure.malformedPackage,
        );
      }
      // log-hygiene: ignore reported by DocxTextExtractor._reportFailure
    } on _ArchiveExpansionLimitExceeded {
      return const DocxTextExtractionFailed(
        DocxTextExtractionFailure.expansionTooLarge,
      );
      // log-hygiene: ignore reported by DocxTextExtractor._reportFailure
    } catch (error) {
      return DocxTextExtractionFailed(
        DocxTextExtractionFailure.malformedPackage,
        cause: error,
      );
    }
    expandedBytes += output.length;
    if (output.length != header.uncompressedSize ||
        output.crc32 != header.crc32) {
      return const DocxTextExtractionFailed(
        DocxTextExtractionFailure.malformedPackage,
      );
    }
    if (header.filename == 'word/document.xml') {
      if (documentBytes != null) {
        return const DocxTextExtractionFailed(
          DocxTextExtractionFailure.malformedPackage,
        );
      }
      documentBytes = output.takeBytes();
    }
  }

  if (documentBytes == null) {
    return const DocxTextExtractionFailed(
      DocxTextExtractionFailure.documentXmlMissing,
    );
  }

  late final String xml;
  try {
    xml = _decodeXml(documentBytes);
    // log-hygiene: ignore reported by DocxTextExtractor._reportFailure
  } on _UnsupportedXmlEncoding catch (error) {
    return DocxTextExtractionFailed(
      DocxTextExtractionFailure.unsupportedEncoding,
      cause: error,
    );
    // log-hygiene: ignore reported by DocxTextExtractor._reportFailure
  } on FormatException catch (error) {
    return DocxTextExtractionFailed(
      DocxTextExtractionFailure.malformedXml,
      cause: error,
    );
  }

  // Parse lazily so repetitive XML does not allocate a DOM proportional to
  // the entire expanded package before the extracted-text ceiling is checked.
  final output = StringBuffer();
  final paragraph = StringBuffer();
  var paragraphDepth = 0;
  var textDepth = 0;
  bool append(String value) {
    if (value.isEmpty) return true;
    if (output.length +
            paragraph.length +
            value.length +
            (output.isEmpty ? 0 : 1) >
        limits.maxExtractedCharacters) {
      return false;
    }
    paragraph.write(value);
    return true;
  }

  try {
    for (final event in parseEvents(
      xml,
      validateNesting: true,
      validateDocument: true,
    )) {
      if (event is XmlStartElementEvent) {
        if (event.localName == 'p' && !event.isSelfClosing) paragraphDepth++;
        if (paragraphDepth == 0) continue;
        if (event.localName == 't' && !event.isSelfClosing) textDepth++;
        final separator = switch (event.localName) {
          'tab' => '\t',
          'br' || 'cr' => '\n',
          _ => '',
        };
        if (!append(separator)) {
          return const DocxTextExtractionFailed(
            DocxTextExtractionFailure.extractedTextTooLarge,
          );
        }
      } else if (event is XmlEndElementEvent) {
        if (event.localName == 't' && textDepth > 0) textDepth--;
        if (event.localName == 'p' && paragraphDepth > 0) {
          paragraphDepth--;
          if (paragraphDepth == 0) {
            if (paragraph.toString().trim().isNotEmpty) {
              if (output.isNotEmpty) output.write('\n');
              output.write(paragraph);
            }
            paragraph.clear();
          }
        }
      } else if (textDepth > 0 &&
          (event is XmlTextEvent || event is XmlCDATAEvent)) {
        final value = event is XmlTextEvent
            ? event.value
            : (event as XmlCDATAEvent).value;
        if (!append(value)) {
          return const DocxTextExtractionFailed(
            DocxTextExtractionFailure.extractedTextTooLarge,
          );
        }
      }
    }
    // log-hygiene: ignore reported by DocxTextExtractor._reportFailure
  } catch (error) {
    return DocxTextExtractionFailed(
      DocxTextExtractionFailure.malformedXml,
      cause: error,
    );
  }
  final text = output.toString();
  if (text.trim().isEmpty) {
    return const DocxTextExtractionFailed(DocxTextExtractionFailure.emptyText);
  }
  return DocxTextExtractionSuccess(text);
}

bool _decompressZipEntry(
  ZipFile entry,
  int compressionMethod,
  OutputStream output,
) {
  final compressed = entry.getStream(decompress: false);
  final decoded = switch (compressionMethod) {
    ZipFile.zipCompressionStore => _copyStoredEntry(compressed, output),
    ZipFile.zipCompressionDeflate => _inflateEntry(compressed, output),
    ZipFile.zipCompressionBZip2 => BZip2Decoder().decodeStream(
      compressed,
      output,
      verify: true,
    ),
    _ => false,
  };
  return decoded && compressed.isEOS;
}

bool _copyStoredEntry(InputStream input, OutputStream output) {
  output.writeStream(input);
  return true;
}

bool _inflateEntry(InputStream input, OutputStream output) {
  Inflate.stream(input, output: output);
  return true;
}

String _decodeXml(List<int> source) {
  final bytes = Uint8List.fromList(source);
  if (bytes.length >= 2 && bytes[0] == 0xff && bytes[1] == 0xfe) {
    return _decodeUtf16(bytes.sublist(2), Endian.little);
  }
  if (bytes.length >= 2 && bytes[0] == 0xfe && bytes[1] == 0xff) {
    return _decodeUtf16(bytes.sublist(2), Endian.big);
  }
  if (bytes.length >= 4 &&
      bytes[0] == 0x00 &&
      bytes[1] == 0x3c &&
      bytes[2] == 0x00 &&
      bytes[3] == 0x3f) {
    return _decodeUtf16(bytes, Endian.big);
  }
  if (bytes.length >= 4 &&
      bytes[0] == 0x3c &&
      bytes[1] == 0x00 &&
      bytes[2] == 0x3f &&
      bytes[3] == 0x00) {
    return _decodeUtf16(bytes, Endian.little);
  }

  final decoded = utf8.decode(bytes);
  final declaration = RegExp(
    r'''^\s*<\?xml[^>]*encoding\s*=\s*["']([^"']+)["']''',
    caseSensitive: false,
  ).firstMatch(decoded);
  final encoding = declaration?.group(1)?.toLowerCase();
  if (encoding != null && encoding != 'utf-8' && encoding != 'utf8') {
    throw _UnsupportedXmlEncoding(encoding);
  }
  return decoded;
}

String _decodeUtf16(Uint8List bytes, Endian endian) {
  if (bytes.length.isOdd) {
    throw const FormatException('UTF-16 XML has an odd byte count.');
  }
  final data = ByteData.sublistView(bytes);
  final codeUnits = List<int>.generate(
    bytes.length ~/ 2,
    (index) => data.getUint16(index * 2, endian),
    growable: false,
  );
  return String.fromCharCodes(codeUnits);
}

final class _UnsupportedXmlEncoding implements Exception {
  const _UnsupportedXmlEncoding(this.encoding);

  final String encoding;
}

final class _ArchiveExpansionLimitExceeded implements Exception {
  const _ArchiveExpansionLimitExceeded();
}

final class _BoundedArchiveOutput extends OutputStream {
  static const _deflateWindowBytes = 32 * 1024;

  _BoundedArchiveOutput({required this.maxBytes, required bool collectBytes})
    : _builder = collectBytes ? BytesBuilder(copy: false) : null,
      super(byteOrder: ByteOrder.littleEndian);

  final int maxBytes;
  final BytesBuilder? _builder;
  Uint8List _collectionChunk = Uint8List(32 * 1024);
  int _collectionLength = 0;
  final Uint8List _window = Uint8List(_deflateWindowBytes);
  int _length = 0;
  int _crcState = 0xffffffff;
  int _windowLength = 0;
  int _windowWriteIndex = 0;

  @override
  int get length => _length;

  int get crc32 => _crcState ^ 0xffffffff;

  @override
  void clear() {
    _builder?.clear();
    _collectionLength = 0;
    _length = 0;
    _crcState = 0xffffffff;
    _windowLength = 0;
    _windowWriteIndex = 0;
  }

  @override
  void flush() {}

  @override
  void writeByte(int value) {
    _checkCanWrite(1);
    final byte = value & 0xff;
    if (_builder != null) {
      _collectionChunk[_collectionLength++] = byte;
      if (_collectionLength == _collectionChunk.length) {
        _builder.add(_collectionChunk);
        _collectionChunk = Uint8List(32 * 1024);
        _collectionLength = 0;
      }
    }
    _crcState = getCrc32Byte(_crcState, byte);
    _addToWindow(byte);
    _length++;
  }

  @override
  void writeBytes(List<int> bytes, {int? length}) {
    final byteCount = length ?? bytes.length;
    _checkCanWrite(byteCount);
    _flushCollectedBytes();
    if (byteCount == bytes.length) {
      _builder?.add(bytes);
    } else {
      _builder?.add(bytes.take(byteCount).toList(growable: false));
    }
    for (var index = 0; index < byteCount; index++) {
      final byte = bytes[index] & 0xff;
      _crcState = getCrc32Byte(_crcState, byte);
      _addToWindow(byte);
      _length++;
    }
  }

  @override
  void writeStream(InputStream stream) {
    while (!stream.isEOS) {
      final chunkLength = stream.length > 64 * 1024 ? 64 * 1024 : stream.length;
      if (chunkLength == 0) break;
      writeBytes(stream.readBytes(chunkLength).toUint8List());
    }
  }

  @override
  Uint8List getBytes() => takeBytes();

  Uint8List takeBytes() {
    _flushCollectedBytes();
    return _builder?.takeBytes() ?? Uint8List(0);
  }

  // BytesBuilder(copy: false).addByte allocates a separate list for each byte.
  // Collect the inflater's single-byte writes in fixed chunks instead.
  void _flushCollectedBytes() {
    if (_collectionLength == 0) return;
    _builder?.add(
      Uint8List.sublistView(_collectionChunk, 0, _collectionLength),
    );
    _collectionChunk = Uint8List(32 * 1024);
    _collectionLength = 0;
  }

  @override
  Uint8List subset(int start, [int? end]) {
    final absoluteStart = start < 0 ? _length + start : start;
    final absoluteEnd = end == null
        ? _length
        : end < 0
        ? _length + end
        : end;
    final oldestAvailable = _length - _windowLength;
    if (absoluteStart < oldestAvailable ||
        absoluteStart > absoluteEnd ||
        absoluteEnd > _length) {
      throw RangeError.range(
        absoluteStart,
        oldestAvailable,
        absoluteEnd,
        'start',
      );
    }
    final result = Uint8List(absoluteEnd - absoluteStart);
    final oldestIndex =
        (_windowWriteIndex - _windowLength) % _deflateWindowBytes;
    for (var index = 0; index < result.length; index++) {
      final windowOffset = absoluteStart - oldestAvailable + index;
      result[index] =
          _window[(oldestIndex + windowOffset) % _deflateWindowBytes];
    }
    return result;
  }

  void _checkCanWrite(int byteCount) {
    if (byteCount < 0 || byteCount > maxBytes - _length) {
      throw const _ArchiveExpansionLimitExceeded();
    }
  }

  void _addToWindow(int byte) {
    _window[_windowWriteIndex] = byte;
    _windowWriteIndex = (_windowWriteIndex + 1) % _deflateWindowBytes;
    if (_windowLength < _deflateWindowBytes) _windowLength++;
  }
}
