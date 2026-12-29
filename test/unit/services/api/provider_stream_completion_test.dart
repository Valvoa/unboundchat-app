// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/api/gemini_service.dart';
import 'package:unboundchat/services/api/openai_service.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/api/self_hosted_service.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';

final class _StreamAdapter implements HttpClientAdapter {
  _StreamAdapter(this.payload);
  final String payload;
  int calls = 0;
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    calls++;
    return ResponseBody(
      Stream.value(Uint8List.fromList(utf8.encode(payload))),
      200,
      headers: {
        Headers.contentTypeHeader: ['text/event-stream'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

String _event(Map<String, Object?> value) => 'data: ${jsonEncode(value)}\n\n';
String _text(String provider) => provider == 'gemini'
    ? _event({
        'candidates': [
          {
            'content': {
              'parts': [
                {'text': 'prefix'},
              ],
            },
          },
        ],
      })
    : _event({
        'choices': [
          {
            'delta': {'content': 'prefix'},
          },
        ],
      });

Stream<StreamingChunk> _request(
  String provider,
  _StreamAdapter adapter, {
  CancelToken? cancelToken,
}) {
  final dio = Dio()..httpClientAdapter = adapter;
  return switch (provider) {
    'openai' => OpenAIService(apiKey: 'fixture', dio: dio).streamMessage(
      modelId: 'gpt-4o',
      messages: const [OpenAIChatMessage(role: 'user', content: 'fixture')],
      cancelToken: cancelToken,
    ),
    'self_hosted' =>
      SelfHostedService(
        baseUrl: 'http://localhost:8080/v1',
        dio: dio,
      ).streamMessage(
        modelId: 'fixture',
        messages: const [
          {'role': 'user', 'content': 'fixture'},
        ],
        cancelToken: cancelToken,
      ),
    'openrouter' =>
      OpenRouterService(
        apiKey: 'fixture',
        dio: dio,
        retryDelay: (_) async {},
      ).streamMessage(
        modelId: 'openai/gpt-4o',
        messages: const [ChatMessage(role: 'user', content: 'fixture')],
        cancelToken: cancelToken,
      ),
    'gemini' =>
      GeminiService(
        apiKey: 'fixture',
        dio: dio,
        retryPolicy: const GeminiRetryPolicy(maxAttempts: 1),
      ).streamMessage(
        modelId: 'gemini-2.5-flash',
        messages: const [GeminiChatMessage(role: 'user', content: 'fixture')],
        cancelToken: cancelToken,
      ),
    _ => throw ArgumentError.value(provider),
  };
}

void main() {
  for (final provider in ['self_hosted', 'openrouter']) {
    Map<String, Object?> call(String arguments) => {
      'index': 0,
      'id': 'synthetic-terminal-call',
      'type': 'function',
      'function': {'name': 'workspace_write', 'arguments': arguments},
    };
    String tools(Map<String, Object?> delta, [String? reason]) => _event({
      'choices': [
        {'delta': delta, 'finish_reason': ?reason},
      ],
    });
    test(
      '$provider malformed completion retains typed retry identity and usage',
      () async {
        final adapter = _StreamAdapter(
          _event({
            'usage': {
              'prompt_tokens': 4,
              'completion_tokens': 3,
              'total_tokens': 7,
            },
            'choices': [
              {
                'delta': {
                  'tool_calls': [call('{"private":"fixture-value"')],
                },
                'finish_reason': 'tool_calls',
              },
            ],
          }),
        );
        final seen = <StreamingChunk>[];
        Object? failure;
        try {
          await for (final chunk in _request(provider, adapter)) {
            seen.add(chunk);
          }
        } catch (error) {
          failure = error;
        }
        expect(failure, isA<CompletedFunctionCallFailure>());
        expect(failure.toString(), isNot(contains('fixture-value')));
        expect(seen.where((chunk) => chunk.toolCalls != null), isEmpty);
        expect(seen.last.usage!.totalTokens, 7);
        expect(
          adapter.calls,
          1,
        ); // Provider transport never resubmits an accepted call.
      },
    );
    test('$provider DONE refuses an unfinished terminal tool cohort', () async {
      final adapter = _StreamAdapter(
        [
          _text(provider),
          tools({
            'tool_calls': [call('{"path":')],
          }),
          'data: [DONE]\n\n',
        ].join(),
      );
      final seen = <StreamingChunk>[];
      await expectLater(
        _request(provider, adapter).map((chunk) {
          seen.add(chunk);
          return chunk;
        }).toList(),
        throwsA(isA<Exception>()),
      );
      expect(seen.where((chunk) => chunk.toolCalls != null), isEmpty);
      expect(seen.map((chunk) => chunk.content ?? '').join(), 'prefix');
      expect(adapter.calls, 1);
    });
    for (final reason in ['stop', 'length']) {
      test('$provider $reason refuses an unfinished tool cohort', () async {
        final adapter = _StreamAdapter(
          tools({
                'tool_calls': [call('{"path":')],
              }) +
              tools({}, reason),
        );
        final seen = <StreamingChunk>[];
        await expectLater(
          _request(provider, adapter).map((chunk) {
            seen.add(chunk);
            return chunk;
          }).toList(),
          throwsA(isA<Exception>()),
        );
        expect(seen.where((chunk) => chunk.toolCalls != null), isEmpty);
        expect(adapter.calls, 1);
      });
    }
    test(
      '$provider refuses a late delta after the completed tool cohort',
      () async {
        final adapter = _StreamAdapter(
          [
            tools({
              'tool_calls': [call('{}')],
            }, 'tool_calls'),
            tools({
              'tool_calls': [call('{}')],
            }),
            'data: [DONE]\n\n',
          ].join(),
        );
        final seen = <StreamingChunk>[];
        await expectLater(
          _request(provider, adapter).map((chunk) {
            seen.add(chunk);
            return chunk;
          }).toList(),
          throwsA(isA<Exception>()),
        );
        expect(seen.where((chunk) => chunk.toolCalls != null), hasLength(1));
        expect(adapter.calls, 1);
      },
    );
    test(
      '$provider repeated tool terminal preserves usage without duplicate calls',
      () async {
        final adapter = _StreamAdapter(
          [
            tools({
              'tool_calls': [call('{}')],
            }, 'tool_calls'),
            _event({
              'usage': {
                'prompt_tokens': 4,
                'completion_tokens': 3,
                'total_tokens': 7,
              },
              'choices': [
                {'delta': {}, 'finish_reason': 'tool_calls'},
              ],
            }),
            'data: [DONE]\n\n',
          ].join(),
        );
        final chunks = await _request(provider, adapter).toList();
        expect(chunks.where((chunk) => chunk.toolCalls != null), hasLength(1));
        expect(chunks.last.usage!.totalTokens, 7);
        expect(adapter.calls, 1);
      },
    );
    for (final errorFrame in [false, true]) {
      test(
        '$provider rejected ${errorFrame ? 'error frame' : 'tool cohort'} retains reported usage',
        () async {
          final adapter = _StreamAdapter(
            _event({
              'id': 'synthetic-rejected-generation',
              'usage': {
                'prompt_tokens': 4,
                'completion_tokens': 3,
                'total_tokens': 7,
              },
              if (errorFrame)
                'error': {'code': 400, 'message': 'Synthetic response refusal'}
              else
                'choices': [
                  {
                    'delta': {
                      'tool_calls': [call('[')],
                    },
                    'finish_reason': 'tool_calls',
                  },
                ],
            }),
          );
          final seen = <StreamingChunk>[];
          await expectLater(
            _request(provider, adapter).map((chunk) {
              seen.add(chunk);
              return chunk;
            }).toList(),
            throwsA(isA<Exception>()),
          );
          expect(seen.where((chunk) => chunk.toolCalls != null), isEmpty);
          final reported = seen.where((chunk) => chunk.usage != null).toList();
          expect(reported, hasLength(1));
          expect(reported.single.usage!.totalTokens, 7);
          if (provider == 'openrouter') {
            expect(
              reported.single.generationId,
              'synthetic-rejected-generation',
            );
          }
          expect(adapter.calls, 1);
        },
      );
    }
  }
  for (final provider in ['openai', 'self_hosted', 'openrouter']) {
    test('$provider failed terminal retains actual reported usage', () async {
      final adapter = _StreamAdapter(
        _event({
          'id': 'synthetic-rejected-terminal',
          'usage': {
            'prompt_tokens': 4,
            'completion_tokens': 3,
            'total_tokens': 7,
          },
          'choices': [
            {'delta': {}, 'finish_reason': 'error'},
          ],
        }),
      );
      final seen = <StreamingChunk>[];
      await expectLater(
        _request(provider, adapter).map((chunk) {
          seen.add(chunk);
          return chunk;
        }).toList(),
        throwsA(isA<Exception>()),
      );
      expect(seen.single.usage!.totalTokens, 7);
      expect(seen.single.toolCalls, isNull);
      expect(seen.single.content, isNull);
      expect(adapter.calls, 1);
    });
    for (final reason in ['unexpected_terminal', 'error']) {
      test('$provider refuses unknown or failed terminal $reason', () async {
        final adapter = _StreamAdapter(
          _text(provider) +
              _event({
                'choices': [
                  {'delta': {}, 'finish_reason': reason},
                ],
              }),
        );
        final seen = <StreamingChunk>[];
        await expectLater(
          _request(provider, adapter).map((chunk) {
            seen.add(chunk);
            return chunk;
          }).toList(),
          throwsA(isA<Exception>()),
        );
        expect(seen.map((chunk) => chunk.content ?? '').join(), 'prefix');
        expect(adapter.calls, 1);
      });
    }
  }
  for (final provider in ['self_hosted', 'openrouter']) {
    test(
      '$provider complete tools and text share a terminal without DONE',
      () async {
        final adapter = _StreamAdapter(
          _event({
                'choices': [
                  {
                    'delta': {
                      'tool_calls': [
                        {
                          'index': 0,
                          'id': 'synthetic-complete',
                          'type': 'function',
                          'function': {
                            'name': 'workspace_write',
                            'arguments': '{"path":',
                          },
                        },
                      ],
                    },
                  },
                ],
              }) +
              _event({
                'choices': [
                  {
                    'delta': {
                      'content': 'prefix',
                      'tool_calls': [
                        {
                          'index': 0,
                          'function': {'arguments': '"synthetic"}'},
                        },
                      ],
                    },
                    'finish_reason': 'tool_calls',
                  },
                ],
              }),
        );
        final chunks = await _request(provider, adapter).toList();
        final complete = chunks
            .where((chunk) => chunk.toolCalls != null)
            .single;
        expect(complete.content, 'prefix');
        expect(complete.finishReason, 'tool_calls');
        final call = complete.toolCalls!.single;
        expect(call['id'], 'synthetic-complete');
        expect((call['function'] as Map)['name'], 'workspace_write');
        expect(jsonDecode((call['function'] as Map)['arguments'] as String), {
          'path': 'synthetic',
        });
        expect(adapter.calls, 1);
      },
    );
    for (final invalid in [
      <String, Object?>{
        'function': {'name': 'workspace_write', 'arguments': '{}'},
      },
      <String, Object?>{
        'id': 'fixture',
        'function': {'arguments': '{}'},
      },
      <String, Object?>{
        'id': 'fixture',
        'function': {'name': 'workspace_write', 'arguments': '{"path":'},
      },
      <String, Object?>{
        'id': 'fixture',
        'function': {'name': 'workspace_write', 'arguments': '[]'},
      },
    ]) {
      test('$provider refuses incomplete executable tools $invalid', () async {
        final adapter = _StreamAdapter(
          [
            _text(provider),
            _event({
              'choices': [
                {
                  'delta': {
                    'tool_calls': [
                      {'index': 0, ...invalid},
                    ],
                  },
                },
              ],
            }),
            _event({
              'choices': [
                {'delta': {}, 'finish_reason': 'tool_calls'},
              ],
            }),
            'data: [DONE]\n\n',
          ].join(),
        );
        final seen = <StreamingChunk>[];
        await expectLater(
          _request(provider, adapter).map((chunk) {
            seen.add(chunk);
            return chunk;
          }).toList(),
          throwsA(isA<Exception>()),
        );
        expect(seen.every((chunk) => chunk.toolCalls == null), isTrue);
        expect(seen.map((chunk) => chunk.content ?? '').join(), 'prefix');
        expect(adapter.calls, 1);
      });
    }
  }
  for (final promptOnly in [false, true]) {
    test(
      'Gemini block promptOnly=$promptOnly preserves reported usage',
      () async {
        final adapter = _StreamAdapter(
          _event({
            if (promptOnly)
              'promptFeedback': {'blockReason': 'SAFETY'}
            else
              'candidates': [
                {'finishReason': 'SAFETY'},
              ],
            'usageMetadata': {
              'promptTokenCount': 4,
              'candidatesTokenCount': 2,
              'thoughtsTokenCount': 1,
            },
          }),
        );
        final seen = <StreamingChunk>[];
        await expectLater(
          _request('gemini', adapter).map((chunk) {
            seen.add(chunk);
            return chunk;
          }).toList(),
          throwsA(
            isA<GeminiException>().having(
              (error) => error.code,
              'code',
              'content_policy_violation',
            ),
          ),
        );
        expect(seen.single.usage!.totalTokens, 7);
        expect(seen.single.finishReason, 'content_filter');
        expect(adapter.calls, 1);
      },
    );
  }
  for (final delta in <Map<String, Object?>>[
    {'content': 42},
    {
      'tool_calls': ['invalid'],
    },
    {
      'tool_calls': [
        {
          'index': 0,
          'id': 'fixture',
          'function': {
            'name': 'workspace_write',
            'arguments': {'path': 'untrusted'},
          },
        },
      ],
    },
  ]) {
    test('OpenRouter rejects malformed answer/tool field $delta', () async {
      final adapter = _StreamAdapter(
        [
          _text('openrouter'),
          _event({
            'choices': [
              {'delta': delta},
            ],
          }),
          _event({
            'choices': [
              {'delta': {}, 'finish_reason': 'tool_calls'},
            ],
          }),
          'data: [DONE]\n\n',
        ].join(),
      );
      final seen = <StreamingChunk>[];
      await expectLater(
        _request('openrouter', adapter).map((chunk) {
          seen.add(chunk);
          return chunk;
        }).toList(),
        throwsA(isA<Exception>()),
      );
      expect(seen.every((chunk) => chunk.toolCalls == null), isTrue);
      expect(seen.map((c) => c.content ?? '').join(), 'prefix');
      expect(adapter.calls, 1);
    });
  }
  for (final provider in ['openai', 'self_hosted', 'openrouter', 'gemini']) {
    test(
      '$provider partial EOF fails and retains only observed prefix',
      () async {
        final adapter = _StreamAdapter(_text(provider));
        final seen = <StreamingChunk>[];
        await expectLater(
          _request(provider, adapter).map((chunk) {
            seen.add(chunk);
            return chunk;
          }).toList(),
          throwsA(isA<Exception>()),
        );
        expect(seen.map((c) => c.content ?? '').join(), 'prefix');
        expect(seen.where((c) => c.finishReason != null), isEmpty);
        expect(
          adapter.calls,
          1,
          reason: 'Accepted partial output cannot be retried',
        );
      },
    );

    for (final reason in ['stop', 'length']) {
      test(
        '$provider complete $reason survives usage-only final frame',
        () async {
          final terminal = provider == 'gemini'
              ? _event({
                  'candidates': [
                    {'finishReason': reason == 'stop' ? 'STOP' : 'MAX_TOKENS'},
                  ],
                })
              : _event({
                  'choices': [
                    {'delta': {}, 'finish_reason': reason},
                  ],
                });
          final usage = provider == 'gemini'
              ? _event({
                  'usageMetadata': {
                    'promptTokenCount': 4,
                    'candidatesTokenCount': 2,
                    'thoughtsTokenCount': 1,
                  },
                })
              : _event({
                  'choices': [],
                  'usage': {
                    'prompt_tokens': 4,
                    'completion_tokens': 3,
                    'total_tokens': 7,
                  },
                });
          final adapter = _StreamAdapter(_text(provider) + terminal + usage);
          final chunks = await _request(provider, adapter).toList();
          expect(chunks.map((c) => c.content ?? '').join(), 'prefix');
          expect(chunks.map((c) => c.finishReason).whereType<String>(), [
            reason,
          ]);
          expect(
            chunks.lastWhere((c) => c.usage != null).usage!.totalTokens,
            7,
          );
        },
      );
    }
  }

  for (final provider in ['openai', 'self_hosted']) {
    test(
      '$provider error without choices cannot become successful DONE',
      () async {
        final adapter = _StreamAdapter(
          [
            _text(provider),
            _event({
              'error': {
                'code': 'content_policy_violation',
                'message': 'Synthetic refusal',
              },
            }),
            'data: [DONE]\n\n',
          ].join(),
        );
        final seen = <StreamingChunk>[];
        await expectLater(
          _request(provider, adapter).map((chunk) {
            seen.add(chunk);
            return chunk;
          }).toList(),
          throwsA(isA<Exception>()),
        );
        expect(seen.map((c) => c.content ?? '').join(), 'prefix');
      },
    );
  }

  test(
    'OpenRouter corrupted event aborts before suffix and never retries',
    () async {
      final adapter = _StreamAdapter(
        [
          _text('openrouter'),
          'data: {invalid json}\n\n',
          _event({
            'choices': [
              {
                'delta': {'content': 'suffix'},
                'finish_reason': 'stop',
              },
            ],
          }),
          'data: [DONE]\n\n',
        ].join(),
      );
      final seen = <StreamingChunk>[];
      await expectLater(
        _request('openrouter', adapter).map((chunk) {
          seen.add(chunk);
          return chunk;
        }).toList(),
        throwsA(isA<Exception>()),
      );
      expect(seen.map((c) => c.content ?? '').join(), 'prefix');
      expect(adapter.calls, 1);
    },
  );
}
