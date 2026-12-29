// SPDX-License-Identifier: MIT
import 'dart:typed_data';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_errors.dart';

class _MockDio extends Mock implements Dio {
  @override
  HttpClientAdapter httpClientAdapter = Dio().httpClientAdapter;

  @override
  BaseOptions options = BaseOptions();

  @override
  Interceptors get interceptors => Interceptors();
}

void main() {
  for (final freeTier in [false, true]) {
    for (final status in [401, 403]) {
      test('authentication copy for freeTier=$freeTier status=$status', () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final dio = _MockDio();
        when(
          () => dio.post<ResponseBody>(
            any(),
            data: any(named: 'data'),
            options: any(named: 'options'),
          ),
        ).thenThrow(
          _responseError(status: status, data: {'error': 'fake refusal'}),
        );
        final service = freeTier
            ? OpenRouterService.freeTier(deviceId: 'fake-device', dio: dio)
            : OpenRouterService(apiKey: 'fake-own-provider-key', dio: dio);
        await expectLater(
          service
              .streamMessage(
                modelId: 'fixture/cheap',
                messages: const [ChatMessage(role: 'user', content: 'hello')],
              )
              .drain<void>(),
          throwsA(
            isA<OpenRouterException>().having(
              (e) => e.userMessage,
              'copy',
              freeTier
                  ? 'The free service could not verify this app version. Update the app, or add your own API key in Settings.'
                  : 'Invalid API key. Please check your API key in settings.',
            ),
          ),
        );
        expect(
          logs.join('\n'),
          contains('errorCode=provider_authentication_failed'),
        );
        if (freeTier) {
          expect(logs.join('\n'), contains('reason=app_verification_failed'));
        }
      });
    }
  }

  for (final freeTier in [false, true]) {
    for (final status in [401, 403]) {
      test(
        'streamed authentication copy for freeTier=$freeTier status=$status',
        () async {
          final logs = <String>[];
          AppLogger.instance.installSessionSink(logs.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          final dio = _MockDio();
          when(
            () => dio.post<ResponseBody>(
              any(),
              data: any(named: 'data'),
              options: any(named: 'options'),
            ),
          ).thenAnswer(
            (_) async => Response(
              requestOptions: RequestOptions(path: '/chat/completions'),
              data: ResponseBody.fromString(
                'data: {"error":{"message":"fake refusal","code":$status}}\n\n',
                200,
                headers: {
                  'content-type': ['text/event-stream'],
                },
              ),
            ),
          );
          final service = freeTier
              ? OpenRouterService.freeTier(deviceId: 'fake-device', dio: dio)
              : OpenRouterService(apiKey: 'fake-own-provider-key', dio: dio);
          await expectLater(
            service
                .streamMessage(
                  modelId: 'fixture/cheap',
                  messages: const [ChatMessage(role: 'user', content: 'hello')],
                )
                .drain<void>(),
            throwsA(
              isA<OpenRouterException>().having(
                (e) => e.userMessage,
                'copy',
                freeTier
                    ? 'The free service could not verify this app version. Update the app, or add your own API key in Settings.'
                    : 'Invalid API key. Please check your API key in settings.',
              ),
            ),
          );
          expect(
            logs.join('\n'),
            contains('errorCode=provider_authentication_failed'),
          );
          if (freeTier) {
            expect(logs.join('\n'), contains('reason=app_verification_failed'));
          }
        },
      );
    }
  }

  test('400 keeps the proxy code and safe reason in exported diagnostics', () {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final error = handleOpenRouterDioError(
      _responseError(
        status: 400,
        data: {
          'error': 'private-canary',
          'code': 'free_tier_bad_request',
          'reason': 'messages_invalid',
        },
      ),
    );
    expect(error.code, 'free_tier_bad_request');
    expect(error.errorCode, 'provider_free_tier_bad_request');
    expect(
      error.userMessage,
      'The free tier is temporarily unavailable. Please try again later.',
    );
    expect(logs.join('\n'), contains('reason=messages_invalid'));
    expect(
      logs.join('\n'),
      contains('errorCode=provider_free_tier_bad_request'),
    );
    expect(logs.join('\n'), isNot(contains('private-canary')));
  });

  test('untrusted proxy reasons stay out of logs', () {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    handleOpenRouterDioError(
      _responseError(
        status: 400,
        data: {'code': 'free_tier_bad_request', 'reason': 'private-canary'},
      ),
    );
    expect(logs.join('\n'), isNot(contains('private-canary')));
  });

  for (final status in [400, 403, 413]) {
    test(
      'free-tier rejection $status is logged once and never retried',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final dio = _MockDio();
        when(
          () => dio.post<ResponseBody>(
            any(),
            data: any(named: 'data'),
            options: any(named: 'options'),
          ),
        ).thenThrow(
          _responseError(
            status: status,
            data: {
              'code': 'free_tier_bad_request',
              'reason': status == 403
                  ? 'model_unavailable'
                  : 'messages_invalid',
            },
          ),
        );
        final service = OpenRouterService.freeTier(
          deviceId: '11111111-1111-4111-8111-111111111111',
          admissionToken: 'a' * 43,
          dio: dio,
        );
        await expectLater(
          service
              .streamMessage(
                modelId: 'fixture/cheap',
                messages: const [ChatMessage(role: 'user', content: 'hello')],
              )
              .drain<void>(),
          throwsA(
            isA<OpenRouterException>().having(
              (error) => error.errorCode,
              'stable code',
              status == 403
                  ? 'provider_model_not_found'
                  : 'provider_free_tier_bad_request',
            ),
          ),
        );
        verify(
          () => dio.post<ResponseBody>(
            any(),
            data: any(named: 'data'),
            options: any(named: 'options'),
          ),
        ).called(1);
        expect(
          logs.where(
            (line) =>
                line.contains('event=api.provider.failed') &&
                line.contains('operation=message_stream'),
          ),
          hasLength(1),
        );
        expect(logs.join('\n'), contains('retryable=false'));
      },
    );
  }

  test(
    'free-tier moderation refusal asks the user to modify the message',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final error = await handleOpenRouterDioErrorAsync(
        _responseError(
          status: 400,
          data: ResponseBody.fromString(
            jsonEncode({
              'error': 'Request declined by moderation',
              'code': 'content_policy_violation',
              'reason': 'upstream_forbidden',
              'reason_detail': 'status_403',
            }),
            400,
          ),
        ),
        freeTier: true,
      );
      expect(error.errorCode, AppErrorCode.providerContentPolicyViolation);
      expect(error.isFreeTierAuthFailure, isFalse);
      expect(error.userMessage, contains('modify your message'));
      expect(
        logs,
        contains(
          allOf(
            contains('event=api.provider.degraded'),
            contains('operation=error_response'),
            contains('errorCode=provider_content_policy_violation'),
          ),
        ),
      );
    },
  );

  group('free-tier proxy error mapping', () {
    for (final testCase in <({int status, String proxyCode, String expectedMessage})>[
      (
        status: 402,
        proxyCode: ApiErrorCode.freeTierExhausted,
        expectedMessage:
            'Your free messages are used up. Add your own API key to continue.',
      ),
      (
        status: 429,
        proxyCode: ApiErrorCode.freeTierBusy,
        expectedMessage:
            'The free tier is finishing another request. Please try again in a moment.',
      ),
      (
        status: 429,
        proxyCode: ApiErrorCode.freeTierClientLimit,
        expectedMessage:
            'Free access is temporarily unavailable on this network.',
      ),
      (
        status: 429,
        proxyCode: ApiErrorCode.freeTierNamingLimit,
        expectedMessage:
            'The AI service is temporarily unavailable. Please try again later.',
      ),
      (
        status: 503,
        proxyCode: ApiErrorCode.freeTierUnavailable,
        expectedMessage:
            'The free tier is temporarily unavailable. Please try again later.',
      ),
    ]) {
      test('maps ${testCase.proxyCode}', () {
        final exception = handleOpenRouterDioError(
          _responseError(
            status: testCase.status,
            data: {
              'error': 'Proxy detail must not determine the stable mapping',
              'code': testCase.proxyCode,
            },
          ),
        );

        expect(exception.code, testCase.proxyCode);
        expect(exception.userMessage, testCase.expectedMessage);
        expect(exception.statusCode, testCase.status);
      });
    }

    test('also reads a stable code nested in an error object', () {
      final exception = handleOpenRouterDioError(
        _responseError(
          status: 402,
          data: {
            'error': {
              'message': 'Free tier exhausted',
              'code': ApiErrorCode.freeTierExhausted,
            },
          },
        ),
      );

      expect(exception.code, ApiErrorCode.freeTierExhausted);
    });

    test('preserves legacy status mapping when code is absent', () {
      final cases = <(int, String)>[
        (402, ApiErrorCode.paymentRequired),
        (429, ApiErrorCode.rateLimit),
        (503, ApiErrorCode.serviceUnavailable),
      ];

      for (final (status, expectedCode) in cases) {
        final exception = handleOpenRouterDioError(
          _responseError(status: status, data: {'error': 'Legacy response'}),
        );
        expect(exception.code, expectedCode);
      }
    });
  });

  test('free_tier_client_limit is not retried by streamMessage', () async {
    final dio = _MockDio();
    when(
      () => dio.post<ResponseBody>(
        any(),
        data: any(named: 'data'),
        options: any(named: 'options'),
      ),
    ).thenThrow(
      _responseError(
        status: 429,
        data: {
          'error': 'Free tier temporarily unavailable for this client',
          'code': ApiErrorCode.freeTierClientLimit,
        },
      ),
    );
    final service = OpenRouterService(apiKey: 'test-key', dio: dio);

    Object? caught;
    try {
      await service
          .streamMessage(
            modelId: 'openai/gpt-4o',
            messages: const [ChatMessage(role: 'user', content: 'hello')],
          )
          .drain<void>();
    } catch (error) {
      caught = error;
    }

    expect(caught, isA<OpenRouterException>());
    expect(
      (caught! as OpenRouterException).code,
      ApiErrorCode.freeTierClientLimit,
    );
    verify(
      () => dio.post<ResponseBody>(
        any(),
        data: any(named: 'data'),
        options: any(named: 'options'),
      ),
    ).called(1);
  });

  test('free_tier_naming_limit is not retried by streamMessage', () async {
    final dio = _MockDio();
    when(
      () => dio.post<ResponseBody>(
        any(),
        data: any(named: 'data'),
        options: any(named: 'options'),
      ),
    ).thenThrow(
      _responseError(
        status: 429,
        data: {
          'error': 'Free-tier naming is temporarily capped',
          'code': ApiErrorCode.freeTierNamingLimit,
        },
      ),
    );
    final service = OpenRouterService(apiKey: 'test-key', dio: dio);

    Object? caught;
    try {
      await service
          .streamMessage(
            modelId: 'openai/gpt-4o',
            messages: const [ChatMessage(role: 'user', content: 'hello')],
          )
          .drain<void>();
    } catch (error) {
      caught = error;
    }

    expect(caught, isA<OpenRouterException>());
    expect(
      (caught! as OpenRouterException).code,
      ApiErrorCode.freeTierNamingLimit,
    );
    verify(
      () => dio.post<ResponseBody>(
        any(),
        data: any(named: 'data'),
        options: any(named: 'options'),
      ),
    ).called(1);
  });

  test('free_tier_busy is retried by streamMessage', () async {
    final dio = _MockDio();
    var attempts = 0;
    // Posts and requested back-offs in call order; the back-off is recorded
    // instead of waited, so the test never sleeps on the real clock.
    final calls = <Object>[];
    when(
      () => dio.post<ResponseBody>(
        any(),
        data: any(named: 'data'),
        options: any(named: 'options'),
      ),
    ).thenAnswer((_) async {
      attempts++;
      calls.add('post $attempts');
      if (attempts == 1) {
        throw _responseError(
          status: 429,
          data: {
            'error': 'Another request still holds the free-tier budget',
            'code': ApiErrorCode.freeTierBusy,
          },
        );
      }
      return Response<ResponseBody>(
        requestOptions: RequestOptions(path: '/chat/completions'),
        statusCode: 200,
        data: ResponseBody(
          Stream.value(Uint8List.fromList(utf8.encode('data: [DONE]\n\n'))),
          200,
          headers: {
            'content-type': ['text/event-stream'],
          },
        ),
      );
    });
    final service = OpenRouterService(
      apiKey: 'test-key',
      dio: dio,
      retryDelay: (duration) async => calls.add(duration),
    );

    await service
        .streamMessage(
          modelId: 'openai/gpt-4o',
          messages: const [ChatMessage(role: 'user', content: 'hello')],
        )
        .drain<void>();

    expect(attempts, 2);
    expect(calls, ['post 1', const Duration(seconds: 3), 'post 2']);
  });
}

DioException _responseError({required int status, required Object data}) {
  final request = RequestOptions(path: '/chat/completions');
  return DioException(
    requestOptions: request,
    response: Response<dynamic>(
      requestOptions: request,
      statusCode: status,
      data: data,
    ),
    type: DioExceptionType.badResponse,
  );
}
