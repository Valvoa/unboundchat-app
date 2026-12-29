// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/runtime/provider/model_attempt_stream.dart';
import 'package:unboundchat/services/agent/runtime/provider/model_attempt_trace.dart';
import 'package:unboundchat/services/api/gemini_service.dart';
import 'package:unboundchat/services/api/openai_service.dart';
import 'package:unboundchat/services/api/self_hosted_service.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';

class _Reply implements HttpClientAdapter {
  _Reply(this.status, this.body, {this.sse = false});
  final int status;
  final Object body;
  final bool sse;
  int calls = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    calls++;
    return ResponseBody.fromString(
      sse ? 'data: ${jsonEncode(body)}\n\ndata: [DONE]\n\n' : jsonEncode(body),
      status,
      headers: {
        Headers.contentTypeHeader: [
          sse ? 'text/event-stream' : 'application/json',
        ],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

Stream<StreamingChunk> _stream(String provider, Dio dio) => switch (provider) {
  'openai' => OpenAIService(
    apiKey: 'synthetic',
    dio: dio,
  ).streamMessage(modelId: 'gpt-4o', messages: const []),
  'gemini' => GeminiService(
    apiKey: 'synthetic',
    dio: dio,
  ).streamMessage(modelId: 'gemini-test', messages: const []),
  _ => SelfHostedService(
    baseUrl: 'https://local.invalid/v1',
    dio: dio,
  ).streamMessage(modelId: 'local-test', messages: const []),
};

void main() {
  test('cancellation wins over a nested network error', () {
    expect(
      modelFaultCode(
        DioException(
          requestOptions: RequestOptions(path: '/synthetic'),
          type: DioExceptionType.cancel,
          error: const SocketException('synthetic cancellation reason'),
        ),
      ),
      'cancelled',
    );
  });
  for (final provider in ['openai', 'gemini', 'self_hosted']) {
    for (final (status, fault) in [
      (400, 'http_400'),
      (401, 'http_401'),
      (403, 'http_403'),
      (404, 'http_404'),
      (429, 'http_429'),
      (500, 'http_5xx'),
      (503, 'http_5xx'),
    ]) {
      test('$provider preserves HTTP $status in the attempt', () async {
        final adapter = _Reply(status, {
          'error': {'message': 'synthetic'},
        });
        final dio = Dio()..httpClientAdapter = adapter;
        addTearDown(() => dio.close(force: true));
        await expectLater(
          modelAttemptStream(
            () => _stream(provider, dio),
            cancelToken: CancelToken(),
            cancelled: Completer<void>().future,
          ).drain<void>(),
          throwsA(
            predicate<Object>(
              (e) => modelFaultCode(e) == fault,
              'fault is $fault',
            ),
          ),
        );
        expect(adapter.calls, 1, reason: 'The attempt owner controls retries');
      });
    }
  }

  for (final provider in ['openai', 'gemini', 'self_hosted']) {
    for (final (status, fault) in [(408, 'http_4xx'), (504, 'http_5xx')]) {
      test('$provider HTTP $status retains timeout outcome', () async {
        final dio = Dio()..httpClientAdapter = _Reply(status, {});
        addTearDown(() => dio.close(force: true));
        await expectLater(
          modelAttemptStream(
            () => _stream(provider, dio),
            cancelToken: CancelToken(),
            cancelled: Completer<void>().future,
          ).drain<void>(),
          throwsA(
            isA<Object>()
                .having((e) => (e as dynamic).statusCode, 'status', status)
                .having(modelFaultCode, 'fault', fault)
                .having(isModelAttemptTimeout, 'timeout', isTrue),
          ),
        );
      });
    }
  }

  test('OpenAI send timeout stays a timeout', () async {
    final dio = Dio()
      ..interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) => handler.reject(
            DioException(
              requestOptions: options,
              type: DioExceptionType.sendTimeout,
            ),
          ),
        ),
      );
    addTearDown(() => dio.close(force: true));
    await expectLater(
      _stream('openai', dio).drain<void>(),
      throwsA(
        isA<OpenAIException>().having(modelFaultCode, 'fault', 'timeout'),
      ),
    );
  });

  for (final provider in ['openai', 'self_hosted']) {
    for (final streamed in [false, true]) {
      for (final (code, status, fault) in [
        ('insufficient_quota', 429, 'quota_exhausted'),
        ('context_length_exceeded', 400, 'model_context_overflow'),
        ('rate_limit_exceeded', 429, 'http_429'),
      ]) {
        test(
          '$provider keeps $code from ${streamed ? 'SSE' : 'HTTP'} error',
          () async {
            final adapter = _Reply(streamed ? 200 : status, {
              'error': {'message': 'synthetic', 'code': code},
            }, sse: streamed);
            final dio = Dio()..httpClientAdapter = adapter;
            addTearDown(() => dio.close(force: true));
            final expected = streamed && fault == 'http_429'
                ? 'rate_limited'
                : fault;
            await expectLater(
              _stream(provider, dio).drain<void>(),
              throwsA(
                (provider == 'openai'
                        ? isA<OpenAIException>()
                        : isA<SelfHostedException>())
                    .having(
                      (e) => (e as dynamic).providerCode,
                      'provider code',
                      code,
                    )
                    .having(
                      (e) => (e as dynamic).statusCode,
                      'status',
                      streamed ? null : status,
                    )
                    .having(modelFaultCode, 'fault', expected),
              ),
            );
          },
        );
      }
    }
  }

  for (final status in [401, 403, 404]) {
    test('Gemini keeps streamed error status $status', () async {
      final dio = Dio()
        ..httpClientAdapter = _Reply(200, {
          'error': {'code': status, 'message': 'synthetic'},
        }, sse: true);
      addTearDown(() => dio.close(force: true));
      await expectLater(
        _stream('gemini', dio).drain<void>(),
        throwsA(predicate<Object>((e) => modelFaultCode(e) == 'http_$status')),
      );
    });
  }

  test('Gemini streamed HTTP body keeps context-overflow cause', () async {
    final dio = Dio()
      ..httpClientAdapter = _Reply(400, {
        'error': {'message': 'The request exceeds the context window'},
      });
    addTearDown(() => dio.close(force: true));
    await expectLater(
      _stream('gemini', dio).drain<void>(),
      throwsA(
        isA<GeminiException>().having(
          modelFaultCode,
          'fault',
          'model_context_overflow',
        ),
      ),
    );
  });

  test('OpenAI reasoning token usage reaches the attempt owner', () async {
    final dio = Dio()
      ..httpClientAdapter = _Reply(200, {
        'choices': [],
        'usage': {
          'prompt_tokens': 12,
          'completion_tokens': 8,
          'completion_tokens_details': {'reasoning_tokens': 5},
        },
      }, sse: true);
    addTearDown(() => dio.close(force: true));
    int? reasoning;
    await modelAttemptStream(
      () => _stream('openai', dio),
      cancelToken: CancelToken(),
      cancelled: Completer<void>().future,
      onReasoningTokens: (count) => reasoning = count,
    ).drain<void>();
    expect(reasoning, 5);
  });
}
