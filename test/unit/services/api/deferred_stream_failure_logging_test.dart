// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/analytics/supabase_config.dart';
import 'package:unboundchat/services/api/api_logging_interceptor.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_errors.dart';
import 'package:unboundchat/services/api/self_hosted_service.dart';
import 'package:unboundchat/services/logging/log_events.dart';

import '../../../helpers/service_failure_logs.dart';

final class _StreamAdapter implements HttpClientAdapter {
  _StreamAdapter(this.body);

  final Stream<Uint8List> body;
  ResponseType? responseType;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    responseType = options.responseType;
    return ResponseBody(body, 403);
  }

  @override
  void close({bool force = false}) {}
}

Future<void> _settle(WidgetTester tester, Future<void> operation) async {
  var done = false;
  final completion = operation.whenComplete(() => done = true);
  for (var i = 0; i < 30 && !done; i++) {
    await tester.pump(const Duration(milliseconds: 1));
  }
  expect(done, isTrue, reason: 'in-memory Dio request must settle');
  await completion;
}

void _expectAuthFallback(List<String> lines) {
  final http = lines.where((line) => line.contains('operation=http_request'));
  expect(http, hasLength(1));
  expect(http.single, contains('reason=http_auth_rejected'));
  expect(http.single, contains('errorCode=provider_authentication_failed'));
  expect(lines.join('\n'), isNot(contains('PRIVATE_BODY')));
}

void main() {
  testWidgets('stalled body completes after fallback without a second HTTP log', (
    tester,
  ) async {
    final lines = captureServiceFailureLogs();
    final body = StreamController<Uint8List>();
    final adapter = _StreamAdapter(body.stream);
    final dio = Dio()..httpClientAdapter = adapter;
    addTearDown(() => dio.close(force: true));
    dio.interceptors.add(ApiLoggingInterceptor());
    DioException? original;
    await _settle(
      tester,
      dio
          .post<ResponseBody>(
            '${SupabaseConfig.supabaseUrl}/functions/v1/free-tier-proxy/chat/completions',
            options: Options(
              responseType: ResponseType.stream,
              extra: {apiCallerParsesStreamFailureOption: true},
            ),
          )
          .then<void>(
            (_) => fail('403 must fail'),
            onError: (Object error) {
              if (error is! DioException) throw error;
              original = error;
            },
          ),
    );
    expect(original, isNotNull);
    var parsed = false;
    final parsing = handleOpenRouterDioErrorAsync(original!, freeTier: true)
        .then((error) {
          parsed = error.isModelUnavailable;
        });
    await tester.pump(const Duration(minutes: 1));
    expect(parsed, isFalse);
    _expectAuthFallback(lines);
    body.add(
      Uint8List.fromList(
        '{"code":"free_tier_bad_request","reason":"model_unavailable"}'
            .codeUnits,
      ),
    );
    unawaited(body.close());
    await _settle(tester, parsing);
    expect(parsed, isTrue);
    await tester.pump(const Duration(minutes: 1));
    _expectAuthFallback(lines);
  });

  for (final abandonment in [
    'cancel',
    'timeout',
    'parse_error',
    'dropped',
    'dispose',
  ]) {
    testWidgets('deferred 403 survives $abandonment before parsing', (
      tester,
    ) async {
      final lines = captureServiceFailureLogs();
      final adapter = _StreamAdapter(
        Stream<Uint8List>.multi((controller) {
          controller.add(Uint8List.fromList('PRIVATE_BODY'.codeUnits));
          controller.close();
        }),
      );
      final dio = Dio()..httpClientAdapter = adapter;
      addTearDown(() => dio.close(force: true));
      dio.interceptors.add(ApiLoggingInterceptor());
      late DioException original;
      final token = CancelToken();
      dio.interceptors.add(
        InterceptorsWrapper(
          onError: (error, handler) {
            original = error;
            if (abandonment == 'cancel') token.cancel();
            final replacement = switch (abandonment) {
              'cancel' => DioExceptionType.cancel,
              'timeout' => DioExceptionType.receiveTimeout,
              'parse_error' => DioExceptionType.unknown,
              _ => null,
            };
            handler.next(
              replacement == null
                  ? error
                  : DioException(
                      requestOptions: error.requestOptions,
                      type: replacement,
                      error: abandonment == 'parse_error'
                          ? const FormatException('PRIVATE_BODY')
                          : null,
                    ),
            );
          },
        ),
      );
      await _settle(
        tester,
        expectLater(
          dio.post<ResponseBody>(
            '${SupabaseConfig.supabaseUrl}/functions/v1/free-tier-proxy/chat/completions',
            cancelToken: token,
            options: Options(
              responseType: ResponseType.stream,
              extra: {apiCallerParsesStreamFailureOption: true},
            ),
          ),
          throwsA(isA<DioException>()),
        ),
      );
      expect(adapter.responseType, ResponseType.stream);
      expect(
        lines.where((line) => line.contains('operation=http_request')),
        isEmpty,
      );
      if (abandonment == 'dispose') dio.close(force: true);
      await tester.pump(const Duration(minutes: 1));
      _expectAuthFallback(lines);
      // A late stable-code classification must not replace or duplicate fallback.
      ApiLoggingInterceptor.completeStreamFailure(
        original,
        modelUnavailable: true,
      );
      ApiLoggingInterceptor.completeStreamFailure(
        original,
        modelUnavailable: false,
      );
      await tester.pump(const Duration(minutes: 1));
      _expectAuthFallback(lines);
    });
  }

  for (final body in ['empty', 'malformed', 'unreadable', 'model_refusal']) {
    testWidgets('deferred 403 completes once for $body body', (tester) async {
      final lines = captureServiceFailureLogs();
      final bytes = switch (body) {
        'empty' => '',
        'model_refusal' =>
          '{"code":"free_tier_bad_request","reason":"model_unavailable"}',
        _ => '{PRIVATE_BODY',
      };
      final adapter = _StreamAdapter(
        body == 'unreadable'
            ? Stream<Uint8List>.error(StateError('PRIVATE_BODY'))
            : Stream.value(Uint8List.fromList(bytes.codeUnits)),
      );
      final dio = Dio()..httpClientAdapter = adapter;
      addTearDown(() => dio.close(force: true));
      dio.interceptors.add(ApiLoggingInterceptor());
      final operation = dio
          .post<ResponseBody>(
            '${SupabaseConfig.supabaseUrl}/functions/v1/free-tier-proxy/chat/completions',
            options: Options(
              responseType: ResponseType.stream,
              extra: {apiCallerParsesStreamFailureOption: true},
            ),
          )
          .then<void>(
            (_) => fail('403 must fail'),
            onError: (Object error) async {
              if (error is! DioException) throw error;
              await handleOpenRouterDioErrorAsync(error, freeTier: true);
            },
          );
      await _settle(tester, operation);
      expect(adapter.responseType, ResponseType.stream);
      await tester.pump(const Duration(minutes: 1));
      if (body == 'model_refusal') {
        final http = lines.where(
          (line) => line.contains('operation=http_request'),
        );
        expect(http, hasLength(1));
        expect(http.single, contains('reason=model_unavailable'));
        expect(http.single, contains('errorCode=provider_model_not_found'));
      } else {
        _expectAuthFallback(lines);
      }
    });
  }

  for (final keyRefused in [false, true]) {
    final refusal = keyRefused ? 'key-refusal' : 'bare';
    // Real async: the service's admission path does not settle under the
    // fake clock, and the parser completes before the fallback deadline.
    test('Self-Hosted streamed $refusal 403 logs one classified row', () async {
      final lines = captureServiceFailureLogs();
      final adapter = _StreamAdapter(
        Stream.value(
          Uint8List.fromList(
            (keyRefused
                    ? '{"error":{"code":"invalid_api_key",'
                          '"message":"PRIVATE_BODY"}}'
                    : '<html>PRIVATE_BODY</html>')
                .codeUnits,
          ),
        ),
      );
      final dio = Dio()..httpClientAdapter = adapter;
      addTearDown(() => dio.close(force: true));
      ApiLoggingInterceptor.debugForceAttach = true;
      addTearDown(() => ApiLoggingInterceptor.debugForceAttach = false);
      final service = SelfHostedService(
        baseUrl: 'https://selfhosted.example.test/v1',
        dio: dio,
      );
      ApiLoggingInterceptor.debugForceAttach = false;
      await expectLater(
        service
            .streamMessage(modelId: 'test-model', messages: const [])
            .drain<void>(),
        throwsA(isA<SelfHostedException>()),
      );
      expect(adapter.responseType, ResponseType.stream);
      final failed = lines.where(
        (line) => line.contains('event=${LogEvents.apiProviderFailed.id} '),
      );
      expect(failed, hasLength(1), reason: lines.join('\n'));
      expect(
        failed.single,
        contains(
          'operation=http_request method=post host=user_configured '
          'path=self_hosted_chat statusCode=403 ',
        ),
      );
      expect(
        failed.single,
        contains(
          keyRefused
              ? 'reason=provider_key_rejected'
              : 'reason=http_access_denied',
        ),
      );
      expect(
        failed.single,
        contains(
          keyRefused
              ? 'errorCode=provider_authentication_failed'
              : 'errorCode=provider_api_error',
        ),
      );
      expect(lines.join('\n'), isNot(contains('PRIVATE_BODY')));
    });
  }
}
