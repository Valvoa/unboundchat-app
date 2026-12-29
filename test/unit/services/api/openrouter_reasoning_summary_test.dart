// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_response_decoder.dart';

Map<String, dynamic> _delta(Map<String, dynamic> delta) => {
  'choices': [
    {'delta': delta, 'finish_reason': null},
  ],
};

void main() {
  group('OpenRouter reasoning_details text', () {
    test('a streamed reasoning.summary item is visible reasoning', () {
      // OpenAI models (GPT-6.1 Sol) reach OpenRouter through the Responses
      // API, whose only readable reasoning is a summary. When the delta
      // carries it only in reasoning_details, it must still be shown.
      final chunk = OpenRouterResponseDecoder(captureProviderReplay: true)
          .decode(
            _delta({
              'reasoning_details': [
                {
                  'type': 'reasoning.summary',
                  'summary': '**Drafting a story**\n\nI need to plan.',
                  'format': 'openai-responses-v1',
                  'index': 0,
                },
              ],
            }),
          );

      expect(chunk?.reasoning, '**Drafting a story**\n\nI need to plan.');
    });

    test('encrypted items stay hidden while summaries and text show', () {
      final chunk = OpenRouterResponseDecoder().decode(
        _delta({
          'reasoning_details': [
            {'type': 'reasoning.encrypted', 'data': 'b3BhcXVl', 'index': 0},
            {'type': 'reasoning.summary', 'summary': 'Plan. ', 'index': 1},
            {'type': 'reasoning.text', 'text': 'Step one.', 'index': 2},
          ],
        }),
      );

      expect(chunk?.reasoning, 'Plan. Step one.');
    });

    test('an encrypted-only delta falls back to the reasoning string', () {
      final chunk = OpenRouterResponseDecoder().decode(
        _delta({
          'reasoning': 'Checking the forecast.',
          'reasoning_details': [
            {'type': 'reasoning.encrypted', 'data': 'b3BhcXVl'},
          ],
        }),
      );

      expect(chunk?.reasoning, 'Checking the forecast.');
    });

    test(
      'a summary sent alongside the same reasoning string is not doubled',
      () {
        final chunk = OpenRouterResponseDecoder().decode(
          _delta({
            'reasoning': 'Comparing routes.',
            'reasoning_details': [
              {'type': 'reasoning.summary', 'summary': 'Comparing routes.'},
            ],
          }),
        );

        expect(chunk?.reasoning, 'Comparing routes.');
      },
    );

    test('a whole response reads message.reasoning_details summaries', () {
      final chunk = OpenRouterResponseDecoder().decode({
        'choices': [
          {
            'message': {
              'role': 'assistant',
              'content': 'Done.',
              'reasoning_details': [
                {
                  'type': 'reasoning.summary',
                  'summary': [
                    {'type': 'summary_text', 'text': 'Weighed two options.'},
                  ],
                },
              ],
            },
            'finish_reason': 'stop',
          },
        ],
      });

      expect(chunk?.reasoning, 'Weighed two options.');
    });

    test('openRouterReasoningDetailText reads each documented type', () {
      expect(
        openRouterReasoningDetailText({
          'type': 'reasoning.text',
          'text': 'raw',
        }),
        'raw',
      );
      expect(
        openRouterReasoningDetailText({
          'type': 'reasoning.summary',
          'summary': 'short',
        }),
        'short',
      );
      expect(
        openRouterReasoningDetailText({
          'type': 'reasoning.encrypted',
          'data': 'opaque',
          'text': '[REDACTED]',
        }),
        isEmpty,
      );
      expect(openRouterReasoningDetailText('not a map'), isEmpty);
    });
  });
}
