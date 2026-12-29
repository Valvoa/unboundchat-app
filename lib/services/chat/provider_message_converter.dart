// SPDX-License-Identifier: MIT
import '../api/openai_service.dart';
import '../api/openrouter_service.dart';

/// Rich message content cannot be represented by the selected provider.
final class ProviderMessageConversionException implements Exception {
  const ProviderMessageConversionException(this.reason);

  final String reason;

  @override
  String toString() => 'Provider message conversion failed: $reason';
}

/// Converts the app's canonical message model without discarding rich parts.
class ProviderMessageConverter {
  const ProviderMessageConverter._();

  static List<OpenAIChatMessage> toOpenAI(List<ChatMessage> messages) {
    return messages.map(_toOpenAI).toList(growable: false);
  }

  static OpenAIChatMessage _toOpenAI(ChatMessage message) {
    if (message.files.isNotEmpty || message.audioFiles.isNotEmpty) {
      throw const ProviderMessageConversionException(
        'openai_direct_unsupported_attachment',
      );
    }

    final dynamic content;
    if (message.images.isEmpty) {
      content = message.content;
    } else {
      content = <Map<String, dynamic>>[
        if (message.content.isNotEmpty)
          {'type': 'text', 'text': message.content},
        for (final image in message.images)
          {
            'type': 'image_url',
            'image_url': {'url': image.dataUrl},
          },
      ];
    }
    return OpenAIChatMessage(
      role: message.role,
      sourceData: message.sourceData,
      content: content,
      toolCalls: message.toolCalls,
      toolCallId: message.toolCallId,
    );
  }

  static List<Map<String, dynamic>> toSelfHosted(List<ChatMessage> messages) {
    for (final message in messages) {
      if (message.files.isNotEmpty || message.audioFiles.isNotEmpty) {
        throw const ProviderMessageConversionException(
          'self_hosted_unsupported_attachment',
        );
      }
    }
    return messages.map((message) => message.toJson()).toList(growable: false);
  }
}
