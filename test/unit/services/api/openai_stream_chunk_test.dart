// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/api/openai_service.dart';

class MockDio extends Mock implements Dio {
  @override
  HttpClientAdapter httpClientAdapter = Dio().httpClientAdapter;

  @override
  BaseOptions options = BaseOptions();

  @override
  Interceptors get interceptors => Interceptors();
}

void main() {
  setUpAll(() => registerFallbackValue(Options()));

  test('malformed content after text fails the stream', () async {
    final dio = MockDio();
    final service = OpenAIService(apiKey: 'test-key', dio: dio);
    when(
      () => dio.post<ResponseBody>(
        any(),
        data: any(named: 'data'),
        options: any(named: 'options'),
        cancelToken: any(named: 'cancelToken'),
      ),
    ).thenAnswer(
      (_) async => Response<ResponseBody>(
        requestOptions: RequestOptions(path: '/chat/completions'),
        data: ResponseBody(
          Stream<Uint8List>.value(
            Uint8List.fromList(
              utf8.encode(
                ': keep-alive\n\n'
                'data:\n\n'
                'data: ping\n\n'
                'data: {"choices":[{"delta":{"content":"before"}}]}\n\n'
                'data: {broken json}\n\n'
                'data: [DONE]\n\n',
              ),
            ),
          ),
          200,
          headers: {
            'content-type': ['text/event-stream'],
          },
        ),
        statusCode: 200,
      ),
    );
    final received = <String?>[];

    await expectLater(
      service
          .streamMessage(
            modelId: 'gpt-test',
            messages: const [OpenAIChatMessage(role: 'user', content: 'hello')],
          )
          .map((chunk) {
            received.add(chunk.content);
            return chunk;
          })
          .toList(),
      throwsA(
        isA<OpenAIException>().having(
          (error) => error.errorCode,
          'errorCode',
          AppErrorCode.providerApiError,
        ),
      ),
    );
    expect(received, ['before']);
  });
}
