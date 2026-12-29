// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/api/gemini_service.dart';
import 'package:unboundchat/services/api/openai_service.dart';
import 'package:unboundchat/services/api/self_hosted_service.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_errors.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/failure_diagnosis.dart';

class _Rejected implements HttpClientAdapter {
  _Rejected(this.status, this.body);
  final int status;
  final Object body;
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => ResponseBody.fromString(
    jsonEncode(body),
    status,
    headers: {
      Headers.contentTypeHeader: ['application/json'],
    },
  );
  @override
  void close({bool force = false}) {}
}

const _googleKeyError = {
  'error': {
    'code': 400,
    'message': 'API key not valid. Please pass a valid API key.',
    'status': 'INVALID_ARGUMENT',
    'details': [
      {
        '@type': 'type.googleapis.com/google.rpc.ErrorInfo',
        'reason': 'API_KEY_INVALID',
        'domain': 'googleapis.com',
      },
    ],
  },
};
const _openaiKeyError = {
  'error': {
    'message': 'Incorrect API key provided: SYNTHETIC_PRIVATE_CANARY',
    'type': 'invalid_request_error',
    'code': 'invalid_api_key',
  },
};

void main() {
  test(
    'Gemini chat uses the same explicit key diagnosis as its catalog',
    () async {
      final dio = Dio()..httpClientAdapter = _Rejected(400, _googleKeyError);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final service = GeminiService(apiKey: 'synthetic', dio: dio);
      await expectLater(
        service.sendMessage(
          modelId: 'gemini-test',
          messages: const [
            GeminiChatMessage(
              role: 'user',
              content: 'SYNTHETIC_CONTENT_CANARY',
            ),
          ],
        ),
        throwsA(
          isA<GeminiException>().having(
            (e) => e.errorCode,
            'code',
            AppErrorCode.providerAuthenticationFailed,
          ),
        ),
      );
      expect(logs.join(), contains('event=api.provider.failed'));
      expect(logs.join(), contains('errorCode=provider_authentication_failed'));
      expect(logs.join(), isNot(contains('SYNTHETIC_CONTENT_CANARY')));
    },
  );
  for (final body in [
    {
      'error': {
        'code': 'invalid_request_error',
        'message': 'Invalid API key format in model input',
      },
    },
    {
      'error': {'status': 'INVALID_ARGUMENT', 'message': 'Model not found'},
    },
    {
      'error': {
        'details': [
          {'reason': 'API_KEY_INVALID', 'domain': 'untrusted'},
        ],
      },
    },
  ]) {
    test(
      'HTTP 400 with no explicit credential discriminator remains invalid',
      () {
        final request = RequestOptions(path: '/models');
        expect(
          diagnoseFailure(
            DioException(
              requestOptions: request,
              type: DioExceptionType.badResponse,
              response: Response(
                requestOptions: request,
                statusCode: 400,
                data: body,
              ),
            ),
            fallbackCode: AppErrorCode.providerApiError,
          ).code,
          AppErrorCode.providerInvalidRequest,
        );
      },
    );
  }

  for (final status in [400, 401, 403, 404]) {
    for (final provider in ['gemini', 'openai', 'custom', 'openrouter']) {
      test('$provider catalog/key mapping HTTP $status', () async {
        final body = provider == 'gemini' ? _googleKeyError : _openaiKeyError;
        final dio = Dio()..httpClientAdapter = _Rejected(status, body);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        Object? caught;
        try {
          switch (provider) {
            case 'gemini':
              await GeminiService(apiKey: 'synthetic', dio: dio).getModels();
            case 'openai':
              await OpenAIService(apiKey: 'synthetic', dio: dio).getModels();
            case 'custom':
              await SelfHostedService(
                baseUrl: 'https://localhost/v1',
                dio: dio,
              ).getModels(endpointId: 'synthetic', endpointName: 'Synthetic');
            case 'openrouter':
              final request = RequestOptions(path: '/models');
              throw handleOpenRouterDioError(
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
          }
        } catch (error) {
          caught = error;
        }
        expect(caught, isA<LoggableError>());
        expect(
          (caught as LoggableError).errorCode,
          AppErrorCode.providerAuthenticationFailed,
        );
        expect(logs.join(), isNot(contains('SYNTHETIC_PRIVATE_CANARY')));
        if (provider != 'custom') {
          expect(
            logs.join(),
            contains('errorCode=provider_authentication_failed'),
          );
        }
      });
    }
    test('HTTP diagnostics recognize explicit key rejection $status', () {
      final request = RequestOptions(path: '/models');
      final error = DioException(
        requestOptions: request,
        type: DioExceptionType.badResponse,
        response: Response(
          requestOptions: request,
          statusCode: status,
          data: _googleKeyError,
        ),
      );
      expect(
        diagnoseFailure(
          error,
          fallbackCode: AppErrorCode.providerApiError,
        ).code,
        AppErrorCode.providerAuthenticationFailed,
      );
    });
  }
  test('Gemini genuine bad argument remains invalid request', () async {
    final dio = Dio()
      ..httpClientAdapter = _Rejected(400, {
        'error': {
          'code': 400,
          'status': 'INVALID_ARGUMENT',
          'message': 'Invalid value at generation_config.temperature',
        },
      });
    await expectLater(
      GeminiService(apiKey: 'synthetic', dio: dio).getModels(),
      throwsA(
        isA<GeminiException>().having(
          (e) => e.errorCode,
          'code',
          AppErrorCode.providerInvalidRequest,
        ),
      ),
    );
  });
  test('missing model after replacing a key remains model not found', () {
    expect(
      detectErrorCode('Model not found', 'model_not_found', 404),
      ApiErrorCode.modelNotFound,
    );
    expect(
      detectErrorCode('Invalid request', 'invalid_request_error', 400),
      ApiErrorCode.invalidRequest,
    );
  });
}
