// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/api/openai_service.dart';
import 'package:unboundchat/services/api/self_hosted_service.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/models/capability_error_classifier.dart';

/// Answers every request with [statusCode] and a streamed JSON [body], the
/// way a `ResponseType.stream` request sees a provider error.
final class _StreamedErrorAdapter implements HttpClientAdapter {
  _StreamedErrorAdapter(this.statusCode, this.body);

  final int statusCode;
  final Object body;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    return ResponseBody(
      Stream.value(Uint8List.fromList(utf8.encode(jsonEncode(body)))),
      statusCode,
      headers: {
        Headers.contentTypeHeader: ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  group('streamed provider errors keep the provider message', () {
    test('OpenAI', () async {
      const message =
          "Unsupported value: 'temperature' does not support 0.2 with this "
          'model.';
      final service = OpenAIService(
        apiKey: 'test-key',
        dio: Dio()
          ..httpClientAdapter = _StreamedErrorAdapter(400, {
            'error': {'message': message, 'type': 'invalid_request_error'},
          }),
      );

      await expectLater(
        service
            .streamMessage(
              modelId: 'o3',
              messages: const [OpenAIChatMessage(role: 'user', content: 'hi')],
            )
            .drain<void>(),
        throwsA(
          isA<OpenAIException>()
              .having((error) => error.message, 'message', message)
              .having((error) => error.code, 'code', 'api_error'),
        ),
      );
    });

    test('OpenAI keeps its status mapping for streamed 401s', () async {
      final service = OpenAIService(
        apiKey: 'test-key',
        dio: Dio()
          ..httpClientAdapter = _StreamedErrorAdapter(401, {
            'error': {'message': 'Incorrect API key provided'},
          }),
      );

      await expectLater(
        service
            .streamMessage(
              modelId: 'gpt-4o',
              messages: const [OpenAIChatMessage(role: 'user', content: 'hi')],
            )
            .drain<void>(),
        throwsA(
          isA<OpenAIException>().having(
            (error) => error.code,
            'code',
            'auth_error',
          ),
        ),
      );
    });

    for (final (name, body) in [
      ('Ollama', {'error': "model 'llama9' not found, try pulling it first"}),
      (
        'vLLM',
        {
          'object': 'error',
          'message': "model 'llama9' not found, try pulling it first",
          'type': 'NotFoundError',
        },
      ),
    ]) {
      test('self-hosted ($name)', () async {
        final service = SelfHostedService(
          baseUrl: 'https://llm.invalid/v1',
          endpointId: 'endpoint-1',
          dio: Dio()..httpClientAdapter = _StreamedErrorAdapter(400, body),
        );

        await expectLater(
          service
              .streamMessage(
                modelId: 'llama9',
                messages: const [
                  {'role': 'user', 'content': 'hello'},
                ],
              )
              .drain<void>(),
          throwsA(
            isA<SelfHostedException>().having(
              (error) => error.userMessage,
              'userMessage',
              "model 'llama9' not found, try pulling it first",
            ),
          ),
        );
      });
    }
  });

  test('a body stream that fails midway is restored with the bytes read, '
      'so a later reader never re-listens to the spent stream', () async {
    final controller = StreamController<Uint8List>();
    final response = Response<dynamic>(
      requestOptions: RequestOptions(path: '/x'),
      statusCode: 500,
      data: ResponseBody(controller.stream, 500),
    );
    controller
      ..add(Uint8List.fromList(utf8.encode('{"error":')))
      ..addError(const _StreamFailure());

    final first = await readBoundedErrorBody(
      response,
      onFailure: LogEvents.apiProviderDegraded,
    );
    final second = await readBoundedErrorBody(
      response,
      onFailure: LogEvents.apiProviderDegraded,
    );

    expect(first, '{"error":');
    expect(second, first);
    await controller.close();
  });
}

class _StreamFailure implements Exception {
  const _StreamFailure();
}
