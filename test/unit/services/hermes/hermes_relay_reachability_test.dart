// SPDX-License-Identifier: MIT
import 'dart:io' show SocketException;
import 'dart:math' show Random;
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/api/api_logging_interceptor.dart';
import 'package:unboundchat/services/hermes/hermes_relay_client.dart';
import 'package:unboundchat/services/hermes/hermes_relay_media.dart';
import 'package:unboundchat/services/hermes/hermes_relay_reachability.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

const _schedule = [
  Duration(seconds: 1),
  Duration(seconds: 2),
  Duration(seconds: 4),
  Duration(seconds: 8),
  Duration(seconds: 16),
  Duration(seconds: 30),
];

void main() {
  group('hermesRelayBackoffDelay', () {
    test('gateways retry at spread times within the existing cap', () {
      final random = Random(19);
      final delays = [
        for (var gateway = 0; gateway < 20; gateway++)
          hermesRelayBackoffDelay(
            schedule: const [Duration(minutes: 5)],
            attempt: 0,
            extended: true,
            cap: const Duration(minutes: 5),
            jitter: true,
            random: random,
          ),
      ];

      expect(delays.toSet().length, greaterThan(1));
      expect(
        delays,
        everyElement(
          greaterThanOrEqualTo(const Duration(minutes: 3, seconds: 45)),
        ),
      );
      expect(
        delays,
        everyElement(lessThanOrEqualTo(const Duration(minutes: 5))),
      );
    });

    test('Retry-After remains a strict floor with jitter', () {
      final delay = hermesRelayBackoffDelay(
        schedule: const [Duration(seconds: 10)],
        attempt: 0,
        extended: true,
        cap: const Duration(minutes: 5),
        retryAfter: const Duration(seconds: 9),
        jitter: true,
        random: Random(1),
      );
      expect(delay, greaterThanOrEqualTo(const Duration(seconds: 9)));
      expect(delay, lessThanOrEqualTo(const Duration(seconds: 10)));
    });

    test('an unreachable relay backs off to the cap and holds it', () {
      final delays = [
        for (var attempt = 0; attempt < 14; attempt++)
          hermesRelayBackoffDelay(
            schedule: _schedule,
            attempt: attempt,
            extended: true,
            cap: const Duration(minutes: 5),
          ).inSeconds,
      ];

      expect(delays, [
        1,
        2,
        4,
        8,
        16,
        30,
        60,
        120,
        240,
        300,
        300,
        300,
        300,
        300,
      ]);
    });

    test('a reachable relay keeps the configured schedule tail', () {
      expect(
        hermesRelayBackoffDelay(
          schedule: _schedule,
          attempt: 40,
          extended: false,
          cap: const Duration(minutes: 5),
        ),
        const Duration(seconds: 30),
      );
    });

    test('the cap never shortens a configured delay', () {
      expect(
        hermesRelayBackoffDelay(
          schedule: const [Duration(hours: 1)],
          attempt: 7,
          extended: true,
          cap: const Duration(minutes: 5),
        ),
        const Duration(hours: 1),
      );
      expect(
        hermesRelayBackoffDelay(
          schedule: const [Duration.zero],
          attempt: 1 << 20,
          extended: true,
          cap: const Duration(minutes: 5),
        ),
        Duration.zero,
      );
    });

    test('Retry-After is a floor, never a ceiling', () {
      expect(
        hermesRelayBackoffDelay(
          schedule: _schedule,
          attempt: 0,
          extended: true,
          cap: const Duration(minutes: 5),
          retryAfter: const Duration(seconds: 45),
        ),
        const Duration(seconds: 45),
      );
      expect(
        hermesRelayBackoffDelay(
          schedule: _schedule,
          attempt: 9,
          extended: true,
          cap: const Duration(minutes: 5),
          retryAfter: const Duration(seconds: 1),
        ),
        const Duration(minutes: 5),
      );
    });
  });

  group('classifyHermesRelayFailure', () {
    test('separates outages, throttling and everything else', () {
      expect(
        classifyHermesRelayFailure(
          const HermesRelayTransportException(
            HermesRelayTransportFailure.networkUnavailable,
          ),
        ),
        HermesRelayFailureClass.reachability,
      );
      expect(
        classifyHermesRelayFailure(
          const HermesRelayTransportException(
            HermesRelayTransportFailure.remoteRejected,
            statusCode: 429,
          ),
        ),
        HermesRelayFailureClass.throttled,
      );
      expect(
        classifyHermesRelayFailure(const HermesRelayMediaHttpFailure(503)),
        HermesRelayFailureClass.throttled,
      );
      expect(
        classifyHermesRelayFailure(
          const HermesRelayTransportException(
            HermesRelayTransportFailure.remoteRejected,
            statusCode: 409,
          ),
        ),
        HermesRelayFailureClass.other,
      );
      expect(
        classifyHermesRelayFailure(const HermesRelayMediaHttpFailure(410)),
        HermesRelayFailureClass.other,
      );
      expect(
        classifyHermesRelayFailure(
          DioException.connectionError(
            requestOptions: RequestOptions(),
            reason: 'refused',
          ),
        ),
        HermesRelayFailureClass.reachability,
      );
      expect(
        classifyHermesRelayFailure(
          DioException(
            requestOptions: RequestOptions(),
            error: const SocketException('reset'),
          ),
        ),
        HermesRelayFailureClass.reachability,
      );
    });
  });

  group('HermesRelayRequestLogGate', () {
    test(
      'a sustained outage logs a bounded number of lines per minute',
      () async {
        var clock = DateTime.utc(2026, 9, 22, 11);
        final adapter = _ScriptedAdapter();
        final start = clock;
        final dio = _gatedDio(adapter, () => clock);
        final logs = _captureEvents(() => clock.difference(start));

        // One refused request per second for 30 minutes: the old behaviour
        // was one ERROR per request, 1,800 lines.
        for (var second = 0; second < 1800; second++) {
          await expectLater(
            dio.get<void>('https://relay.example.test/v1/relay/gateways'),
            throwsA(isA<DioException>()),
          );
          clock = clock.add(const Duration(seconds: 1));
        }

        expect(_ids(logs, LogEvents.apiProviderFailed.id), isEmpty);
        final degraded = _ids(
          logs,
          LogEvents.apiHermesRelayReachabilityDegraded.id,
        );
        expect(degraded.first.data?['operation'], 'unreachable');
        expect(degraded.first.data?['failureCount'], '1');
        // First failure, then one summary per five minutes (t=5..25 min).
        expect(degraded, hasLength(6));
        final perMinute = <int, int>{};
        for (final entry in degraded.skip(1)) {
          expect(entry.data?['operation'], 'unreachable_summary');
        }
        for (final minute in logs.map((entry) => entry.minute)) {
          perMinute[minute] = (perMinute[minute] ?? 0) + 1;
        }
        expect(perMinute.values.every((count) => count <= 1), isTrue);
        expect(degraded.last.data?['failureCount'], '1501');
        expect(degraded.last.data?['suppressedCount'], '299');

        adapter.refuse = false;
        await dio.get<void>('https://relay.example.test/v1/relay/gateways');
        final recovered = _ids(logs, LogEvents.apiHermesRelayReachabilityOk.id);
        expect(recovered, hasLength(1));
        expect(recovered.single.data?['failureCount'], '1800');
        expect(recovered.single.data?['downMs'], '1800000');

        adapter.refuse = true;
        await expectLater(
          dio.get<void>('https://relay.example.test/v1/relay/gateways'),
          throwsA(isA<DioException>()),
        );
        expect(
          _ids(
            logs,
            LogEvents.apiHermesRelayReachabilityDegraded.id,
          ).last.data?['operation'],
          'unreachable',
        );
      },
    );

    test('an HTTP rejection still reaches the provider failure log', () async {
      final adapter = _ScriptedAdapter()
        ..refuse = false
        ..status = 429;
      final dio = _gatedDio(adapter, () => DateTime.utc(2026, 9, 22));
      final logs = _captureEvents(() => Duration.zero);

      await expectLater(
        dio.put<void>('https://relay.example.test/v1/relay/x'),
        throwsA(isA<DioException>()),
      );

      expect(_ids(logs, LogEvents.apiProviderFailed.id), hasLength(1));
      expect(
        _ids(logs, LogEvents.apiHermesRelayReachabilityDegraded.id),
        isEmpty,
      );
    });
  });
}

Dio _gatedDio(_ScriptedAdapter adapter, DateTime Function() now) {
  final dio = Dio()..httpClientAdapter = adapter;
  dio.interceptors
    ..add(HermesRelayRequestLogGate(now: now))
    // attachTo is release-only; install the logger directly like the
    // diagnostics coverage test does.
    ..add(ApiLoggingInterceptor());
  addTearDown(() => dio.close(force: true));
  return dio;
}

typedef _Captured = ({String event, Map<String, Object?>? data, int minute});

/// [elapsed] reads the test's simulated clock, never the wall clock.
List<_Captured> _captureEvents(Duration Function() elapsed) {
  final captured = <_Captured>[];
  AppLogger.instance.installBreadcrumbSink((eventName, {category, type, data}) {
    if (category != 'app') return;
    captured.add((event: eventName, data: data, minute: elapsed().inMinutes));
  });
  addTearDown(AppLogger.instance.clearBreadcrumbSink);
  return captured;
}

List<_Captured> _ids(List<_Captured> logs, String id) =>
    logs.where((entry) => entry.event == id).toList(growable: false);

final class _ScriptedAdapter implements HttpClientAdapter {
  bool refuse = true;
  int status = 200;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (refuse) {
      throw DioException.connectionError(
        requestOptions: options,
        reason: 'synthetic refusal',
      );
    }
    return ResponseBody.fromString(
      '{}',
      status,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
