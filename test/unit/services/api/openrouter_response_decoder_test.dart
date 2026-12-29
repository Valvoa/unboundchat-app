// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_errors.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_response_decoder.dart';

void main() {
  test('captures reasoning details on final chunk only when requested', () {
    final decoder = OpenRouterResponseDecoder(captureProviderReplay: true);
    decoder.decode({
      'choices': [
        {
          'delta': {
            'reasoning_details': [
              {'type': 'reasoning.encrypted', 'data': 'opaque'},
            ],
          },
          'finish_reason': null,
        },
      ],
    });
    final finalChunk = decoder.decode({
      'choices': [
        {'delta': <String, dynamic>{}, 'finish_reason': 'stop'},
      ],
    });
    expect(finalChunk?.providerReplay, {
      'reasoning_details': [
        {'type': 'reasoning.encrypted', 'data': 'opaque'},
      ],
    });
    expect(
      OpenRouterResponseDecoder().decode({
        'choices': [
          {
            'delta': {
              'reasoning_details': [
                {'type': 'reasoning.encrypted', 'data': 'opaque'},
              ],
            },
            'finish_reason': 'stop',
          },
        ],
      })?.providerReplay,
      isNull,
    );
  });
  test('merges streamed reasoning fragments into whole items per index', () {
    final decoder = OpenRouterResponseDecoder(captureProviderReplay: true);
    Map<String, dynamic> delta(List<Map<String, Object?>> details) => {
      'choices': [
        {
          'delta': {'reasoning_details': details},
          'finish_reason': null,
        },
      ],
    };
    // Anthropic-style: text in pieces, the signature on the last fragment.
    decoder.decode(
      delta([
        {'type': 'reasoning.text', 'text': 'Let me ', 'index': 0},
      ]),
    );
    decoder.decode(
      delta([
        {'type': 'reasoning.text', 'text': 'think.', 'index': 0},
        {'type': 'reasoning.summary', 'summary': 'Plan', 'index': 1},
      ]),
    );
    decoder.decode(
      delta([
        {
          'type': 'reasoning.text',
          'text': '',
          'signature': 'sig-1',
          'id': 'r0',
          'index': 0,
        },
        {'type': 'reasoning.summary', 'summary': 'ned.', 'index': 1},
        {'type': 'reasoning.encrypted', 'data': 'opaque'},
        {'type': 'reasoning.encrypted', 'data': 'second'},
      ]),
    );
    final replay = decoder.decode({
      'choices': [
        {'delta': <String, dynamic>{}, 'finish_reason': 'stop'},
      ],
    })?.providerReplay;
    expect(replay, {
      'reasoning_details': [
        {
          'type': 'reasoning.text',
          'text': 'Let me think.',
          'index': 0,
          'signature': 'sig-1',
          'id': 'r0',
        },
        {'type': 'reasoning.summary', 'summary': 'Planned.', 'index': 1},
        // Items without an index are never merged with each other.
        {'type': 'reasoning.encrypted', 'data': 'opaque'},
        {'type': 'reasoning.encrypted', 'data': 'second'},
      ],
    });
  });

  test('replay names the upstream provider that made the reasoning', () {
    final decoder = OpenRouterResponseDecoder(captureProviderReplay: true);
    decoder.decode({
      'id': 'gen-1',
      'provider': 'Azure',
      'choices': [
        {
          'delta': {
            'reasoning_details': [
              {'type': 'reasoning.encrypted', 'data': 'opaque', 'index': 0},
            ],
          },
          'finish_reason': null,
        },
      ],
    });
    final replay = decoder.decode({
      'id': 'gen-1',
      'provider': 'OpenAI',
      'choices': [
        {'delta': <String, dynamic>{}, 'finish_reason': 'stop'},
      ],
    })?.providerReplay;
    expect(replay?[openRouterReplayUpstreamKey], 'Azure');
  });

  test('an in-stream error frame carries the status it reports', () {
    expect(
      () => OpenRouterResponseDecoder().decode({
        'choices': <Object?>[],
        'error': {
          'code': 429,
          'message': 'openai/gpt-6.1-sol is temporarily rate-limited upstream.',
          'metadata': {'error_type': 'rate_limit_exceeded'},
        },
      }),
      throwsA(
        isA<OpenRouterException>().having(
          (error) => error.statusCode,
          'statusCode',
          429,
        ),
      ),
    );
    expect(
      inStreamErrorStatus({
        'error': {'code': 'HTTP_STATUS/503', 'message': 'overloaded'},
      }),
      503,
    );
    expect(
      inStreamErrorStatus({
        'status': 502,
        'error': {'code': 'server_error'},
      }),
      502,
    );
    expect(
      inStreamErrorStatus({
        'error': {'code': 'invalid_prompt', 'message': 'bad'},
      }),
      isNull,
    );
    expect(inStreamErrorStatus({'error': 'Stream failed'}), isNull);
  });

  test('a tool call reports its name once, when it starts streaming', () {
    final decoder = OpenRouterResponseDecoder();
    Map<String, dynamic> delta(Map<String, Object?> call) => {
      'choices': [
        {
          'delta': {
            'tool_calls': [
              {'index': 0, ...call},
            ],
          },
          'finish_reason': null,
        },
      ],
    };
    expect(decoder.decode(delta({'id': 'call_1'}))?.toolCallStarted, isNull);
    expect(
      decoder
          .decode(
            delta({
              'function': {'name': 'skill_view', 'arguments': ''},
            }),
          )
          ?.toolCallStarted,
      'skill_view',
    );
    expect(
      decoder
          .decode(
            delta({
              'function': {'arguments': '{}'},
            }),
          )
          ?.toolCallStarted,
      isNull,
    );
  });

  test('whole items pass through the accumulator unchanged', () {
    final whole = [
      {
        'type': 'reasoning.summary',
        'summary': 'Checked the forecast.',
        'id': 'rs_1',
        'format': 'openai-responses-v1',
        'index': 0,
      },
      {
        'type': 'reasoning.encrypted',
        'data': 'gAAAAB',
        'id': 'rs_1',
        'format': 'openai-responses-v1',
        'index': 1,
      },
    ];
    final once = (OpenRouterReasoningDetailsAccumulator()..addAll(whole))
        .items();
    expect(once, whole);
    expect(
      (OpenRouterReasoningDetailsAccumulator()..addAll(once)).items(),
      whole,
    );
  });

  group('OpenRouterResponseDecoder usage', () {
    for (final invalidUsage in <Object?>[
      null,
      <String, dynamic>{},
      {'prompt_tokens': 'invalid'},
      {'prompt_tokens': -1},
      {'prompt_tokens': 4, 'prompt_tokens_details': 'invalid'},
    ]) {
      test('rejected event keeps ID and unknown usage $invalidUsage', () {
        final chunk = OpenRouterResponseDecoder().decodeMetadata({
          'id': 'synthetic-rejected-generation',
          'usage': invalidUsage,
        });
        expect(chunk?.generationId, 'synthetic-rejected-generation');
        expect(chunk?.usage, isNull);
        expect(chunk?.toolCalls, isNull);
        expect(chunk?.content, isNull);
        expect(chunk?.finishReason, isNull);
      });
    }

    test('parses cached tokens from prompt token details', () {
      final chunk = OpenRouterResponseDecoder().decode({
        'choices': [
          {'delta': <String, dynamic>{}, 'finish_reason': 'stop'},
        ],
        'usage': {
          'prompt_tokens': 120,
          'completion_tokens': 30,
          'total_tokens': 150,
          'cost': 0.0042,
          'prompt_tokens_details': {'cached_tokens': 96},
        },
      });

      expect(chunk, isNotNull);
      expect(chunk!.usage, isNotNull);
      expect(chunk.usage!.promptTokens, 120);
      expect(chunk.usage!.completionTokens, 30);
      expect(chunk.usage!.cachedTokens, 96);
      expect(chunk.usage!.cost, 0.0042);
    });

    test('keeps cached tokens nullable when details are absent', () {
      final chunk = OpenRouterResponseDecoder().decode({
        'choices': [
          {'delta': <String, dynamic>{}, 'finish_reason': 'stop'},
        ],
        'usage': {
          'prompt_tokens': 12,
          'completion_tokens': 3,
          'total_tokens': 15,
        },
      });

      expect(chunk, isNotNull);
      expect(chunk!.usage!.cachedTokens, isNull);
    });

    test('surfaces authoritative usage-only final frame', () {
      final chunk = OpenRouterResponseDecoder().decode({
        'id': 'generation-usage-only',
        'choices': <dynamic>[],
        'usage': {
          'prompt_tokens': 12,
          'completion_tokens': 3,
          'total_tokens': 15,
          'cost': 0.00125,
        },
      });

      expect(chunk, isNotNull);
      expect(chunk!.generationId, 'generation-usage-only');
      expect(chunk.usage!.totalTokens, 15);
      expect(chunk.usage!.cost, 0.00125);
    });

    test('surfaces usage when final frame omits choices', () {
      final chunk = OpenRouterResponseDecoder().decode({
        'usage': {'prompt_tokens': 2, 'completion_tokens': 1, 'cost': 0.0005},
      });

      expect(chunk, isNotNull);
      expect(chunk!.usage!.totalTokens, 3);
      expect(chunk.usage!.cost, 0.0005);
    });
  });

  test('url_citation annotations keep their snippet text', () {
    final chunk = OpenRouterResponseDecoder(webSearchEnabled: true).decode({
      'choices': [
        {
          'delta': {
            'content': 'Answer',
            'annotations': [
              {
                'type': 'url_citation',
                'url_citation': {
                  'url': 'https://example.com/a',
                  'title': 'Example',
                },
                'text': 'Quoted source text',
              },
            ],
          },
        },
      ],
    });
    final citation = chunk!.citations!.single;
    expect(citation.url, 'https://example.com/a');
    expect(citation.snippet, 'Quoted source text');
  });
}
