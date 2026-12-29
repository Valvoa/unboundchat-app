// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/chat/domain/ai_safety_policy.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart'
    as analytics;
import 'package:unboundchat/services/api/api_logging_interceptor.dart';
import 'package:unboundchat/services/api/openrouter/audio_speech.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';

final class _SpeechRefusalAdapter implements HttpClientAdapter {
  _SpeechRefusalAdapter(this.status, this.body);

  final int status;
  final String body;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => ResponseBody.fromString(body, status);

  @override
  void close({bool force = false}) {}
}

class _MockDio extends Mock implements Dio {
  @override
  HttpClientAdapter httpClientAdapter = Dio().httpClientAdapter;

  @override
  BaseOptions options = BaseOptions();

  @override
  Interceptors get interceptors => Interceptors();
}

class _CapturingAnalyticsService extends analytics.AnalyticsService {
  final remotePayloads = <Map<String, Object?>>[];

  @override
  Future<void> logEvent(
    String eventName, {
    analytics.LogLevel level = analytics.LogLevel.info,
    Map<String, dynamic>? extraData,
    Map<String, LogValue>? fields,
    String? errorCode,
    String? stackDigest,
    String? sessionId,
  }) {
    remotePayloads.add({
      'event': eventName,
      'level': level.name,
      'extra_data': extraData,
      'fields': fields,
      'error_code': errorCode,
      'stack_digest': stackDigest,
      'session_id': sessionId,
    });
    return Future.value();
  }
}

void main() {
  setUpAll(() {
    registerFallbackValue(Options());
  });

  tearDown(AppLogger.instance.clearRemoteSink);

  const providerDetail = 'private provider detail';
  const keyRefusal =
      '{"error":{"code":"invalid_api_key","message":"$providerDetail"}}';

  for (final (name, status, body, code, reason) in [
    ('empty 403', 403, '', AppErrorCode.providerApiError, 'http_access_denied'),
    (
      'unknown 403',
      403,
      providerDetail,
      AppErrorCode.providerApiError,
      'http_access_denied',
    ),
    for (final status in [401, 403])
      (
        'confirmed key refusal ($status)',
        status,
        keyRefusal,
        AppErrorCode.providerAuthenticationFailed,
        'provider_key_rejected',
      ),
  ]) {
    test('speech reports one terminal failure for $name', () async {
      final dio = Dio(BaseOptions(baseUrl: 'https://openrouter.ai/api/v1'))
        ..httpClientAdapter = _SpeechRefusalAdapter(status, body)
        ..interceptors.add(ApiLoggingInterceptor());
      addTearDown(() => dio.close(force: true));
      final analytics = _CapturingAnalyticsService();
      AppLogger.instance.installRemoteSink(analytics);
      var refusals = 0;

      expect(
        await requestSpeech(
          dio: dio,
          text: 'speech',
          modelId: 'fixture',
          onRefused: () => refusals++,
        ),
        isNull,
      );

      // The single-subscription body is still read once by the classifier
      // (the key-refusal reason below); the refusal signal uses the status.
      expect(refusals, status == 403 ? 1 : 0);
      final events = analytics.remotePayloads;
      final failures = events.where(
        (row) => row['event'] == LogEvents.apiProviderFailed.id,
      );
      expect(failures, hasLength(1));
      expect(
        events.where((row) => row['event'] == LogEvents.apiProviderDegraded.id),
        hasLength(1),
      );
      final terminal = failures.single;
      final fields = terminal['fields'] as Map<String, LogValue>;
      expect(fields['operation']?.encoded, 'speech_request');
      expect(terminal['error_code'], code);
      expect(fields['reason']?.encoded, reason);
      expect(events.toString(), isNot(contains(providerDetail)));
    });
  }

  for (final (status, expectedRefusals) in [(403, 1), (500, 0)]) {
    test(
      'generateSpeech reports a refusal only for HTTP 403 ($status)',
      () async {
        final dio = _MockDio();
        final service = OpenRouterService(apiKey: 'test-key', dio: dio);
        final requestOptions = RequestOptions(path: '/chat/completions');
        when(
          () => dio.post<ResponseBody>(
            any(),
            data: any(named: 'data'),
            options: any(named: 'options'),
          ),
        ).thenThrow(
          DioException(
            requestOptions: requestOptions,
            type: DioExceptionType.badResponse,
            response: Response<ResponseBody>(
              requestOptions: requestOptions,
              statusCode: status,
            ),
          ),
        );
        var refusals = 0;

        final result = await service.generateSpeech(
          text: 'speech',
          modelId: 'openai/gpt-audio',
          onRefused: () => refusals++,
        );

        expect(result, isNull);
        expect(refusals, expectedRefusals);
      },
    );
  }

  test(
    'streamed speech error is classified as a provider API failure',
    () async {
      final dio = _MockDio();
      final service = OpenRouterService(apiKey: 'test-key', dio: dio);
      final analytics = _CapturingAnalyticsService();
      AppLogger.instance.installRemoteSink(analytics);
      const privateSpeechContent = 'private speech content';
      final errorEvent = jsonEncode({
        'error': {'message': 'upstream failed'},
      });
      when(
        () => dio.post<ResponseBody>(
          any(),
          data: any(named: 'data'),
          options: any(named: 'options'),
        ),
      ).thenAnswer(
        (_) async => Response<ResponseBody>(
          requestOptions: RequestOptions(path: '/chat/completions'),
          data: ResponseBody(
            Stream.value(
              Uint8List.fromList(utf8.encode('data: $errorEvent\n\n')),
            ),
            200,
          ),
          statusCode: 200,
        ),
      );

      final result = await service.generateSpeech(
        text: privateSpeechContent,
        modelId: 'openai/gpt-audio',
      );

      final body =
          jsonDecode(
                verify(
                      () => dio.post<ResponseBody>(
                        any(),
                        data: captureAny(named: 'data'),
                        options: any(named: 'options'),
                      ),
                    ).captured.single
                    as String,
              )
              as Map<String, dynamic>;
      final messages = body['messages'] as List;
      expect(
        messages.any(
          (message) =>
              message['role'] == 'system' &&
              message['content'] == aiSafetySystemPrompt,
        ),
        includeAiSafetyPolicy,
      );

      expect(result, isNull);
      expect(analytics.remotePayloads, hasLength(1));
      expect(
        analytics.remotePayloads.single['error_code'],
        AppErrorCode.providerApiError,
      );
      expect(
        analytics.remotePayloads.toString(),
        isNot(contains(privateSpeechContent)),
      );
    },
  );
}
