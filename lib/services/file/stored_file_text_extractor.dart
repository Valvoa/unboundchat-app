// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:path/path.dart' as p;

import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'bounded_text_reader.dart';
import 'docx_text_extractor.dart';
import 'file_picker_service.dart';

const storedFileExtractionStatusMetadataKey = 'extractionStatus';

enum StoredFileExtractionStatus { extracted, empty, unsupported, failed }

/// Returns extracted file text and a status distinguishing empty and failed reads.
class StoredFileExtractionResult {
  const StoredFileExtractionResult({required this.text, required this.status});

  factory StoredFileExtractionResult.fromText(String text) {
    return StoredFileExtractionResult(
      text: text,
      status: text.trim().isEmpty
          ? StoredFileExtractionStatus.empty
          : StoredFileExtractionStatus.extracted,
    );
  }

  final String? text;
  final StoredFileExtractionStatus status;
}

/// Extracts text from supported stored-file formats without changing the source.
class StoredFileTextExtractor {
  const StoredFileTextExtractor();

  Future<StoredFileExtractionResult> extractText(
    String path, {
    String? resolvedMime,
  }) async {
    final ext = p.extension(path).replaceFirst('.', '').toLowerCase();
    if (ext == 'docx') {
      final result = await DocxTextExtractor.extract(path);
      return switch (result) {
        DocxTextExtractionSuccess(:final text) =>
          StoredFileExtractionResult.fromText(text),
        DocxTextExtractionFailed() => const StoredFileExtractionResult(
          text: null,
          status: StoredFileExtractionStatus.failed,
        ),
      };
    }
    if (_isUtf8TextExtension(ext) ||
        (resolvedMime != null && resolvedMime.startsWith('text/'))) {
      try {
        final text = await readBoundedTextFile(
          File(path),
          maxBytes: FilePickerService.maxProjectFileSize,
          maxCharacters: docxMaxExtractedCharacters,
        );
        return StoredFileExtractionResult.fromText(text);
      } on BoundedTextReadException catch (error) {
        AppLogger.instance.event(
          LogEvents.storageFileValidationBlocked,
          fields: {'reason': LogValue.token(error.failure.name)},
        );
        return const StoredFileExtractionResult(
          text: null,
          status: StoredFileExtractionStatus.failed,
        );
      } catch (_) {
        try {
          final text = await readBoundedTextFile(
            File(path),
            maxBytes: FilePickerService.maxProjectFileSize,
            maxCharacters: docxMaxExtractedCharacters,
            allowMalformed: true,
          );
          return StoredFileExtractionResult.fromText(text);
        } on BoundedTextReadException catch (error) {
          AppLogger.instance.event(
            LogEvents.storageFileValidationBlocked,
            fields: {'reason': LogValue.token(error.failure.name)},
          );
          return const StoredFileExtractionResult(
            text: null,
            status: StoredFileExtractionStatus.failed,
          );
        } catch (_) {
          return const StoredFileExtractionResult(
            text: null,
            status: StoredFileExtractionStatus.failed,
          );
        }
      }
    }
    return const StoredFileExtractionResult(
      text: null,
      status: StoredFileExtractionStatus.unsupported,
    );
  }

  bool _isUtf8TextExtension(String ext) {
    const textExts = {
      'txt',
      'md',
      'csv',
      'json',
      'xml',
      'yaml',
      'yml',
      'toml',
      'ini',
      'html',
      'htm',
      'css',
      'js',
      'ts',
      'dart',
      'py',
      'sql',
      'log',
      'cfg',
      'conf',
      'properties',
      'env',
      'graphql',
      'gql',
      'proto',
    };
    return textExts.contains(ext);
  }
}
