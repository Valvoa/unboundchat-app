// SPDX-License-Identifier: MIT
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/api/gemini_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

final class _UnavailableProviderAdapter implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    return ResponseBody.fromString(
      '{"error":{"message":"SECRET_PROVIDER_DETAIL"}}',
      503,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  test('Gemini model-list handler emits classified failure event', () async {
    final lines = <String>[];
    final logger = AppLogger.instance;
    logger.installSessionSink(lines.add);
    addTearDown(logger.clearSessionSink);

    final dio = Dio()..httpClientAdapter = _UnavailableProviderAdapter();
    final service = GeminiService(apiKey: 'SECRET_API_KEY', dio: dio);

    await expectLater(
      service.getModels(),
      throwsA(
        isA<GeminiException>().having(
          (error) => error.errorCode,
          'errorCode',
          'provider_service_unavailable',
        ),
      ),
    );

    final eventLine = lines.singleWhere(
      (line) => line.contains('event=${LogEvents.apiProviderFailed.id}'),
    );
    expect(
      eventLine,
      contains(
        'operation=gemini_model_list provider=gemini statusCode=503 '
        'dioType=bad_response '
        'errorCode=provider_service_unavailable '
        'providerCode=service_error errorType=ApplicationError',
      ),
    );
    expect(eventLine, isNot(contains('SECRET_API_KEY')));
    expect(eventLine, isNot(contains('SECRET_PROVIDER_DETAIL')));
  });
}
