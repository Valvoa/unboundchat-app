// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../services/file/bounded_text_reader.dart';
import '../../../../services/file/docx_text_extractor.dart';
import '../../../../services/file/file_picker_service.dart'
    show FilePickerService, PickedAttachment;

final chatAttachmentTextExtractorProvider =
    Provider<ChatAttachmentTextExtractor>(ChatAttachmentTextExtractor.new);

class ChatAttachmentTextExtractor {
  ChatAttachmentTextExtractor(Ref ref);

  Future<String> extractInlineText(PickedAttachment attachment) async {
    final ext = attachment.name.split('.').last.toLowerCase();
    if (ext == 'docx') {
      final result = await DocxTextExtractor.extract(attachment.path);
      return switch (result) {
        DocxTextExtractionSuccess(:final text) => text,
        DocxTextExtractionFailed() => throw DocxTextExtractionException(result),
      };
    }
    return readBoundedTextFile(
      File(attachment.path),
      maxBytes: FilePickerService.maxDocumentSize,
      maxCharacters: docxMaxExtractedCharacters,
    );
  }
}
