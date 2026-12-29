// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io' show Directory, File, HttpDate;
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/api/api_logging_interceptor.dart';
import 'package:unboundchat/services/api/gemini_service.dart';
import 'package:unboundchat/services/api/openrouter/model_retry_scope.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

/// One scripted transport reply.
final class _Reply {
  const _Reply(this.status, {this.headers = const {}, this.events = const []});

  final int status;
  final Map<String, List<String>> headers;
  final List<String> events;
}

/// Serves [replies] in order and counts every request that reached the wire.
final class _ScriptedAdapter implements HttpClientAdapter {
  _ScriptedAdapter(this.replies);

  final List<_Reply> replies;
  int fetchCount = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final reply = replies[math.min(fetchCount, replies.length - 1)];
    fetchCount++;
    return ResponseBody(
      Stream<Uint8List>.fromIterable(
        reply.events.map((event) => Uint8List.fromList(utf8.encode(event))),
      ),
      reply.status,
      headers: {
        Headers.contentTypeHeader: ['text/event-stream'],
        ...reply.headers,
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

final class _FixedRandom implements math.Random {
  _FixedRandom(this.value);

  final double value;

  @override
  double nextDouble() => value;

  @override
  int nextInt(int max) => (value * max).floor();

  @override
  bool nextBool() => value >= 0.5;
}

String _content(String text) =>
    'data: ${jsonEncode({
      'candidates': [
        {
          'finishReason': 'STOP',
          'content': {
            'parts': [
              {'text': text},
            ],
          },
        },
      ],
    })}\n\n';

void main() {
  late List<Duration> waits;
  late Future<void> Function(Duration) delay;

  setUp(() {
    waits = [];
    delay = (duration) async => waits.add(duration);
  });

  GeminiService serviceFor(
    _ScriptedAdapter adapter, {
    DateTime Function()? now,
    double random = 0.5,
  }) {
    final dio = Dio()..httpClientAdapter = adapter;
    addTearDown(() => dio.close(force: true));
    return GeminiService(
      apiKey: 'k',
      dio: dio,
      delay: (duration) => delay(duration),
      random: _FixedRandom(random),
      now: now,
    );
  }

  Stream<StreamingChunk> stream(GeminiService service, {CancelToken? token}) =>
      service.streamMessage(
        modelId: 'gemini-3.8-flash',
        messages: const [GeminiChatMessage(role: 'user', content: 'hello')],
        cancelToken: token,
      );

  test('runtime owner disables Gemini inner retries', () async {
    final adapter = _ScriptedAdapter([const _Reply(503)]);
    final service = serviceFor(adapter);
    await expectLater(
      ModelRetryScope.run(
        () => stream(service).drain<void>(),
        toolDelta: () {},
      ),
      throwsA(isA<GeminiException>()),
    );
    expect(adapter.fetchCount, 1);
    expect(waits, isEmpty);
  });

  test('a 503 is retried and the second attempt streams', () async {
    final adapter = _ScriptedAdapter([
      const _Reply(503),
      _Reply(200, events: [_content('recovered')]),
    ]);

    final chunks = await stream(serviceFor(adapter)).toList();

    expect(chunks.map((chunk) => chunk.content), ['recovered']);
    expect(adapter.fetchCount, 2);
    // Equal jitter: half the 1 s base plus half of it scaled by 0.5.
    expect(waits, [const Duration(milliseconds: 750)]);
  });

  test('gives up after the attempt budget and names Google', () async {
    final adapter = _ScriptedAdapter([const _Reply(503)]);

    await expectLater(
      stream(serviceFor(adapter)).toList(),
      throwsA(
        isA<GeminiException>()
            .having((error) => error.code, 'code', 'service_error')
            .having((error) => error.statusCode, 'statusCode', 503)
            .having(
              (error) => error.isTransientCapacityRejection,
              'capacity rejection',
              isTrue,
            )
            .having(
              (error) => error.errorCode,
              'errorCode',
              AppErrorCode.providerServiceUnavailable,
            )
            .having(
              (error) => error.userMessage,
              'userMessage',
              allOf(contains('Google Gemini'), contains('503')),
            ),
      ),
    );
    expect(adapter.fetchCount, const GeminiRetryPolicy().maxAttempts);
    expect(waits, hasLength(const GeminiRetryPolicy().maxAttempts - 1));
    // The second backoff doubles the first.
    expect(waits.last, waits.first * 2);
  });

  test('an error after the first chunk is never retried', () async {
    final adapter = _ScriptedAdapter([
      _Reply(
        200,
        events: [
          _content('partial'),
          'data: ${jsonEncode({
            'error': {'code': 503, 'status': 'UNAVAILABLE', 'message': 'busy'},
          })}\n\n',
        ],
      ),
    ]);
    final chunks = <StreamingChunk>[];

    await expectLater(
      stream(serviceFor(adapter)).forEach(chunks.add),
      throwsA(
        isA<GeminiException>()
            .having((error) => error.code, 'code', 'service_error')
            .having(
              (error) => error.rejectedBeforeOutput,
              'rejectedBeforeOutput',
              isFalse,
            ),
      ),
    );
    expect(chunks.map((chunk) => chunk.content), ['partial']);
    expect(adapter.fetchCount, 1);
    expect(waits, isEmpty);
  });

  test('an overloaded error streamed before output is retried', () async {
    final adapter = _ScriptedAdapter([
      _Reply(
        200,
        events: [
          'data: ${jsonEncode({
            'error': {'code': 503, 'status': 'UNAVAILABLE', 'message': 'busy'},
          })}\n\n',
        ],
      ),
      _Reply(200, events: [_content('second')]),
    ]);

    final chunks = await stream(serviceFor(adapter)).toList();

    expect(chunks.map((chunk) => chunk.content), ['second']);
    expect(adapter.fetchCount, 2);
  });

  test('cancel during backoff ends quietly without another send', () async {
    final adapter = _ScriptedAdapter([
      const _Reply(503),
      _Reply(200, events: [_content('never')]),
    ]);
    final backoffStarted = Completer<void>();
    // The backoff never elapses on its own: only the cancel can end it.
    delay = (duration) {
      waits.add(duration);
      backoffStarted.complete();
      return Completer<void>().future;
    };
    final token = CancelToken();
    final service = serviceFor(adapter);

    final result = stream(service, token: token).toList();
    await backoffStarted.future.timeout(const Duration(seconds: 5));
    token.cancel('user pressed stop');

    expect(await result.timeout(const Duration(seconds: 5)), isEmpty);
    expect(adapter.fetchCount, 1);
  });

  test('a 429 waits exactly its Retry-After seconds', () async {
    final adapter = _ScriptedAdapter([
      const _Reply(
        429,
        headers: {
          'retry-after': ['7'],
        },
      ),
      _Reply(200, events: [_content('after wait')]),
    ]);

    final chunks = await stream(serviceFor(adapter)).toList();

    expect(chunks.map((chunk) => chunk.content), ['after wait']);
    expect(waits, [const Duration(seconds: 7)]);
  });

  test('a 429 Retry-After HTTP date is measured from the clock', () async {
    final now = DateTime.utc(2026, 9, 23, 12);
    final adapter = _ScriptedAdapter([
      _Reply(
        429,
        headers: {
          'retry-after': [HttpDate.format(now.add(const Duration(seconds: 4)))],
        },
      ),
      _Reply(200, events: [_content('ok')]),
    ]);

    await stream(serviceFor(adapter, now: () => now)).toList();

    expect(waits, [const Duration(seconds: 4)]);
  });

  test('a Retry-After beyond the cap surfaces the 429 at once', () async {
    final adapter = _ScriptedAdapter([
      const _Reply(
        429,
        headers: {
          'retry-after': ['3600'],
        },
      ),
    ]);

    await expectLater(
      stream(serviceFor(adapter)).toList(),
      throwsA(
        isA<GeminiException>()
            .having((error) => error.code, 'code', 'rate_limit')
            .having((error) => error.retryAfter, 'retryAfter', isNotNull)
            .having(
              (error) => error.userMessage,
              'userMessage',
              allOf(contains('Google Gemini'), contains('429')),
            ),
      ),
    );
    expect(adapter.fetchCount, 1);
    expect(waits, isEmpty);
  });

  // One second more than a Duration holds, and a number that wraps to a
  // positive 1 h 11 min when multiplied unchecked.
  for (final header in ['9223372036855', '18446744078004']) {
    test('a Retry-After of $header s stops and names no wait', () async {
      final adapter = _ScriptedAdapter([
        _Reply(
          429,
          headers: {
            'retry-after': [header],
          },
        ),
      ]);

      await expectLater(
        stream(serviceFor(adapter)).drain<void>(),
        throwsA(
          isA<GeminiException>()
              .having((error) => error.code, 'code', 'rate_limit')
              .having((error) => error.requestedWait, 'requestedWait', isNull),
        ),
      );
      expect(adapter.fetchCount, 1);
      expect(waits, isEmpty);
    });
  }

  test(
    'a Retry-After with more digits than an int keeps the backoff',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final adapter = _ScriptedAdapter([
        const _Reply(
          429,
          headers: {
            'retry-after': ['99999999999999999999'],
          },
        ),
        _Reply(200, events: [_content('ok')]),
      ]);

      await stream(serviceFor(adapter)).drain<void>();

      expect(adapter.fetchCount, 2);
      expect(waits.single, greaterThan(Duration.zero));
      expect(logs.join('\n'), contains('operation=gemini_retry_after'));
    },
  );

  test('non-capacity errors are not retried', () async {
    final adapter = _ScriptedAdapter([const _Reply(400)]);

    await expectLater(
      stream(serviceFor(adapter)).toList(),
      throwsA(
        isA<GeminiException>().having((e) => e.code, 'code', 'invalid_request'),
      ),
    );
    expect(adapter.fetchCount, 1);
  });

  test('backoff is jittered between half and all of the ceiling', () {
    const policy = GeminiRetryPolicy();
    expect(policy.backoff(1, 0), const Duration(milliseconds: 500));
    expect(policy.backoff(1, 0.999999), const Duration(milliseconds: 1000));
    expect(policy.backoff(3, 0), const Duration(seconds: 2));
    // Capped at maxDelay however many attempts failed.
    expect(policy.backoff(20, 0), const Duration(seconds: 4));
    expect(
      policy.backoff(20, 0.999999),
      lessThanOrEqualTo(const Duration(seconds: 8)),
    );
  });

  group('HTTP diagnostics per attempt', () {
    // The interceptor attaches only in release builds, so the test installs
    // one with its own logger ahead of the service's interceptors.
    Future<List<String>> interceptedEvents(List<_Reply> replies) async {
      final directory = await Directory.systemTemp.createTemp(
        'unboundchat-gemini-retry-log-',
      );
      addTearDown(() async {
        if (await directory.exists()) {
          await directory.delete(recursive: true);
        }
      });
      final logFile = File('${directory.path}/app_logs.txt');
      await logFile.create();
      final logger = AppLogger.forTesting(logFile: logFile);
      final dio = Dio()
        ..httpClientAdapter = _ScriptedAdapter(replies)
        ..interceptors.add(ApiLoggingInterceptor(logger: logger));
      addTearDown(() => dio.close(force: true));
      final service = GeminiService(
        apiKey: 'k',
        dio: dio,
        delay: (duration) => delay(duration),
        random: _FixedRandom(0.5),
      );
      try {
        await stream(service).toList();
      } on GeminiException {
        // Exhaustion is asserted through the logged events below.
      }
      await logger.waitForPendingWrites();
      return RegExp(r'event=(api\.provider\.[a-z]+)')
          .allMatches(await logFile.readAsString())
          .map((match) => match.group(1)!)
          .toList();
    }

    test('a retried 503 that then succeeds logs no error', () async {
      final events = await interceptedEvents([
        const _Reply(503),
        _Reply(200, events: [_content('recovered')]),
      ]);

      expect(events, [LogEvents.apiProviderDegraded.id]);
    });

    test('an exhausted retry leaves the error to the retry loop', () async {
      // Every attempt is marked, so the interceptor only warns; the loop
      // logs the single terminal api.provider.failed in every build.
      final events = await interceptedEvents([const _Reply(503)]);

      expect(events, [
        LogEvents.apiProviderDegraded.id,
        LogEvents.apiProviderDegraded.id,
        LogEvents.apiProviderDegraded.id,
      ]);
    });
  });
}
