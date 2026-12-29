// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ai_safety_policy.dart';
import 'package:unboundchat/services/api/openai_service.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/chat/provider_message_converter.dart';

final class _CapturingOpenAIAdapter implements HttpClientAdapter {
  final List<Map<String, dynamic>> requests = [];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(Map<String, dynamic>.from(options.data as Map));
    return ResponseBody(
      Stream.value(Uint8List.fromList(utf8.encode('data: [DONE]\n\n'))),
      200,
      headers: {
        Headers.contentTypeHeader: ['text/event-stream'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  for (final model in ['o1', 'o3', 'o4-mini', 'gpt-5', 'gpt-5.2']) {
    test('$model helpers use the completion budget without sampling', () async {
      final adapter = _CapturingOpenAIAdapter();
      final service = OpenAIService(
        apiKey: 'test-key',
        dio: Dio()..httpClientAdapter = adapter,
      );
      await service
          .streamMessage(
            modelId: model,
            messages: const [
              OpenAIChatMessage(role: 'user', content: 'Synthetic title'),
            ],
            maxTokens: 100,
            temperature: 0.3,
            reasoningEffort: 'low',
          )
          .drain<void>();
      final body = adapter.requests.single;
      expect(body['max_completion_tokens'], 100);
      expect(body, isNot(contains('max_tokens')));
      expect(body, isNot(contains('temperature')));
      expect(body['reasoning_effort'], 'low');
    });
  }

  test(
    'ordinary OpenAI request preserves supported sampling and modern limit',
    () async {
      final adapter = _CapturingOpenAIAdapter();
      final service = OpenAIService(
        apiKey: 'test-key',
        dio: Dio()..httpClientAdapter = adapter,
      );
      await service
          .streamMessage(
            modelId: 'gpt-4o',
            messages: const [
              OpenAIChatMessage(role: 'user', content: 'Synthetic title'),
            ],
            maxTokens: 100,
            temperature: 0.3,
          )
          .drain<void>();
      expect(adapter.requests.single['max_completion_tokens'], 100);
      expect(adapter.requests.single['temperature'], 0.3);
      expect(adapter.requests.single, isNot(contains('max_tokens')));
    },
  );

  test('OpenAI sends the policy only in store builds', () async {
    final adapter = _CapturingOpenAIAdapter();
    final service = OpenAIService(
      apiKey: 'test-key',
      dio: Dio()..httpClientAdapter = adapter,
    );
    await service
        .streamMessage(
          modelId: 'gpt-4o',
          messages: const [OpenAIChatMessage(role: 'user', content: 'Hello')],
        )
        .drain<void>();
    final messages = adapter.requests.single['messages'] as List;
    expect(
      messages.any(
        (message) =>
            message['role'] == 'system' &&
            message['content'] == aiSafetySystemPrompt,
      ),
      includeAiSafetyPolicy,
    );
  });

  test(
    'empty ordinary messages retain content while tool calls may omit it',
    () async {
      final adapter = _CapturingOpenAIAdapter();
      final service = OpenAIService(
        apiKey: 'test-key',
        dio: Dio()..httpClientAdapter = adapter,
      );
      await service
          .streamMessage(
            modelId: 'gpt-4o',
            messages: const [
              OpenAIChatMessage(role: 'user', content: ''),
              OpenAIChatMessage(role: 'assistant', content: ''),
              OpenAIChatMessage(
                role: 'assistant',
                content: '',
                toolCalls: [
                  {
                    'id': 'call-1',
                    'type': 'function',
                    'function': {'name': 'fixture', 'arguments': '{}'},
                  },
                ],
              ),
              OpenAIChatMessage(
                role: 'tool',
                content: '',
                toolCallId: 'call-1',
              ),
            ],
          )
          .drain<void>();
      final messages = (adapter.requests.single['messages'] as List)
          .where((message) => message['role'] != 'system')
          .toList();
      for (final index in [0, 1, 3]) {
        expect(messages[index]['content'], '');
      }
      expect((messages[2] as Map).containsKey('content'), isFalse);
      expect(messages[2]['tool_calls'], isNotEmpty);
    },
  );

  test('direct OpenAI request body keeps text and structured images', () async {
    final adapter = _CapturingOpenAIAdapter();
    final dio = Dio()..httpClientAdapter = adapter;
    final service = OpenAIService(apiKey: 'test-key', dio: dio);

    const cases = <ChatMessage>[
      ChatMessage(role: 'user', content: 'text only'),
      ChatMessage(
        role: 'user',
        content: '',
        images: [ImageAttachment(base64Data: 'AQI=', mimeType: 'image/jpeg')],
      ),
      ChatMessage(
        role: 'user',
        content: 'mixed',
        images: [ImageAttachment(base64Data: 'AwQ=', mimeType: 'image/png')],
      ),
    ];

    for (final message in cases) {
      await service
          .streamMessage(
            modelId: 'gpt-4o',
            messages: ProviderMessageConverter.toOpenAI([message]),
          )
          .drain<void>();
    }

    final sentMessages = adapter.requests
        .map((request) => (request['messages'] as List).last as Map)
        .toList(growable: false);
    expect(sentMessages[0]['content'], 'text only');
    expect(sentMessages[1]['content'], [
      {
        'type': 'image_url',
        'image_url': {'url': 'data:image/jpeg;base64,AQI='},
      },
    ]);
    expect(sentMessages[2]['content'], [
      {'type': 'text', 'text': 'mixed'},
      {
        'type': 'image_url',
        'image_url': {'url': 'data:image/png;base64,AwQ='},
      },
    ]);
  });
}
