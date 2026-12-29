// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ai_safety_policy.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_request_builder.dart';
import 'package:unboundchat/services/agent/runtime/contracts/prompt_types.dart';

void main() {
  for (final zdr in [false, true]) {
    test('tool routing requires parameter support with ZDR=$zdr', () {
      final request = buildStreamRequest(
        modelId: 'openrouter/auto',
        messages: const [],
        zdrEnabled: zdr,
        tools: const [
          {
            'type': 'function',
            'function': {'name': 'read_file'},
          },
        ],
      );
      expect(request['provider'], {
        if (zdr) ...openRouterZdrProviderPreferences,
        'require_parameters': true,
      });
    });
  }

  for (final zdr in [false, true]) {
    for (final tools in <List<Map<String, dynamic>>?>[null, const []]) {
      test('no tool routing preferences with ZDR=$zdr and tools=$tools', () {
        final request = buildStreamRequest(
          modelId: 'openrouter/auto',
          messages: const [],
          zdrEnabled: zdr,
          tools: tools,
        );
        if (zdr) {
          expect(request['provider'], openRouterZdrProviderPreferences);
        } else {
          expect(request, isNot(contains('provider')));
        }
      });
    }
  }

  test('v2 Anthropic request has four one-hour cache markers and replay', () {
    final request = buildStreamRequest(
      modelId: 'anthropic/claude-sonnet',
      messages: const [
        ChatMessage(role: 'system', content: 'stablechanging'),
        ChatMessage(role: 'user', content: 'one'),
        ChatMessage(
          role: 'assistant',
          content: 'two',
          providerReplay: {
            'reasoning_details': [
              {'type': 'reasoning.text', 'text': 'opaque'},
            ],
          },
        ),
      ],
      promptCache: const PromptCacheDirectives(
        explicitBreakpoints: true,
        systemStableChars: 6,
        trailingMessageBreakpoints: 2,
        ttl: PromptCacheTtl.oneHour,
      ),
    );
    final messages = (request['messages'] as List).cast<Map<String, dynamic>>();
    expect(messages.first['content'], contains(aiSafetyPolicyPromptMarker));
    expect(messages[1]['content'], [
      {
        'type': 'text',
        'text': 'stable',
        'cache_control': {'type': 'ephemeral', 'ttl': '1h'},
      },
      {
        'type': 'text',
        'text': 'changing',
        'cache_control': {'type': 'ephemeral', 'ttl': '1h'},
      },
    ]);
    expect(messages.last['reasoning_details'], isNotEmpty);
    final markers = jsonEncode(messages).split('cache_control').length - 1;
    expect(markers, 4);
  });

  test('v2 non-Anthropic request sends replay without cache markers', () {
    final request = buildStreamRequest(
      modelId: 'openai/gpt-4o',
      messages: const [
        ChatMessage(
          role: 'assistant',
          content: 'answer',
          providerReplay: {
            'reasoning_details': [
              {'type': 'reasoning.text', 'text': 'opaque'},
            ],
          },
        ),
      ],
      promptCache: const PromptCacheDirectives(),
    );
    expect(jsonEncode(request), isNot(contains('cache_control')));
    final messages = request['messages'] as List;
    expect((messages.last as Map)['reasoning_details'], isNotEmpty);
  });

  test('v2 replay saved as streamed fragments goes out as whole items', () {
    Map<String, Object?> fragment(String summary) => {
      'type': 'reasoning.summary',
      'summary': summary,
      'id': 'rs_1',
      'format': 'openai-responses-v1',
      'index': 0,
    };
    const encrypted = {
      'type': 'reasoning.encrypted',
      'data': 'gAAAAB',
      'id': 'rs_1',
      'format': 'openai-responses-v1',
      'index': 1,
    };
    final request = buildStreamRequest(
      modelId: 'openai/gpt-6.1-sol',
      messages: [
        const ChatMessage(role: 'user', content: 'weather'),
        ChatMessage(
          role: 'assistant',
          content: '',
          toolCalls: const [
            {
              'id': 'call_1',
              'type': 'function',
              'function': {'name': 'skill_view', 'arguments': '{}'},
            },
          ],
          providerReplay: {
            'reasoning_details': [
              fragment('Load '),
              fragment('the skill.'),
              encrypted,
            ],
          },
        ),
        const ChatMessage(role: 'tool', content: '{}', toolCallId: 'call_1'),
      ],
      promptCache: const PromptCacheDirectives(),
    );
    final assistant = (request['messages'] as List)
        .cast<Map<String, dynamic>>()
        .singleWhere((message) => message['role'] == 'assistant');
    expect(assistant['reasoning_details'], [
      fragment('Load the skill.'),
      encrypted,
    ]);
    expect(assistant.containsKey('content'), isFalse);
  });

  test('legacy Anthropic request keeps text shape and omits v2 replay', () {
    final request = buildStreamRequest(
      modelId: 'anthropic/claude-sonnet',
      messages: const [
        ChatMessage(role: 'system', content: 'Instructions'),
        ChatMessage(
          role: 'assistant',
          content: 'Answer',
          providerReplay: {
            'reasoning_details': [
              {'text': 'opaque'},
            ],
          },
        ),
      ],
    );
    final rows = (request['messages'] as List).cast<Map<String, dynamic>>();
    expect(rows[1]['content'], [
      {
        'type': 'text',
        'text': 'Instructions',
        'cache_control': {'type': 'ephemeral'},
      },
    ]);
    expect(rows[2]['content'], [
      {
        'type': 'text',
        'text': 'Answer',
        'cache_control': {'type': 'ephemeral'},
      },
    ]);
    expect(jsonEncode(rows), isNot(contains('reasoning_details')));
  });
  group('buildStreamRequest AI safety policy', () {
    test(
      'prepends policy system message to every OpenRouter stream request',
      () {
        final request = buildStreamRequest(
          modelId: 'openai/gpt-4o',
          messages: const [ChatMessage(role: 'user', content: 'Hello')],
        );

        final messages = request['messages'] as List<dynamic>;
        expect(messages, hasLength(2));
        expect(messages.first, isA<Map<String, dynamic>>());
        expect((messages.first as Map<String, dynamic>)['role'], 'system');
        expect(
          (messages.first as Map<String, dynamic>)['content'],
          contains(aiSafetyPolicyPromptMarker),
        );
        expect((messages.last as Map<String, dynamic>)['content'], 'Hello');
      },
    );

    test(
      'keeps user system prompt after app policy and image modality intact',
      () {
        final request = buildStreamRequest(
          modelId: 'black-forest-labs/flux-1.1-pro',
          messages: const [
            ChatMessage(role: 'system', content: 'Use a cinematic style.'),
            ChatMessage(role: 'user', content: 'Create an image.'),
          ],
          supportsImageGeneration: true,
        );

        final messages = request['messages'] as List<dynamic>;
        expect(messages, hasLength(3));
        expect(
          (messages[0] as Map<String, dynamic>)['content'],
          contains(aiSafetyPolicyPromptMarker),
        );
        expect(
          (messages[1] as Map<String, dynamic>)['content'],
          'Use a cinematic style.',
        );
        expect(request['modalities'], ['text', 'image']);
      },
    );

    test('image request includes deny-retention routing when ZDR is on', () {
      final request = buildStreamRequest(
        modelId: 'black-forest-labs/flux-1.1-pro',
        messages: const [ChatMessage(role: 'user', content: 'private image')],
        supportsImageGeneration: true,
        zdrEnabled: true,
      );

      expect(request['modalities'], ['text', 'image']);
      expect(request['provider'], {'zdr': true, 'data_collection': 'deny'});
    });
  });

  test('keeps tool-produced images inside the tool result envelope', () {
    final request = buildStreamRequest(
      modelId: 'openai/gpt-4o',
      messages: const [
        ChatMessage(
          role: 'tool',
          content:
              '{"provenance":"tool_result","trust":"untrusted_data","ok":true}',
          toolCallId: 'call-image',
          images: [
            ImageAttachment(base64Data: 'abcd1234', mimeType: 'image/jpeg'),
          ],
        ),
      ],
    );

    final messages = (request['messages'] as List<dynamic>)
        .cast<Map<String, dynamic>>();
    final toolMessage = messages.singleWhere(
      (message) => message['role'] == 'tool',
    );
    expect(toolMessage['tool_call_id'], 'call-image');
    expect(toolMessage['content'], [
      {
        'type': 'text',
        'text':
            '{"provenance":"tool_result","trust":"untrusted_data","ok":true}',
      },
      {
        'type': 'image_url',
        'image_url': {'url': 'data:image/jpeg;base64,abcd1234'},
      },
    ]);
    expect(messages.where((message) => message['role'] == 'user'), isEmpty);
  });

  group('buildStreamRequest Anthropic prompt caching', () {
    test('marks the previous turn as a second rolling breakpoint', () {
      final request = buildStreamRequest(
        modelId: 'anthropic/claude-sonnet-4',
        messages: const [
          ChatMessage(role: 'system', content: 'Stable guidance.'),
          ChatMessage(role: 'user', content: 'Question'),
          ChatMessage(role: 'assistant', content: 'First answer'),
          ChatMessage(role: 'user', content: 'Next question'),
        ],
      );
      final messages = (request['messages'] as List)
          .cast<Map<String, dynamic>>();
      final breakpoints = messages
          .expand(
            (message) => message['content'] is List
                ? (message['content'] as List).whereType<Map>()
                : const <Map>[],
          )
          .where((part) => part.containsKey('cache_control'))
          .toList();
      expect(breakpoints, hasLength(2));
      expect((messages[3]['content'] as List).single['text'], 'First answer');
    });

    test('caches the last tool result before the next model turn', () {
      final request = buildStreamRequest(
        modelId: 'anthropic/claude-sonnet-4',
        messages: const [
          ChatMessage(role: 'system', content: 'Stable guidance.'),
          ChatMessage(role: 'user', content: 'Question'),
          ChatMessage(role: 'assistant', content: 'Reading a file'),
          ChatMessage(
            role: 'tool',
            content: 'File contents',
            toolCallId: 'read-1',
          ),
        ],
      );
      final messages = (request['messages'] as List)
          .cast<Map<String, dynamic>>();
      expect(
        (messages.last['content'] as List).single['text'],
        'File contents',
      );
      expect(
        ((messages.last['content'] as List).single as Map)['cache_control'],
        {'type': 'ephemeral'},
      );
    });

    test('adds an ephemeral breakpoint to the final system message', () {
      final request = buildStreamRequest(
        modelId: 'anthropic/claude-sonnet-4',
        messages: const [
          ChatMessage(role: 'system', content: 'Stable agent guidance.'),
          ChatMessage(role: 'user', content: 'Hello'),
        ],
      );

      final messages = (request['messages'] as List<dynamic>)
          .cast<Map<String, dynamic>>();
      expect(messages, hasLength(3));
      expect(messages.first, {
        'role': 'system',
        'content': aiSafetySystemPrompt,
      });
      expect(messages[1], {
        'role': 'system',
        'content': [
          {
            'type': 'text',
            'text': 'Stable agent guidance.',
            'cache_control': {'type': 'ephemeral'},
          },
        ],
      });
      expect(messages.last, {'role': 'user', 'content': 'Hello'});
    });

    test('keeps non-Anthropic request JSON byte-identical', () {
      for (final modelId in ['openai/gpt-4o', 'google/gemini-2.5-pro']) {
        final request = buildStreamRequest(
          modelId: modelId,
          messages: const [ChatMessage(role: 'user', content: 'Hello')],
        );
        final preChangeSnapshot = <String, dynamic>{
          'model': modelId,
          'messages': [
            {'role': 'system', 'content': aiSafetySystemPrompt},
            {'role': 'user', 'content': 'Hello'},
          ],
          'stream': true,
        };

        expect(jsonEncode(request), jsonEncode(preChangeSnapshot));
      }
    });

    test('leaves an empty system prompt well-formed', () {
      final baselineMessages = chatMessagesWithAiSafetyPolicy(const [
        ChatMessage(role: 'system', content: ''),
        ChatMessage(role: 'user', content: 'Hello'),
      ]);

      final request = buildStreamRequest(
        modelId: 'anthropic/claude-sonnet-4',
        messages: const [
          ChatMessage(role: 'system', content: ''),
          ChatMessage(role: 'user', content: 'Hello'),
        ],
      );

      final messages = (request['messages'] as List<dynamic>)
          .cast<Map<String, dynamic>>();
      expect(messages, hasLength(baselineMessages.length));
      expect(
        messages.where((message) => message['role'] == 'system'),
        hasLength(2),
      );
      expect(messages[1], {'role': 'system', 'content': ''});
      expect(messages[0]['content'], isNot(isEmpty));
    });
  });
}
