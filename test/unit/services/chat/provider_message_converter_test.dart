// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/chat/provider_message_converter.dart';

void main() {
  test(
    'flattened document provenance survives conversion without network metadata',
    () {
      const message = ChatMessage(
        role: 'user',
        content: 'synthetic text',
        sourceData: {AiTransferData.document},
      );
      final converted = ProviderMessageConverter.toOpenAI([message]).single;
      expect(converted.sourceData, {AiTransferData.document});
      expect(converted.toJson(), {'role': 'user', 'content': 'synthetic text'});
      expect(message.toJson(), {'role': 'user', 'content': 'synthetic text'});
    },
  );
  group('ProviderMessageConverter.toOpenAI', () {
    test('keeps mixed text and image parts', () {
      final converted = ProviderMessageConverter.toOpenAI(const [
        ChatMessage(
          role: 'user',
          content: 'describe this',
          images: [
            ImageAttachment(base64Data: 'aGVsbG8=', mimeType: 'image/png'),
          ],
        ),
      ]);

      expect(converted.single.toJson(), {
        'role': 'user',
        'content': [
          {'type': 'text', 'text': 'describe this'},
          {
            'type': 'image_url',
            'image_url': {'url': 'data:image/png;base64,aGVsbG8='},
          },
        ],
      });
    });

    test('keeps image-only input without inventing text', () {
      final converted = ProviderMessageConverter.toOpenAI(const [
        ChatMessage(
          role: 'user',
          content: '',
          images: [ImageAttachment(base64Data: 'AQI=', mimeType: 'image/jpeg')],
        ),
      ]);

      expect(converted.single.toJson()['content'], [
        {
          'type': 'image_url',
          'image_url': {'url': 'data:image/jpeg;base64,AQI='},
        },
      ]);
    });

    test('rejects binary files instead of silently dropping them', () {
      expect(
        () => ProviderMessageConverter.toOpenAI(const [
          ChatMessage(
            role: 'user',
            content: 'read this',
            files: [
              FileAttachment(
                base64Data: 'AQI=',
                mimeType: 'application/pdf',
                fileName: 'report.pdf',
              ),
            ],
          ),
        ]),
        throwsA(isA<ProviderMessageConversionException>()),
      );
    });

    test('preserves tool-call ordering metadata', () {
      final converted = ProviderMessageConverter.toOpenAI(const [
        ChatMessage(
          role: 'assistant',
          content: '',
          toolCalls: [
            {
              'id': 'call-1',
              'type': 'function',
              'function': {'name': 'lookup', 'arguments': '{}'},
            },
          ],
        ),
        ChatMessage(role: 'tool', content: 'result', toolCallId: 'call-1'),
      ]);

      expect(converted[0].toJson()['tool_calls'], isNotEmpty);
      expect(converted[1].toJson()['tool_call_id'], 'call-1');
    });
  });
}
