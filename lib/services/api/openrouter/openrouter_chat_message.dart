// SPDX-License-Identifier: MIT
part of 'openrouter_client.dart';

/// Represents an image attachment in a chat message
class ImageAttachment {
  final String base64Data;
  final String mimeType;

  const ImageAttachment({required this.base64Data, required this.mimeType});

  String get dataUrl => 'data:$mimeType;base64,$base64Data';
}

/// Represents a file attachment (PDF, documents) in a chat message
class FileAttachment {
  final String base64Data;
  final String mimeType;
  final String fileName;

  const FileAttachment({
    required this.base64Data,
    required this.mimeType,
    required this.fileName,
  });

  String get dataUrl => 'data:$mimeType;base64,$base64Data';

  bool get isPdf => mimeType == 'application/pdf';
}

/// Represents an audio attachment in a chat message (for voice input)
class AudioAttachment {
  final String base64Data;
  final String format; // 'wav', 'mp3', 'aac', etc.

  const AudioAttachment({required this.base64Data, required this.format});
}

/// Chat message for API requests
class ChatMessage {
  final String role; // 'user', 'assistant', 'system', 'tool'
  final String content;

  /// Categories retained when attachments are flattened into ordinary text.
  final Set<AiTransferData> sourceData;

  /// Safely parse a JSON-encoded tool calls string into a typed list.
  ///
  /// Returns an empty list if [json] is null, empty, or malformed.
  /// Used across chat_screen, chat_streaming_service, etc.
  static List<Map<String, dynamic>> parseToolCallsJson(String? json) {
    if (json == null || json.isEmpty) return const [];
    try {
      return (jsonDecode(json) as List).cast<Map<String, dynamic>>();
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.apiProviderDegraded,
        fields: _openRouterFields(
          operation: 'tool_call_parse',
          phase: 'empty_fallback',
        ),
        error: e,
      );
      return const [];
    }
  }

  final List<ImageAttachment> images;
  final List<FileAttachment> files;
  final List<AudioAttachment> audioFiles;
  final List<Map<String, dynamic>>?
  toolCalls; // For assistant messages with tool calls
  final String? toolCallId; // For tool result messages
  /// Provider-owned reasoning data replayed only by v2 request builders.
  final Map<String, Object?>? providerReplay;

  const ChatMessage({
    required this.role,
    required this.content,
    this.sourceData = const {},
    this.images = const [],
    this.files = const [],
    this.audioFiles = const [],
    this.toolCalls,
    this.toolCallId,
    this.providerReplay,
  });

  Map<String, dynamic> toJson() {
    // Keep tool-produced images in the same tool-result envelope. Promoting
    // them to a synthetic user message would grant untrusted tool content the
    // authority of a new user instruction and break tool-call provenance.
    if (role == 'tool') {
      if (images.isEmpty) {
        return {'role': 'tool', 'content': content, 'tool_call_id': toolCallId};
      }
      final contentParts = <Map<String, dynamic>>[
        if (content.isNotEmpty) {'type': 'text', 'text': content},
        for (final image in images)
          {
            'type': 'image_url',
            'image_url': {'url': image.dataUrl},
          },
      ];
      return {
        'role': 'tool',
        'content': contentParts,
        'tool_call_id': toolCallId,
      };
    }

    // Assistant messages with tool calls
    if (toolCalls != null && toolCalls!.isNotEmpty) {
      final result = <String, dynamic>{'role': role, 'tool_calls': toolCalls};
      // Content can be null/empty for tool-calling assistant messages
      if (content.isNotEmpty) {
        result['content'] = content;
      }
      return result;
    }

    // If no attachments, use simple text content format
    if (images.isEmpty && files.isEmpty && audioFiles.isEmpty) {
      return {'role': role, 'content': content};
    }

    // For messages with attachments, use multi-part content format
    final contentParts = <Map<String, dynamic>>[];

    // Add text content first
    if (content.isNotEmpty) {
      contentParts.add({'type': 'text', 'text': content});
    } else if (audioFiles.isNotEmpty) {
      // For audio-only messages without text, add guidance for the model
      // This helps models understand the audio and extract search topics if needed
      contentParts.add({
        'type': 'text',
        'text':
            'Listen to the attached audio message and respond to what '
            'the user said. If web search is enabled, determine the search '
            'topic from the audio content.',
      });
    }

    // Add image parts
    for (final image in images) {
      contentParts.add({
        'type': 'image_url',
        'image_url': {'url': image.dataUrl},
      });
    }

    // Add file parts (PDFs, documents)
    for (final file in files) {
      // Use file/document format for supported models (Claude, etc.)
      contentParts.add({
        'type': 'file',
        'file': {'filename': file.fileName, 'file_data': file.dataUrl},
      });
    }

    // Add audio parts (voice messages)
    for (final audio in audioFiles) {
      AppLogger.instance.event(
        LogEvents.apiMessageSerializeObserved,
        fields: _openRouterFields(
          phase: 'audio_added',
          extra: {
            'audioFormat': LogValue.token(audio.format),
            'encodedLength': LogValue.count(audio.base64Data.length),
          },
        ),
      );
      contentParts.add({
        'type': 'input_audio',
        'input_audio': {'data': audio.base64Data, 'format': audio.format},
      });
    }

    AppLogger.instance.event(
      LogEvents.apiMessageSerializeTrace,
      fields: _openRouterFields(
        extra: {
          'role': LogValue.token(role),
          'partCount': LogValue.count(contentParts.length),
        },
      ),
    );
    return {'role': role, 'content': contentParts};
  }
}
