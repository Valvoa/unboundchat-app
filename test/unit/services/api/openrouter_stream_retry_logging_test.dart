// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io' show HttpException;
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/api/api_logging_interceptor.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/api/openrouter/model_retry_scope.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

const _okBody =
    'data: {"choices":[{"delta":{"content":"hi"}}]}\n\n'
    'data: [DONE]\n\n';

/// One scripted transport reply. [dropAfterHeaders] ends the body with a
/// connection reset after the provider has accepted the request.
/// [failBodyAfterContent] delivers the whole [body] and then fails the read.
final class _Reply {
  const _Reply(
    this.status, {
    this.dropAfterHeaders = false,
    this.dropBeforeHeaders = false,
    this.timeoutBeforeHeaders = false,
    this.failBodyAfterContent = false,
    this.body,
    this.bodyBytes,
    this.contentType,
    this.headers = const {},
  });

  final int status;
  final bool dropAfterHeaders;
  final bool dropBeforeHeaders;
  final bool timeoutBeforeHeaders;
  final bool failBodyAfterContent;
  final String? body;
  final List<int>? bodyBytes;
  final String? contentType;
  final Map<String, List<String>> headers;
}

Stream<Uint8List> _failAfter(Uint8List content) async* {
  yield content;
  throw const HttpException('body read failed');
}

/// Serves [replies] in order; the last one repeats.
final class _ScriptedAdapter implements HttpClientAdapter {
  _ScriptedAdapter(this.replies);

  final List<_Reply> replies;
  int fetchCount = 0;
  final responseTypes = <ResponseType>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final index = fetchCount < replies.length ? fetchCount : replies.length - 1;
    fetchCount++;
    responseTypes.add(options.responseType);
    final reply = replies[index];
    if (reply.dropBeforeHeaders) {
      throw DioException(
        requestOptions: options,
        type: DioExceptionType.connectionError,
        error: const HttpException('connection reset after complete POST'),
      );
    }
    if (reply.timeoutBeforeHeaders) {
      throw DioException(
        requestOptions: options,
        type: DioExceptionType.connectionTimeout,
      );
    }
    final Stream<Uint8List> body;
    if (reply.dropAfterHeaders) {
      body = Stream<Uint8List>.error(const HttpException('connection reset'));
    } else {
      final content = Uint8List.fromList(
        reply.bodyBytes ??
            utf8.encode(
              reply.status == 200
                  ? reply.body ?? _okBody
                  : reply.body ?? '{"error":{"message":"x"}}',
            ),
      );
      body = reply.failBodyAfterContent
          ? _failAfter(content)
          : Stream<Uint8List>.value(content);
    }
    return ResponseBody(
      body,
      reply.status,
      headers: {
        Headers.contentTypeHeader: [
          reply.contentType ??
              (reply.status == 200
                  ? 'text/event-stream'
                  : Headers.jsonContentType),
        ],
        ...reply.headers,
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  final eventId = RegExp(r'event=([a-z0-9_.]+)');

  /// Streams one message through a real Dio answering with [replies] and
  /// returns every structured event id logged on the way. [withInterceptor]
  /// mirrors a release build, where [ApiLoggingInterceptor.attachTo]
  /// installs it.
  Future<
    ({List<String> events, int requests, List<String> lines, Object? error})
  >
  streamEvents(List<_Reply> replies, {bool withInterceptor = true}) async {
    final lines = <String>[];
    final logger = AppLogger.instance..installSessionSink(lines.add);
    addTearDown(logger.clearSessionSink);
    final adapter = _ScriptedAdapter(replies);
    final dio = Dio()..httpClientAdapter = adapter;
    addTearDown(() => dio.close(force: true));
    final service = OpenRouterService(
      apiKey: 'synthetic-key',
      dio: dio,
      retryDelay: (_) async {},
    );
    if (withInterceptor) dio.interceptors.add(ApiLoggingInterceptor());
    Object? failure;
    try {
      await service
          .streamMessage(
            modelId: 'openai/gpt-4o',
            messages: const [ChatMessage(role: 'user', content: 'hello')],
          )
          .drain<void>();
    } on Object catch (error) {
      failure = error;
    }
    return (
      events: lines
          .map((line) => eventId.firstMatch(line)?.group(1))
          .whereType<String>()
          .toList(),
      requests: adapter.fetchCount,
      lines: lines,
      error: failure,
    );
  }

  List<String> errors(List<String> events) =>
      events.where((id) => id.endsWith('.failed')).toList();

  test(
    'runtime owner disables inner retries without changing other callers',
    () async {
      final result = await ModelRetryScope.run(
        () => streamEvents([const _Reply(429)]),
        toolDelta: () {},
      );
      expect(result.requests, 1);
      final ordinary = await streamEvents([const _Reply(429)]);
      expect(ordinary.requests, 4);
    },
  );

  test(
    'pre-header reset preserves unknown outcome without resubmission',
    () async {
      final result = await streamEvents([
        const _Reply(200, dropBeforeHeaders: true),
      ]);
      expect(result.requests, 1);
      expect(errors(result.events), [LogEvents.apiProviderFailed.id]);
      expect(
        result.lines.any((line) => line.contains('dispatch_outcome_unknown')),
        true,
      );
    },
  );

  for (final detail in ['not_in_catalog', 'private-upstream-canary']) {
    test('proxy refusal detail is allowlisted: $detail', () async {
      final result = await streamEvents([
        _Reply(
          403,
          body: jsonEncode({
            'code': 'free_tier_bad_request',
            'reason': 'model_unavailable',
            'reason_detail': detail,
          }),
        ),
      ]);
      final failure = result.lines.singleWhere(
        (line) => line.contains('event=api.provider.failed'),
      );
      expect(
        failure,
        contains(
          'reasonDetail=${detail == 'not_in_catalog' ? detail : 'unspecified'}',
        ),
      );
      expect(failure, isNot(contains('private-upstream-canary')));
    });
  }
  test('a server outage never starts model recovery', () async {
    final dio = Dio()
      ..httpClientAdapter = _ScriptedAdapter([const _Reply(503)]);
    final service = OpenRouterService(apiKey: 'synthetic-key', dio: dio);
    addTearDown(() => dio.close(force: true));
    var recoveries = 0;
    service.onModelUnavailable = (_) async {
      recoveries++;
    };
    await expectLater(
      service
          .streamMessage(modelId: 'vendor/model', messages: const [])
          .drain<void>(),
      throwsA(
        isA<OpenRouterException>().having(
          (e) => e.isModelUnavailable,
          'definite refusal',
          false,
        ),
      ),
    );
    expect(recoveries, 0);
  });

  test('non-streaming model refusal also notifies recovery once', () async {
    final adapter = _ScriptedAdapter([const _Reply(404)]);
    final dio = Dio()..httpClientAdapter = adapter;
    final service = OpenRouterService(apiKey: 'synthetic-key', dio: dio);
    addTearDown(() => dio.close(force: true));
    var recoveries = 0;
    service.onModelUnavailable = (_) async {
      recoveries++;
    };
    await expectLater(
      service.sendMessage(modelId: 'vendor/retired', messages: const []),
      throwsA(isA<OpenRouterException>()),
    );
    expect(adapter.fetchCount, 1);
    expect(recoveries, 1);
  });

  for (final free in [false, true]) {
    test('definite model refusal retains safe detail: free=$free', () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final adapter = _ScriptedAdapter([
        _Reply(
          free ? 403 : 404,
          body: jsonEncode({
            'code': free ? 'free_tier_bad_request' : 'model_not_found',
            'reason': 'model_unavailable',
            'reason_detail': 'upstream_not_found',
            'error': {
              'message': free
                  ? 'private-upstream-canary'
                  : ['private-upstream-canary'],
            },
          }),
        ),
      ]);
      final dio = Dio()..httpClientAdapter = adapter;
      addTearDown(() => dio.close(force: true));
      final service = free
          ? OpenRouterService.freeTier(
              deviceId: 'synthetic-device',
              admissionToken: 'synthetic-admission',
              dio: dio,
            )
          : OpenRouterService(apiKey: 'synthetic-key', dio: dio);
      var recoveries = 0;
      service.onModelUnavailable = (id) async {
        expect(id, 'vendor/retired');
        recoveries++;
      };
      await expectLater(
        service
            .streamMessage(
              modelId: 'vendor/retired',
              messages: const [
                ChatMessage(role: 'user', content: 'private-prompt-canary'),
              ],
            )
            .drain<void>(),
        throwsA(
          isA<OpenRouterException>()
              .having((e) => e.isModelUnavailable, 'definite refusal', true)
              .having(
                (e) => e.errorCode,
                'stable code',
                'provider_model_not_found',
              ),
        ),
      );
      expect(recoveries, 1);
      expect(adapter.fetchCount, 1);
      final failure = lines.where(
        (line) => line.contains('event=api.provider.failed'),
      );
      expect(failure, hasLength(1));
      expect(failure.single, contains('model=vendor/retired'));
      expect(
        failure.single,
        contains('accessMode=${free ? 'free' : 'own_key'}'),
      );
      expect(
        failure.single,
        contains(
          'reasonDetail=${free ? 'upstream_not_found' : 'model_not_found'}',
        ),
      );
      for (final forbidden in [
        'private-prompt-canary',
        'private-upstream-canary',
        'messages=',
        'content=',
        'prompt=',
        'rawMessage=',
      ]) {
        expect(failure.single, isNot(contains(forbidden)));
      }
    });
  }

  for (final free in [true, false]) {
    for (final status in [401, 403]) {
      for (final refused in [true, false]) {
        test(
          'streamed auth diagnosis: free=$free status=$status refused=$refused',
          () async {
            final lines = <String>[];
            AppLogger.instance.installSessionSink(lines.add);
            addTearDown(AppLogger.instance.clearSessionSink);
            final adapter = _ScriptedAdapter([
              _Reply(
                status,
                body: jsonEncode({
                  'code': refused ? 'free_tier_bad_request' : 'other_code',
                  'reason': refused ? 'model_unavailable' : 'PRIVATE_BODY',
                  'message': 'PRIVATE_MESSAGE',
                }),
              ),
            ]);
            final dio = Dio()..httpClientAdapter = adapter;
            addTearDown(() => dio.close(force: true));
            final service = free
                ? OpenRouterService.freeTier(
                    deviceId: 'synthetic-device',
                    admissionToken: 'synthetic-admission',
                    dio: dio,
                  )
                : OpenRouterService(apiKey: 'synthetic-key', dio: dio);
            dio.interceptors.add(ApiLoggingInterceptor());
            await expectLater(
              service
                  .streamMessage(modelId: 'vendor/retired', messages: const [])
                  .drain<void>(),
              throwsA(isA<OpenRouterException>()),
            );
            expect(adapter.responseTypes, [ResponseType.stream]);
            expect(adapter.fetchCount, 1);
            final http = lines.where(
              (line) => line.contains('operation=http_request'),
            );
            expect(http, hasLength(1));
            final modelRefused = status == 403 && refused;
            final accessDenied = !free && status == 403;
            final reason = modelRefused
                ? 'model_unavailable'
                : accessDenied
                ? 'http_access_denied'
                : 'http_auth_rejected';
            final code = modelRefused
                ? 'provider_model_not_found'
                : accessDenied
                ? 'provider_api_error'
                : 'provider_authentication_failed';
            expect(http.single, contains('reason=$reason'));
            expect(http.single, contains('errorCode=$code'));
            final terminal = lines.where(
              (line) => line.contains('event=api.provider.failed'),
            );
            expect(terminal, hasLength(1));
            if (status == 403 && (modelRefused || accessDenied)) {
              expect(terminal.single, contains('reason=$reason'));
              expect(terminal.single, contains('errorCode=$code'));
            }
            expect(lines.join('\n'), isNot(contains('PRIVATE_BODY')));
            expect(lines.join('\n'), isNot(contains('PRIVATE_MESSAGE')));
          },
        );
      }
    }
  }

  const providerToken = 'synthetic-context-token';
  const contextDetail = 'maximum context length exceeded Bearer $providerToken';
  for (final (label, body) in [
    (
      'nested metadata',
      {
        'error': {
          'message': 'Request failed',
          'metadata': {'raw': contextDetail},
        },
      },
    ),
    (
      'top-level metadata',
      {
        'metadata': {'raw': contextDetail},
      },
    ),
    (
      'structured error code',
      {
        'error': {
          'message': 'Input rejected Bearer $providerToken',
          'code': ['context_length_exceeded'],
        },
      },
    ),
  ]) {
    test(
      'direct streamed HTTP 400 detects context overflow from $label',
      () async {
        final result = await streamEvents([
          _Reply(400, body: jsonEncode(body)),
        ]);
        expect(
          result.error,
          isA<OpenRouterException>()
              .having((error) => error.code, 'code', ApiErrorCode.contextLength)
              .having(
                (error) => error.userMessage,
                'user message',
                'Your message is too long for this model. Try using a shorter '
                    'message or a model with a larger context window.',
              )
              .having(
                (error) => error.rawMessage,
                'raw message',
                isNot(contains(providerToken)),
              ),
        );
        final terminal = result.lines.singleWhere(
          (line) => line.contains('event=api.provider.failed'),
        );
        expect(
          terminal,
          contains('errorCode=provider_context_length_exceeded'),
        );
        expect(result.lines.join('\n'), isNot(contains(providerToken)));
      },
    );
  }

  for (final (status, body, contentType, keyRejected, label) in [
    (403, '<html>PRIVATE_BODY</html>', 'text/html', false, 'HTML'),
    (
      403,
      '{"error":{"message":{"code":"invalid_api_key","value":"PRIVATE_BODY"}}}',
      Headers.jsonContentType,
      false,
      'object message',
    ),
    (
      403,
      '{"message":["PRIVATE_BODY"]}',
      Headers.jsonContentType,
      false,
      'top-level list message',
    ),
    (
      403,
      '{"error":{"code":"invalid_api_key","message":["PRIVATE_BODY"]}}',
      Headers.jsonContentType,
      true,
      'key discriminator with list message',
    ),
    (401, '<html>PRIVATE_BODY</html>', 'text/html', true, 'HTML'),
  ]) {
    test(
      'direct streamed HTTP rejection $status, key refused: $keyRejected ($label)',
      () async {
        final result = await streamEvents([
          _Reply(status, body: body, contentType: contentType),
        ]);
        expect(
          result.error,
          (keyRejected
                  ? isA<OpenRouterException>()
                  : isA<OpenRouterHttpAccessDenied>())
              .having((error) => error.statusCode, 'status', status)
              .having(
                (error) => error.credentialRejected,
                'key refused',
                keyRejected,
              ),
        );
        final reason = !keyRejected
            ? 'http_access_denied'
            : status == 403
            ? 'provider_key_rejected'
            : 'http_auth_rejected';
        final code = keyRejected
            ? 'provider_authentication_failed'
            : 'provider_api_error';
        final http = result.lines.singleWhere(
          (line) => line.contains('operation=http_request'),
        );
        final terminal = result.lines.singleWhere(
          (line) => line.contains('event=api.provider.failed'),
        );
        expect(http, contains('reason=$reason'));
        expect(http, contains('errorCode=$code'));
        expect(terminal, contains('errorCode=$code'));
        if (!keyRejected) {
          expect(terminal, contains('reason=$reason'));
        } else {
          expect(terminal, isNot(contains('reason=http_access_denied')));
        }
        expect(result.requests, 1);
        expect(result.lines.join('\n'), isNot(contains('PRIVATE_BODY')));
        expect(result.lines.join('\n'), isNot(contains('synthetic-key')));
      },
    );
  }

  test(
    'catalogue 403 retains the OpenRouter credential copy and flag',
    () async {
      final dio = Dio()
        ..httpClientAdapter = _ScriptedAdapter([
          const _Reply(
            403,
            body: '<html>Access denied</html>',
            contentType: 'text/html',
          ),
        ]);
      addTearDown(() => dio.close(force: true));
      final service = OpenRouterService(apiKey: 'synthetic-key', dio: dio);
      await expectLater(
        service.getModels(),
        throwsA(
          isA<OpenRouterException>()
              .having((error) => error.credentialRejected, 'key refused', false)
              .having(
                (error) => error.userMessage,
                'catalogue copy',
                'Invalid API key. Please check your API key in settings.',
              ),
        ),
      );
    },
  );

  group('stream failure logging', () {
    test('an oversized multiline event logs one sanitized failure', () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final data = 'private-content-canary' * 20000;
      final adapter = _ScriptedAdapter([
        _Reply(200, body: 'data: $data\ndata: $data\ndata: $data\n\n'),
      ]);
      final dio = Dio()..httpClientAdapter = adapter;
      addTearDown(() => dio.close(force: true));
      final service = OpenRouterService(apiKey: 'k', dio: dio);
      await expectLater(
        service
            .streamMessage(
              modelId: 'openai/gpt-4o',
              messages: const [ChatMessage(role: 'user', content: 'hello')],
            )
            .drain<void>(),
        throwsA(
          isA<OpenRouterException>().having(
            (error) => error.code,
            'code',
            ApiErrorCode.responseTooLarge,
          ),
        ),
      );
      final failures = lines.where(
        (line) => line.contains('event=${LogEvents.apiProviderFailed.id}'),
      );
      expect(failures, hasLength(1));
      expect(failures.single, contains('errorCode=api_sse_protocol_violation'));
      expect(lines.join('\n'), isNot(contains('private-content-canary')));
      expect(adapter.fetchCount, 1);
    });

    test('a retried 429 that then succeeds logs no error', () async {
      final result = await streamEvents([const _Reply(429), const _Reply(200)]);

      expect(result.requests, 2);
      expect(errors(result.events), isEmpty);
      expect(result.events, contains(LogEvents.apiProviderDegraded.id));
    });

    test('an exhausted retry logs exactly one error', () async {
      final result = await streamEvents([const _Reply(429)]);

      expect(result.requests, 4);
      expect(errors(result.events), [LogEvents.apiProviderFailed.id]);
    });

    test('a non-retryable failure logs exactly one error', () async {
      final result = await streamEvents([const _Reply(400)]);

      expect(result.requests, 1);
      expect(errors(result.events), [LogEvents.apiProviderFailed.id]);
    });

    test(
      'a drop after the provider accepted the request logs exactly one error',
      () async {
        final result = await streamEvents([
          const _Reply(200, dropAfterHeaders: true),
        ]);

        expect(result.requests, 1);
        expect(errors(result.events), [LogEvents.apiProviderFailed.id]);
      },
    );

    test(
      'without the release-only interceptor the terminal error still logs',
      () async {
        final result = await streamEvents([
          const _Reply(400),
        ], withInterceptor: false);

        expect(errors(result.events), [LogEvents.apiProviderFailed.id]);
      },
    );
  });

  group('refusal before output', () {
    String documented(int status, {Object? code}) => jsonEncode({
      'error': {'code': code ?? status, 'message': 'm'},
    });

    bool? flag(Object? error) =>
        error is OpenRouterException ? error.rejectedBeforeOutput : null;

    Map<String, Object?> surface(Object? error) {
      final e = error! as OpenRouterException;
      return {
        'type': e.runtimeType,
        'message': e.message,
        'code': e.code,
        'rawMessage': e.rawMessage,
        'statusCode': e.statusCode,
        'errorCode': e.errorCode,
        'retryAfter': e.retryAfter,
        'credentialRejected': e.credentialRejected,
        'isFreeTierAuthFailure': e.isFreeTierAuthFailure,
        'rejectionReason': e.rejectionReason,
        'reasonDetail': e.reasonDetail,
      };
    }

    for (final status in [400, 401, 402, 429, 502, 503]) {
      test('documented $status is flagged and otherwise unchanged', () async {
        final headers = status == 429
            ? const {
                'retry-after': ['5'],
              }
            : const <String, List<String>>{};
        final proven = await streamEvents([
          _Reply(status, body: documented(status), headers: headers),
        ]);
        // The same reply with a string code is not the documented shape.
        final unproven = await streamEvents([
          _Reply(
            status,
            body: documented(status, code: '$status'),
            headers: headers,
          ),
        ]);

        expect(flag(proven.error), isTrue);
        expect(flag(unproven.error), isFalse);
        expect(surface(proven.error), surface(unproven.error));
        expect(proven.events, unproven.events);
        expect(proven.requests, unproven.requests);
        expect(proven.requests, status == 429 ? 4 : 1);
        if (status == 429) {
          expect(
            (proven.error! as OpenRouterException).retryAfter,
            const Duration(seconds: 5),
          );
        }
        if (status == 401) {
          final error = proven.error! as OpenRouterException;
          expect(error.credentialRejected, isTrue);
          expect(
            proven.lines.singleWhere(
              (line) => line.contains('operation=http_request'),
            ),
            contains('reason=http_auth_rejected'),
          );
        }
      });
    }

    for (final (label, reply) in [
      for (final status in [403, 404, 408, 413, 422, 500, 504])
        ('documented $status', _Reply(status, body: documented(status))),
      (
        'HTML 503',
        const _Reply(503, body: '<html>busy</html>', contentType: 'text/html'),
      ),
      ('empty 503', const _Reply(503, body: '')),
      (
        '503 over 64 KiB',
        _Reply(
          503,
          body: jsonEncode({
            'error': {'code': 503, 'message': 'x' * (70 * 1024)},
          }),
        ),
      ),
      (
        'read error after a complete 503 body',
        _Reply(503, body: documented(503), failBodyAfterContent: true),
      ),
      ('503 with code 502', _Reply(503, body: documented(503, code: 502))),
      ('503 with string error', const _Reply(503, body: '{"error":"text"}')),
      (
        '503 with top-level message',
        const _Reply(503, body: '{"message":"m"}'),
      ),
      ('connection timeout', const _Reply(200, timeoutBeforeHeaders: true)),
      ('network error', const _Reply(200, dropBeforeHeaders: true)),
      (
        'connection reset mid-stream',
        const _Reply(200, dropAfterHeaders: true),
      ),
      (
        'in-stream error frame',
        _Reply(200, body: 'data: ${documented(503)}\n\n'),
      ),
      (
        'oversized stream event',
        _Reply(200, body: '${'data: ${'x' * 440000}\n' * 3}\n'),
      ),
    ]) {
      test('$label is not flagged', () async {
        final result = await streamEvents([reply]);
        expect(result.error, isA<OpenRouterException>());
        expect(flag(result.error), isFalse);
      });
    }

    test('a free-tier documented 503 is not flagged', () async {
      final dio = Dio()
        ..httpClientAdapter = _ScriptedAdapter([
          _Reply(503, body: documented(503)),
        ]);
      addTearDown(() => dio.close(force: true));
      final service = OpenRouterService.freeTier(
        deviceId: 'synthetic-device',
        dio: dio,
      );
      await expectLater(
        service
            .streamMessage(modelId: 'vendor/model', messages: const [])
            .drain<void>(),
        throwsA(
          isA<OpenRouterException>()
              .having((e) => e.statusCode, 'status', 503)
              .having((e) => e.rejectedBeforeOutput, 'proven refusal', false),
        ),
      );
    });

    test('an unproven attempt leaves the final refusal unflagged', () async {
      for (final first in [
        const _Reply(
          429,
          body: '<html>rate limit</html>',
          contentType: 'text/html',
        ),
        _Reply(429, body: documented(429), failBodyAfterContent: true),
      ]) {
        final result = await streamEvents([
          first,
          _Reply(429, body: documented(429)),
        ]);
        expect(result.requests, 4);
        expect(
          (result.error! as OpenRouterException).code,
          ApiErrorCode.rateLimit,
        );
        expect(flag(result.error), isFalse);
      }
    });

    test(
      'invalid UTF-8 429 taints the retry chain but preserves diagnostics',
      () async {
        final valid = await streamEvents([
          const _Reply(429, body: '{"error":{"code":429,"message":"�"}}'),
          _Reply(429, body: documented(429)),
        ]);
        final invalid = await streamEvents([
          _Reply(
            429,
            bodyBytes: [
              ...utf8.encode('{"error":{"code":429,"message":"'),
              0xff,
              ...utf8.encode('"}}'),
            ],
          ),
          _Reply(429, body: documented(429)),
        ]);
        expect(valid.requests, 4);
        expect(invalid.requests, valid.requests);
        expect(valid.events, invalid.events);
        expect(surface(invalid.error), surface(valid.error));
        expect(flag(valid.error), isTrue);
        expect(flag(invalid.error), isFalse);
      },
    );

    test('a documented 429 followed by a reply raises no error', () async {
      final result = await streamEvents([
        _Reply(429, body: documented(429)),
        const _Reply(200),
      ]);
      expect(result.requests, 2);
      expect(result.error, isNull);
    });
  });
}
