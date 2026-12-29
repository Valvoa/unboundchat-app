// SPDX-License-Identifier: MIT
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/api/api_logging_interceptor.dart';
import 'package:unboundchat/services/api/self_hosted_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

final class _RejectedRequestAdapter implements HttpClientAdapter {
  const _RejectedRequestAdapter();

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    return ResponseBody.fromString(
      '{"error":"SECRET_RESPONSE_BODY"}',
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
  test('self-hosted failure emits one metadata diagnostics event', () async {
    final lines = <String>[];
    final logger = AppLogger.instance..installSessionSink(lines.add);
    addTearDown(logger.clearSessionSink);
    final dio = Dio()..httpClientAdapter = const _RejectedRequestAdapter();
    // attachTo is deliberately release-only; install the same interceptor
    // directly so this debug-mode test exercises its request lifecycle.
    dio.interceptors.add(ApiLoggingInterceptor());
    final service = SelfHostedService(
      baseUrl: 'https://self-hosted.example.test/v1',
      dio: dio,
    );

    await expectLater(
      service.getModels(endpointId: 'test', endpointName: 'Test'),
      throwsA(isA<SelfHostedException>()),
    );

    final eventLines = _apiFailureLines(lines);
    expect(eventLines, hasLength(1));
    expect(eventLines.single, contains('method=get'));
    expect(eventLines.single, contains('host=user_configured'));
    expect(eventLines.single, contains('path=self_hosted_models'));
    expect(eventLines.single, contains('statusCode=503'));
    expect(eventLines.single, matches(RegExp(r'elapsedMs=\d+')));
  });
}

List<String> _apiFailureLines(List<String> lines) => lines
    .where((line) => line.contains('event=${LogEvents.apiProviderFailed.id}'))
    .toList(growable: false);
