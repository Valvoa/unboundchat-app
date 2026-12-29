// SPDX-License-Identifier: MIT
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/api/api_logging_interceptor.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_response_decoder.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import '../byoc/provider_fixtures.dart';

void main() {
  test('ZDR transport failure retains its cause and safe fallback', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final dio = Dio()
      ..httpClientAdapter = FixtureAdapter(
        (request) => throw DioException(
          requestOptions: request,
          type: DioExceptionType.connectionError,
          message: 'PRIVATE_CANARY',
        ),
      );
    addTearDown(() => dio.close(force: true));
    final service = OpenRouterService(apiKey: 'PRIVATE_TOKEN', dio: dio);
    expect(await service.getZdrModelIds(), isEmpty);
    expect(
      logs,
      contains(
        allOf(
          contains('operation=zdr_catalog'),
          contains('reason=transport_error'),
          contains('errorCode=provider_network_error'),
        ),
      ),
    );
    expect(logs.join(), isNot(contains('PRIVATE_')));
  });

  for (final entry in [
    (402, 'payment_required'),
    (429, 'rate_limit'),
    (500, 'service_unavailable'),
    (504, 'timeout'),
  ]) {
    test('streamed numeric ${entry.$1} retains its category', () {
      expect(
        () => OpenRouterResponseDecoder().decode({
          'error': {'code': entry.$1, 'message': 'upstream refused'},
        }),
        throwsA(
          isA<OpenRouterException>().having((e) => e.code, 'code', entry.$2),
        ),
      );
    });
  }

  test('no-credit chat stays visible and is logged as blocked', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final dio = Dio()
      ..httpClientAdapter = FixtureAdapter(
        (_) => reply({
          'error': {'message': 'upstream refused'},
        }, status: 402),
      );
    addTearDown(() => dio.close(force: true));
    final service = OpenRouterService(apiKey: 'PRIVATE_TOKEN', dio: dio);
    await expectLater(
      service
          .streamMessage(
            modelId: 'test/model',
            messages: const [
              ChatMessage(role: 'user', content: 'PRIVATE_CONTENT'),
            ],
          )
          .drain<void>(),
      throwsA(
        isA<OpenRouterException>()
            .having((e) => e.code, 'code', 'payment_required')
            .having(
              (e) => e.userMessage,
              'visible reason',
              contains('Insufficient credits'),
            ),
      ),
    );
    expect(
      logs,
      contains(
        allOf(
          contains('event=api.provider.blocked'),
          contains('reason=payment_required'),
          contains('errorCode=provider_payment_required'),
        ),
      ),
    );
    expect(logs.join(), isNot(contains('event=api.provider.failed')));
    expect(logs.join(), isNot(contains('PRIVATE_')));
  });

  for (final entry in [
    (402, 'blocked', 'provider_payment_required', 'http_payment_required'),
    (500, 'failed', 'provider_service_unavailable', 'http_server_error'),
  ]) {
    test(
      'speech HTTP ${entry.$1} has an accurate terminal diagnostic',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final dio = Dio()
          ..httpClientAdapter = FixtureAdapter(
            (_) => reply({'error': 'PRIVATE_CONTENT'}, status: entry.$1),
          );
        addTearDown(() => dio.close(force: true));
        final service = OpenRouterService(apiKey: 'PRIVATE_TOKEN', dio: dio);
        dio.interceptors.add(ApiLoggingInterceptor());
        expect(
          await service.generateSpeech(
            text: 'PRIVATE_CONTENT',
            modelId: 'test/model',
          ),
          isNull,
        );
        expect(
          logs,
          contains(
            allOf(
              contains('event=api.provider.${entry.$2}'),
              contains('reason=${entry.$4}'),
              contains('errorCode=${entry.$3}'),
            ),
          ),
        );
        expect(logs.join(), isNot(contains('PRIVATE_')));
        expect(
          logs.where((line) => line.contains('event=api.provider.failed')),
          hasLength(entry.$1 == 402 ? 0 : 1),
        );
      },
    );
  }
}
