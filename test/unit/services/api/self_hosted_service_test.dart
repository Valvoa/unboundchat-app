// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/api/self_hosted_service.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

class MockDio extends Mock implements Dio {
  @override
  HttpClientAdapter httpClientAdapter = Dio().httpClientAdapter;

  @override
  BaseOptions options = BaseOptions();

  @override
  Interceptors get interceptors => Interceptors();
}

void main() {
  late SelfHostedService service;
  late MockDio mockDio;
  setUpAll(() => registerFallbackValue(Options()));
  setUp(() {
    mockDio = MockDio();
    service = SelfHostedService(
      baseUrl: 'https://example.test/v1',
      dio: mockDio,
    );
  });

  void stubSseResponse(
    Map<String, dynamic> event, {
    String? rawJson,
    String? rawSse,
  }) {
    final body = ResponseBody(
      Stream<Uint8List>.value(
        Uint8List.fromList(
          utf8.encode(
            rawSse ??
                'data: ${rawJson?.replaceAll('\n', ' ') ?? jsonEncode(event)}\n\ndata: [DONE]\n\n',
          ),
        ),
      ),
      200,
      headers: {
        'content-type': ['text/event-stream'],
      },
    );
    when(
      () => mockDio.post<ResponseBody>(
        any(),
        data: any(named: 'data'),
        options: any(named: 'options'),
        cancelToken: any(named: 'cancelToken'),
      ),
    ).thenAnswer(
      (_) async => Response<ResponseBody>(
        requestOptions: RequestOptions(path: '/chat/completions'),
        data: body,
        statusCode: 200,
      ),
    );
  }

  Future<List<StreamingChunk>> collectStream() => service
      .streamMessage(
        modelId: 'local-model',
        messages: const [
          {'role': 'user', 'content': 'hello'},
        ],
      )
      .toList();

  for (final status in [401, 403, 404, 503]) {
    for (final rejectedKey in [true, false]) {
      test('connection test preserves failure and classifies HTTP $status '
          '(explicit key rejection: $rejectedKey)', () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final request = RequestOptions(path: '/models');
        when(
          () => mockDio.get(any(), options: any(named: 'options')),
        ).thenThrow(
          DioException(
            requestOptions: request,
            type: DioExceptionType.badResponse,
            response: Response(
              requestOptions: request,
              statusCode: status,
              data: {
                'error': {
                  'message': 'Request failed',
                  if (rejectedKey) 'code': 'invalid_api_key',
                },
              },
            ),
          ),
        );

        final result = await service.testConnection(
          endpointId: 'fixture',
          endpointName: 'Fixture',
        );
        final authentication = status == 401 || (rejectedKey && status != 503);
        expect(result.isSuccess, isFalse);
        expect(
          result.failureCode,
          authentication ? ConnectionTestFailureCode.authentication : isNull,
        );
        expect(
          result.message,
          rejectedKey && status != 503
              ? 'Invalid API key'
              : switch (status) {
                  401 => 'Authentication failed. Check your API key.',
                  404 =>
                    'Endpoint not found. Check the server URL '
                        '(should end with /v1).',
                  503 => 'Server unavailable. The model may still be loading.',
                  _ => 'Request failed',
                },
        );
        expect(
          logs,
          contains(
            allOf([
              contains('event=api.provider.degraded'),
              contains('operation=connection_test'),
              if (authentication)
                contains('errorCode=provider_authentication_failed'),
            ]),
          ),
        );
      });
    }
  }

  // #2360: only a 401 or a reviewed key code names the key; a plain 403 keeps
  // its auth_error code but must not read as a rejected key in chat.
  for (final (status, body, rejected) in [
    (403, '<html>Blocked by policy</html>', false),
    (
      403,
      {
        'error': {'code': 'invalid_api_key'},
      },
      true,
    ),
    (401, 'Unauthorized', true),
  ]) {
    test('chat HTTP $status with body $body sets credentialRejected '
        '$rejected', () async {
      final request = RequestOptions(path: '/chat/completions');
      when(
        () => mockDio.post<ResponseBody>(
          any(),
          data: any(named: 'data'),
          options: any(named: 'options'),
          cancelToken: any(named: 'cancelToken'),
        ),
      ).thenThrow(
        DioException(
          requestOptions: request,
          type: DioExceptionType.badResponse,
          response: Response(
            requestOptions: request,
            statusCode: status,
            data: body,
          ),
        ),
      );

      await expectLater(
        collectStream(),
        throwsA(
          isA<SelfHostedException>()
              .having((e) => e.statusCode, 'statusCode', status)
              .having((e) => e.code, 'code', 'auth_error')
              .having(
                (e) => e.credentialRejected,
                'credentialRejected',
                rejected,
              ),
        ),
      );
    });
  }

  test('connection test classifies invalid stored key without HTTP', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    service = SelfHostedService(
      baseUrl: 'https://example.test/v1',
      apiKey: '   ',
      storedCredential: true,
      dio: mockDio,
    );

    final result = await service.testConnection(
      endpointId: 'fixture',
      endpointName: 'Fixture',
    );

    expect(result.isSuccess, isFalse);
    expect(result.failureCode, ConnectionTestFailureCode.authentication);
    expect(result.message, 'Authentication failed. Check your API key.');
    verifyNever(() => mockDio.get(any(), options: any(named: 'options')));
    expect(
      logs,
      contains(
        allOf(
          contains('phase=key_load'),
          contains('errorCode=provider_authentication_failed'),
        ),
      ),
    );
  });

  test('multiline CR-only events preserve content and completion', () async {
    stubSseResponse(
      {},
      rawSse:
          'data: {"choices":\r'
          'data: [{"delta":{"content":"hello"},"finish_reason":"stop"}]}\r\r'
          'data: [DONE]\r\r',
    );
    final chunks = await collectStream();
    expect(chunks.single.content, 'hello');
    expect(chunks.single.finishReason, 'stop');
  });

  test('double usage counters preserve content and usage', () async {
    stubSseResponse({
      'choices': [
        {
          'delta': {'content': 'hello'},
        },
      ],
      'usage': {
        'prompt_tokens': 12.0,
        'completion_tokens': 3.0,
        'total_tokens': 15.0,
      },
    });
    final chunks = await collectStream();
    expect(chunks, hasLength(1));
    expect(chunks.single.content, 'hello');
    expect(chunks.single.usage?.promptTokens, 12);
    expect(chunks.single.usage?.completionTokens, 3);
    expect(chunks.single.usage?.totalTokens, 15);
  });

  test('malformed content after text fails the stream', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    stubSseResponse(
      {},
      rawSse:
          ': keep-alive\n\n'
          'data:\n\n'
          'data: ping\n\n'
          'data: {"choices":[{"delta":{"content":"before"}}]}\n\n'
          'data: {broken json}\n\n'
          'data: [DONE]\n\n',
    );
    final received = <String?>[];

    await expectLater(
      service
          .streamMessage(
            modelId: 'local-model',
            messages: const [
              {'role': 'user', 'content': 'hello'},
            ],
          )
          .map((chunk) {
            received.add(chunk.content);
            return chunk;
          })
          .toList(),
      throwsA(
        isA<SelfHostedException>().having(
          (error) => error.errorCode,
          'errorCode',
          AppErrorCode.providerApiError,
        ),
      ),
    );
    expect(received, ['before']);
    expect(
      logs,
      contains(
        allOf(
          contains('operation=self_hosted_stream_chunk'),
          contains('reason=malformed_stream_chunk'),
          contains('errorCode=provider_api_error'),
        ),
      ),
    );
  });

  for (final badValue in ['"NaN"', '1e999', '-1e999', '-1', '1000000001']) {
    for (final field in [
      'prompt_tokens',
      'completion_tokens',
      'total_tokens',
    ]) {
      test('invalid usage $badValue in $field preserves content', () async {
        stubSseResponse(
          {},
          rawJson:
              '''
          {"choices":[{"delta":{"content":"hello"}}],
           "usage":{"prompt_tokens":${field == 'prompt_tokens' ? badValue : '12'},
                    "completion_tokens":${field == 'completion_tokens' ? badValue : '3'},
                    "total_tokens":${field == 'total_tokens' ? badValue : '15'}}}
        ''',
        );
        final chunks = await collectStream();
        expect(chunks, hasLength(1));
        expect(chunks.single.content, 'hello');
        final usage = chunks.single.usage!;
        expect(usage.promptTokens, field == 'prompt_tokens' ? 0 : 12);
        expect(usage.completionTokens, field == 'completion_tokens' ? 0 : 3);
        expect(usage.totalTokens, field == 'total_tokens' ? 0 : 15);
      });
    }
  }

  for (final finishReason in [null, 'stop']) {
    test('null delta keeps usage with finish reason $finishReason', () async {
      stubSseResponse({
        'choices': [
          {'delta': null, 'finish_reason': finishReason},
        ],
        'usage': {
          'prompt_tokens': 12,
          'completion_tokens': 3,
          'total_tokens': 15,
        },
      });
      final chunks = await collectStream();
      expect(chunks, hasLength(1));
      expect(chunks.single.usage?.promptTokens, 12);
      expect(chunks.single.usage?.completionTokens, 3);
      expect(chunks.single.finishReason, finishReason);
    });
  }

  test('null delta rejects an empty tool cohort and retains usage', () async {
    stubSseResponse({
      'choices': [
        {'delta': null, 'finish_reason': 'tool_calls'},
      ],
      'usage': {
        'prompt_tokens': 12,
        'completion_tokens': 3,
        'total_tokens': 15,
      },
    });
    final chunks = <StreamingChunk>[];
    await expectLater(
      service
          .streamMessage(
            modelId: 'local-model',
            messages: const [
              {'role': 'user', 'content': 'hello'},
            ],
          )
          .map((chunk) {
            chunks.add(chunk);
            return chunk;
          })
          .toList(),
      throwsA(isA<Exception>()),
    );
    expect(chunks, hasLength(1));
    expect(chunks.single.usage?.promptTokens, 12);
    expect(chunks.single.usage?.completionTokens, 3);
    expect(chunks.single.toolCalls, isNull);
    expect(chunks.single.finishReason, isNull);
  });

  for (final emptyChoices in [true, false]) {
    test('usage survives empty or absent choices ($emptyChoices)', () async {
      stubSseResponse({
        if (emptyChoices) 'choices': [],
        'usage': {
          'prompt_tokens': 12,
          'completion_tokens': 3,
          'total_tokens': 15,
        },
      });
      final chunks = await collectStream();
      expect(chunks, hasLength(1));
      expect(chunks.single.usage?.promptTokens, 12);
      expect(chunks.single.usage?.completionTokens, 3);
      expect(chunks.single.usage?.totalTokens, 15);
    });
  }
}
