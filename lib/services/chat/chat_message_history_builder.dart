// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../../core/database/database.dart' show Attachment, Message;
import '../../core/database/tables.dart' as tables;
import '../../core/local_data/local_data_identity.dart';
import '../../core/local_data/local_data_partition_controller.dart';
import '../../features/chat/domain/voice_send_metadata.dart';
import '../../features/models/data/repositories/model_repository.dart';
import '../api/openrouter_service.dart';
import '../file/attachment_capabilities.dart';
import '../file/docx_text_extractor.dart';
import '../file/file_picker_service.dart'
    show AttachmentType, FilePickerService, PickedAttachment;

import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'chat_context_budget.dart';
import 'chat_history_attachment_cache.dart';

const chatHistoryMaxAttachmentBytes = FilePickerService.maxImageSize;

typedef ChatHistoryFileChunkReader =
    Stream<List<int>> Function(File file, int maxBytes);

enum ChatHistoryAttachmentFailure {
  missing,
  incompatible,
  tooLarge,
  unreadable,
  extractionFailed,
  contextTooLarge,
}

/// A historical attachment could not be safely included in a provider request.
final class ChatHistoryAttachmentException implements Exception {
  const ChatHistoryAttachmentException(
    this.reason,
    this.fileNames, {
    this.attachmentIds = const [],
  });

  final ChatHistoryAttachmentFailure reason;
  final List<String> fileNames;

  /// Row IDs for attachments that the user can explicitly recover or omit.
  final List<int> attachmentIds;

  @override
  String toString() =>
      'Chat history attachment failed: ${reason.name} (${fileNames.length})';
}

/// Rehydrates the attachment parts belonging to an already-selected context.
///
/// The caller chooses and trims message rows first. This class only reads files
/// for those rows, so old files outside the provider context cannot add I/O or
/// request cost.
class ChatMessageHistoryBuilder {
  ChatMessageHistoryBuilder({
    required this.loadAttachments,
    required this.currentIdentity,
    required this.isPartitionReady,
    this.maxAttachmentBytes = chatHistoryMaxAttachmentBytes,
    this.readFileChunks = _readFileChunks,
    this.cache,
  }) : assert(
         maxAttachmentBytes >= 0 &&
             maxAttachmentBytes <= chatHistoryMaxAttachmentBytes,
       );

  final Future<List<Attachment>> Function(int messageId) loadAttachments;
  final LocalDataIdentity Function() currentIdentity;
  final bool Function() isPartitionReady;
  final int maxAttachmentBytes;
  final ChatHistoryAttachmentCache? cache;
  final ChatHistoryFileChunkReader readFileChunks;

  /// Applies a token budget after materializing the selected history.
  ///
  /// Pass the request's [systemPrompt] and [tools] when they are available;
  /// dispatch also checks the complete request after later changes.
  /// This bounds request size, not peak heap, because files are already read.
  Future<List<ChatMessage>> build({
    required List<Message> messages,
    required UnifiedModel model,
    required LocalDataIdentity expectedIdentity,
    Set<int> skippedMessageIds = const {},
    Set<int> excludedAttachmentIds = const {},
    bool skipEmptyAssistants = false,
    Map<int, String> contentOverrides = const {},
    ChatMessage? systemPrompt,
    List<Map<String, dynamic>>? tools,
  }) async {
    _requireIdentity(expectedIdentity);
    final result = <ChatMessage>[];
    var loadedBytes = 0;
    var inlinedCharacters = 0;
    var cacheHits = 0;
    var cacheMisses = 0;
    var cachedBytes = 0;
    final maxInlineCharacters = _maxInlineCharacters(model);

    for (final message in messages) {
      if (skippedMessageIds.contains(message.id)) continue;
      final messageContent = contentOverrides[message.id] ?? message.content;
      if (messageContent == '[Voice message]') continue;
      // A caption sent with an untranscribed recording was never sent either.
      if (isUnsentVoiceMessage(message)) continue;
      if (skipEmptyAssistants &&
          message.role == tables.MessageRole.assistant &&
          message.content.isEmpty &&
          message.toolCalls == null) {
        continue;
      }

      if (message.role != tables.MessageRole.user) {
        result.add(_plainMessage(message, messageContent));
        continue;
      }

      _requireIdentity(expectedIdentity);
      final attachments = await loadAttachments(message.id);
      _requireIdentity(expectedIdentity);
      if (attachments.isEmpty) {
        result.add(_plainMessage(message, messageContent));
        continue;
      }

      final images = <ImageAttachment>[];
      final files = <FileAttachment>[];
      final inlineText = StringBuffer();
      for (final attachment in attachments) {
        if (excludedAttachmentIds.contains(attachment.id)) continue;
        // Voice files are local playback evidence. Once transcription replaced
        // the placeholder, the text is the durable provider input.
        if (attachment.type == tables.AttachmentType.audio) continue;

        final picked = _asPickedAttachment(attachment);
        if (!AttachmentCapabilities.isAttachmentCompatible(picked, model)) {
          throw ChatHistoryAttachmentException(
            ChatHistoryAttachmentFailure.incompatible,
            [attachment.fileName],
            attachmentIds: [attachment.id],
          );
        }

        final file = File(attachment.filePath);
        _requireIdentity(expectedIdentity);
        final exists = await file.exists();
        _requireIdentity(expectedIdentity);
        if (!exists) {
          throw ChatHistoryAttachmentException(
            ChatHistoryAttachmentFailure.missing,
            [attachment.fileName],
            attachmentIds: [attachment.id],
          );
        }

        late final int actualSize;
        try {
          actualSize = await file.length();
        } catch (error) {
          throw ChatHistoryAttachmentException(
            ChatHistoryAttachmentFailure.unreadable,
            [attachment.fileName],
            attachmentIds: [attachment.id],
          );
        }
        _requireIdentity(expectedIdentity);
        final individualLimit = attachment.type == tables.AttachmentType.image
            ? FilePickerService.maxImageSize
            : FilePickerService.maxDocumentSize;
        if (actualSize > individualLimit ||
            attachment.fileSize > individualLimit ||
            loadedBytes + actualSize > maxAttachmentBytes) {
          throw ChatHistoryAttachmentException(
            ChatHistoryAttachmentFailure.tooLarge,
            [attachment.fileName],
            attachmentIds: [attachment.id],
          );
        }
        loadedBytes += actualSize;
        final aggregateReadLimit =
            maxAttachmentBytes - (loadedBytes - actualSize);
        final readLimit = individualLimit < aggregateReadLimit
            ? individualLimit
            : aggregateReadLimit;

        final inline = AttachmentCapabilities.shouldInlineAsText(picked, model);
        ChatHistoryAttachmentKey? cacheKey;
        ChatHistoryAttachmentPayload? cached;
        if (cache != null) {
          late final DateTime modified;
          try {
            modified = await file.lastModified();
          } catch (error) {
            throw ChatHistoryAttachmentException(
              ChatHistoryAttachmentFailure.unreadable,
              [attachment.fileName],
              attachmentIds: [attachment.id],
            );
          }
          _requireIdentity(expectedIdentity);
          cacheKey = (
            identity: expectedIdentity,
            attachmentId: attachment.id,
            filePath: attachment.filePath,
            fileLength: actualSize,
            mtimeMillis: modified.millisecondsSinceEpoch,
          );
          cached = inline && attachment.type != tables.AttachmentType.image
              ? cache!.lookup<ChatHistoryTextAttachment>(cacheKey)
              : cache!.lookup<ChatHistoryEncodedAttachment>(cacheKey);
          _requireIdentity(expectedIdentity);
          if (cached == null) {
            cacheMisses++;
          } else {
            // The same bytes must pass this request's limits, even if another
            // builder admitted them under a larger aggregate budget.
            final cachedReadLimit =
                inline &&
                    _extensionOf(attachment.fileName) == 'docx' &&
                    docxMaxPackageBytes < readLimit
                ? docxMaxPackageBytes
                : readLimit;
            if (cached.byteLength > cachedReadLimit) {
              throw ChatHistoryAttachmentException(
                ChatHistoryAttachmentFailure.tooLarge,
                [attachment.fileName],
                attachmentIds: [attachment.id],
              );
            }
            cacheHits++;
            cachedBytes += cached.byteLength;
          }
        }

        if (attachment.type == tables.AttachmentType.image) {
          final payload = cached is ChatHistoryEncodedAttachment
              ? cached
              : await _encodeAttachment(
                  file,
                  expectedIdentity,
                  attachment,
                  readLimit,
                );
          _requireIdentity(expectedIdentity);
          if (cacheKey != null && cached == null) {
            cache!.store(cacheKey, payload);
          }
          loadedBytes += payload.byteLength - actualSize;
          images.add(
            ImageAttachment(
              base64Data: payload.base64Data,
              mimeType: payload.mimeType,
            ),
          );
          continue;
        }

        if (AttachmentCapabilities.shouldInlineAsText(picked, model)) {
          final extracted = cached is ChatHistoryTextAttachment
              ? (text: cached.text, byteLength: cached.byteLength)
              : await _extractText(
                  picked,
                  expectedIdentity,
                  attachment.fileName,
                  attachment.id,
                  readLimit,
                );
          _requireIdentity(expectedIdentity);
          if (cacheKey != null && cached == null) {
            cache!.store(
              cacheKey,
              ChatHistoryTextAttachment(
                text: extracted.text,
                byteLength: extracted.byteLength,
              ),
            );
          }
          loadedBytes += extracted.byteLength - actualSize;
          final text = extracted.text;
          inlinedCharacters += text.length;
          if (inlinedCharacters > maxInlineCharacters) {
            throw ChatHistoryAttachmentException(
              ChatHistoryAttachmentFailure.contextTooLarge,
              [attachment.fileName],
              attachmentIds: [attachment.id],
            );
          }
          inlineText
            ..write('\n\n--- ${attachment.fileName} ---\n')
            ..write(text)
            ..write('\n--- end ${attachment.fileName} ---\n');
        } else {
          final payload = cached is ChatHistoryEncodedAttachment
              ? cached
              : await _encodeAttachment(
                  file,
                  expectedIdentity,
                  attachment,
                  readLimit,
                );
          _requireIdentity(expectedIdentity);
          if (cacheKey != null && cached == null) {
            cache!.store(cacheKey, payload);
          }
          loadedBytes += payload.byteLength - actualSize;
          files.add(
            FileAttachment(
              base64Data: payload.base64Data,
              mimeType: payload.mimeType,
              fileName: attachment.fileName,
            ),
          );
        }
      }

      result.add(
        ChatMessage(
          role: message.role.name,
          content: '$messageContent$inlineText',
          sourceData: {if (inlineText.isNotEmpty) AiTransferData.document},
          images: images,
          files: files,
        ),
      );
    }
    final budgetTokens =
        chatContextTokenBudget(model) -
        (systemPrompt == null ? 0 : chatContextEstimateTokens(systemPrompt));
    final outcome = applyChatContextTokenBudget(
      result,
      budgetTokens: budgetTokens,
      model: model,
      tools: tools,
    );
    if (!outcome.fits) {
      throw ChatHistoryAttachmentException(
        ChatHistoryAttachmentFailure.contextTooLarge,
        [
          for (final message in outcome.messages)
            for (final file in message.files) file.fileName,
        ],
      );
    }
    if (outcome.droppedMessages > 0) {
      AppLogger.instance.event(
        LogEvents.chatContextTrimObserved,
        fields: {
          'droppedMessages': LogValue.count(outcome.droppedMessages),
          'estimatedTokensFreed': LogValue.count(outcome.estimatedTokensFreed),
          'budgetTokens': LogValue.count(budgetTokens),
        },
      );
    }
    _requireIdentity(expectedIdentity);
    if (cacheHits + cacheMisses > 0) {
      AppLogger.instance.event(
        LogEvents.chatMessageHistoryRebuildObserved,
        fields: {
          'cacheHits': LogValue.count(cacheHits),
          'cacheMisses': LogValue.count(cacheMisses),
          'cachedBytes': LogValue.count(cachedBytes),
        },
      );
    }
    return outcome.messages;
  }

  Future<ChatHistoryEncodedAttachment> _encodeAttachment(
    File file,
    LocalDataIdentity expectedIdentity,
    Attachment attachment,
    int readLimit,
  ) async {
    final bytes = await _readBytes(
      file,
      expectedIdentity,
      attachment.fileName,
      attachment.id,
      readLimit,
    );
    return ChatHistoryEncodedAttachment(
      base64Data: base64Encode(bytes),
      mimeType: attachment.mimeType ?? 'application/octet-stream',
      byteLength: bytes.length,
    );
  }

  ChatMessage _plainMessage(Message message, String content) {
    if (message.role == tables.MessageRole.tool) {
      return ChatMessage(
        role: 'tool',
        content: content,
        toolCallId: message.toolCallId,
      );
    }
    if (message.role == tables.MessageRole.assistant &&
        message.toolCalls != null) {
      return ChatMessage(
        role: 'assistant',
        content: content,
        toolCalls: ChatMessage.parseToolCallsJson(message.toolCalls),
      );
    }
    return ChatMessage(role: message.role.name, content: content);
  }

  PickedAttachment _asPickedAttachment(Attachment attachment) {
    return PickedAttachment(
      path: attachment.filePath,
      name: attachment.fileName,
      size: attachment.fileSize,
      mimeType: attachment.mimeType ?? 'application/octet-stream',
      type: attachment.type == tables.AttachmentType.image
          ? AttachmentType.image
          : AttachmentType.document,
    );
  }

  Future<Uint8List> _readBytes(
    File file,
    LocalDataIdentity expectedIdentity,
    String fileName,
    int attachmentId,
    int maxBytes,
  ) async {
    try {
      final builder = BytesBuilder(copy: false);
      await for (final chunk in readFileChunks(file, maxBytes)) {
        _requireIdentity(expectedIdentity);
        if (builder.length + chunk.length > maxBytes) {
          throw ChatHistoryAttachmentException(
            ChatHistoryAttachmentFailure.tooLarge,
            [fileName],
            attachmentIds: [attachmentId],
          );
        }
        builder.add(chunk);
      }
      _requireIdentity(expectedIdentity);
      return builder.takeBytes();
    } on LocalDataWorkAdmissionException {
      rethrow;
    } on ChatHistoryAttachmentException {
      rethrow;
    } catch (error) {
      throw ChatHistoryAttachmentException(
        ChatHistoryAttachmentFailure.unreadable,
        [fileName],
        attachmentIds: [attachmentId],
      );
    }
  }

  Future<({String text, int byteLength})> _extractText(
    PickedAttachment attachment,
    LocalDataIdentity expectedIdentity,
    String fileName,
    int attachmentId,
    int maxBytes,
  ) async {
    try {
      final String text;
      late final Uint8List bytes;
      if (_extensionOf(attachment.name) == 'docx') {
        final readLimit = maxBytes < docxMaxPackageBytes
            ? maxBytes
            : docxMaxPackageBytes;
        bytes = await _readBytes(
          File(attachment.path),
          expectedIdentity,
          fileName,
          attachmentId,
          readLimit,
        );
        final extracted = await DocxTextExtractor.extractBytes(bytes);
        text = switch (extracted) {
          DocxTextExtractionSuccess(:final text) => text,
          DocxTextExtractionFailed() => throw DocxTextExtractionException(
            extracted,
          ),
        };
      } else {
        bytes = await _readBytes(
          File(attachment.path),
          expectedIdentity,
          fileName,
          attachmentId,
          maxBytes,
        );
        text = utf8.decode(bytes);
      }
      _requireIdentity(expectedIdentity);
      return (text: text, byteLength: bytes.length);
    } on LocalDataWorkAdmissionException {
      rethrow;
    } on ChatHistoryAttachmentException {
      rethrow;
    } catch (error) {
      throw ChatHistoryAttachmentException(
        ChatHistoryAttachmentFailure.extractionFailed,
        [fileName],
        attachmentIds: [attachmentId],
      );
    }
  }

  int _maxInlineCharacters(UnifiedModel model) {
    final contextTokens = model.contextLength ?? 128000;
    return (contextTokens * 3).clamp(12000, docxMaxExtractedCharacters).toInt();
  }

  String _extensionOf(String fileName) {
    final dot = fileName.lastIndexOf('.');
    if (dot < 0 || dot == fileName.length - 1) return '';
    return fileName.substring(dot + 1).toLowerCase();
  }

  void _requireIdentity(LocalDataIdentity expectedIdentity) {
    if (currentIdentity() != expectedIdentity || !isPartitionReady()) {
      throw const LocalDataWorkAdmissionException();
    }
  }
}

Stream<List<int>> _readFileChunks(File file, int maxBytes) =>
    file.openRead(0, maxBytes + 1);
