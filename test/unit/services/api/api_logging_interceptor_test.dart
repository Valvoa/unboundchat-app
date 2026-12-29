// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:convert';

import 'package:unboundchat/services/analytics/supabase_config.dart';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/api/api_logging_interceptor.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/privacy/ai_transfer_client_admission.dart';
import 'package:unboundchat/shared/providers/connectivity_monitor.dart';

import '../../../helpers/service_failure_logs.dart';

final class _ResponseAdapter implements HttpClientAdapter {
  _ResponseAdapter(this.status, {this.body = ''});
  final String body;
  final int status;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => ResponseBody.fromString(
    body,
    status,
    headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    },
  );

  @override
  void close({bool force = false}) {}
}

final class _RejectedRequestAdapter implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    return ResponseBody.fromString(
      '{"error":"SECRET_RESPONSE_BODY"}',
      401,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// Fails every request before the wire with a consent-admission refusal.
final class _AdmissionRefusingAdapter implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    throw const AiTransferAdmissionException(
      AiTransferAdmissionFailure.unavailable,
    );
  }

  @override
  void close({bool force = false}) {}
}

final class _FaultAdapter implements HttpClientAdapter {
  _FaultAdapter(this.type, this.cause, this.status);
  final DioExceptionType type;
  final Object? cause;
  final int? status;
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    throw DioException(
      requestOptions: options,
      type: type,
      error: cause,
      response: status == null
          ? null
          : Response(requestOptions: options, statusCode: status),
    );
  }

  @override
  void close({bool force = false}) {}
}

Future<({AppLogger logger, File file})> _fileLogger() async {
  final directory = await Directory(
    'build',
  ).createTemp('unboundchat-api-interceptor-retry-');
  addTearDown(() async {
    if (await directory.exists()) {
      await directory.delete(recursive: true);
    }
  });
  final logFile = File('${directory.path}/app_logs.txt');
  await logFile.create();
  return (logger: AppLogger.forTesting(logFile: logFile), file: logFile);
}

Future<List<String>> _loggedEventIds(
  ({AppLogger logger, File file}) log,
) async {
  await log.logger.waitForPendingWrites();
  final output = await log.file.readAsString();
  return RegExp(
    r'event=(api\.provider\.[a-z]+)',
  ).allMatches(output).map((match) => match.group(1)!).toList();
}

Future<void> _completeHttp(WidgetTester tester, Future<void> request) async {
  var completed = false;
  final completion = request.whenComplete(() => completed = true);
  for (var i = 0; i < 20 && !completed; i++) {
    await tester.pump(Duration.zero);
  }
  expect(completed, isTrue, reason: 'in-memory HTTP adapter must complete');
  await completion;
}

void main() {
  for (final scenario in [
    (
      status: 403,
      free: true,
      code: 'free_tier_bad_request',
      reason: 'model_unavailable',
      refusal: true,
    ),
    (
      status: 403,
      free: true,
      code: 'free_tier_bad_request',
      reason: 'messages_invalid',
      refusal: false,
    ),
    (
      status: 401,
      free: true,
      code: 'free_tier_bad_request',
      reason: 'model_unavailable',
      refusal: false,
    ),
    (
      status: 403,
      free: false,
      code: 'free_tier_bad_request',
      reason: 'model_unavailable',
      refusal: false,
    ),
    (
      status: 403,
      free: true,
      code: 'auth_error',
      reason: 'model_unavailable',
      refusal: false,
    ),
  ]) {
    test('HTTP refusal diagnosis $scenario', () async {
      final log = await _fileLogger();
      final dio = Dio()
        ..httpClientAdapter = _ResponseAdapter(
          scenario.status,
          body: jsonEncode({
            'code': scenario.code,
            'reason': scenario.reason,
            'message': 'PRIVATE_RESPONSE_CANARY model_unavailable',
          }),
        );
      addTearDown(() => dio.close(force: true));
      dio.interceptors.add(ApiLoggingInterceptor(logger: log.logger));
      final url = scenario.free
          ? '${SupabaseConfig.supabaseUrl}/functions/v1/free-tier-proxy/chat/completions'
          : 'https://api.openai.com/v1/chat/completions';
      await expectLater(
        dio.post<void>(
          url,
          options: Options(extra: {apiCallerRetriesFailureOption: true}),
        ),
        throwsA(isA<DioException>()),
      );
      await log.logger.waitForPendingWrites();
      final output = await log.file.readAsString();
      expect(output, contains('event=api.provider.degraded'));
      expect(
        output,
        contains(
          scenario.refusal
              ? 'reason=model_unavailable'
              : 'reason=http_auth_rejected',
        ),
      );
      expect(
        output,
        contains(
          scenario.refusal
              ? 'errorCode=provider_model_not_found'
              : 'errorCode=provider_authentication_failed',
        ),
      );
      if (scenario.refusal) {
        expect(output, isNot(contains('http_auth_rejected')));
      }
      expect(output, isNot(contains('PRIVATE_RESPONSE_CANARY')));
    });
  }

  testWidgets(
    'HTTP successes keep stale offline evidence overridden until loss',
    (tester) async {
      final logs = captureServiceFailureLogs();
      final monitor = ConnectivityMonitor(() async => NetworkStatus.offline);
      final statuses = <NetworkStatus>[];
      final subscription = monitor.stream.listen(statuses.add);
      final dio = Dio()..httpClientAdapter = _ResponseAdapter(204);
      ApiLoggingInterceptor.debugForceAttach = true;
      ApiLoggingInterceptor.attachTo(dio);
      ApiLoggingInterceptor.debugForceAttach = false;
      addTearDown(() async {
        monitor.dispose();
        await subscription.cancel();
        dio.close(force: true);
      });
      await tester.pump();
      expect(statuses.last, NetworkStatus.offline);

      for (var i = 0; i < 4; i++) {
        final request = dio.get<void>('https://api.openai.com/v1/models');
        await tester.pump();
        await _completeHttp(tester, request);
        await tester.pump();
        expect(statuses.last, NetworkStatus.online);
        monitor.observe(NetworkStatus.offline);
        await monitor.refresh('send');
        await tester.pump(const Duration(seconds: 10));
        expect(statuses.last, NetworkStatus.online);
      }
      // Forty seconds have elapsed: the last success, not the first, owns expiry.
      await tester.pump(const Duration(seconds: 4));
      expect(statuses.last, NetworkStatus.online);
      await tester.pump(const Duration(seconds: 1));
      expect(statuses.last, NetworkStatus.offline);
      expect(
        logs.any(
          (line) =>
              line.contains('event=api.connectivity_offline.ok') &&
              line.contains('source=traffic'),
        ),
        isTrue,
      );
      expect(
        logs.any(
          (line) =>
              line.contains('event=api.connectivity_offline.degraded') &&
              line.contains('source=traffic_expired'),
        ),
        isTrue,
      );
      monitor.dispose();
      await tester.pump();
    },
  );

  for (final status in [200, 204, 401, 503]) {
    testWidgets('HTTP $status counts only successful responses as online', (
      tester,
    ) async {
      final monitor = ConnectivityMonitor(() async => NetworkStatus.offline);
      final statuses = <NetworkStatus>[];
      final subscription = monitor.stream.listen(statuses.add);
      // Some clients accept error statuses. onResponse alone is not success.
      final dio = Dio(BaseOptions(validateStatus: (_) => true))
        ..httpClientAdapter = _ResponseAdapter(status);
      dio.interceptors.add(ApiLoggingInterceptor());
      addTearDown(() async {
        monitor.dispose();
        await subscription.cancel();
        dio.close(force: true);
      });
      await tester.pump();
      final request = dio.get<void>('https://api.openai.com/v1/models');
      await tester.pump();
      await _completeHttp(tester, request);
      await tester.pump();
      expect(
        statuses.last,
        status < 300 ? NetworkStatus.online : NetworkStatus.offline,
      );
      monitor.dispose();
      await tester.pump();
    });
  }

  testWidgets(
    'HTTP timeout cannot recover offline or extend traffic evidence',
    (tester) async {
      final monitor = ConnectivityMonitor(() async => NetworkStatus.offline);
      final statuses = <NetworkStatus>[];
      final subscription = monitor.stream.listen(statuses.add);
      final dio = Dio()
        ..httpClientAdapter = _FaultAdapter(
          DioExceptionType.receiveTimeout,
          null,
          null,
        );
      dio.interceptors.add(ApiLoggingInterceptor());
      addTearDown(() async {
        monitor.dispose();
        await subscription.cancel();
        dio.close(force: true);
      });
      await tester.pump();
      final failure = expectLater(
        dio.get<void>('https://api.openai.com/v1/models'),
        throwsA(isA<DioException>()),
      );
      await tester.pump();
      await _completeHttp(tester, failure);
      expect(statuses.last, NetworkStatus.offline);
      ConnectivityMonitor.reportTrafficSuccess();
      await tester.pump(const Duration(seconds: 10));
      final laterFailure = expectLater(
        dio.get<void>('https://api.openai.com/v1/models'),
        throwsA(isA<DioException>()),
      );
      await tester.pump();
      await _completeHttp(tester, laterFailure);
      await tester.pump(const Duration(seconds: 5));
      expect(statuses.last, NetworkStatus.offline);
      monitor.dispose();
      await tester.pump();
    },
  );

  for (final entry in [
    (
      DioExceptionType.cancel,
      null,
      null,
      'cancelled',
      'provider_cancelled',
      'request_cancelled',
    ),
    (
      DioExceptionType.receiveTimeout,
      null,
      null,
      'timed_out',
      'provider_timeout',
      'deadline_exceeded',
    ),
    (
      DioExceptionType.connectionError,
      const SocketException('Network is unreachable'),
      null,
      'degraded',
      'network_unavailable',
      'network_unavailable',
    ),
    (
      DioExceptionType.connectionError,
      const SocketException('Connection refused', osError: OSError('', 111)),
      null,
      'failed',
      'provider_network_error',
      'connection_refused',
    ),
    (
      DioExceptionType.badResponse,
      null,
      503,
      'failed',
      'provider_service_unavailable',
      'http_server_error',
    ),
    (
      DioExceptionType.badResponse,
      null,
      429,
      'failed',
      'provider_rate_limited',
      'http_rate_limited',
    ),
  ]) {
    test(
      'HTTP ${entry.$1} ${entry.$3} retains its cause and correct outcome',
      () async {
        final log = await _fileLogger();
        final dio = Dio()
          ..httpClientAdapter = _FaultAdapter(entry.$1, entry.$2, entry.$3);
        dio.interceptors.add(ApiLoggingInterceptor(logger: log.logger));
        await expectLater(
          dio.get<void>('https://api.openai.com/v1/models'),
          throwsA(isA<DioException>()),
        );
        await log.logger.waitForPendingWrites();
        final output = await log.file.readAsString();
        expect(output, contains('event=api.provider.${entry.$4}'));
        expect(output, contains('errorCode=${entry.$5}'));
        expect(output, contains('reason=${entry.$6}'));
      },
    );
  }

  test('failure event contains only sanitized request metadata', () async {
    final directory = await Directory(
      'build',
    ).createTemp('unboundchat-api-interceptor-');
    addTearDown(() async {
      if (await directory.exists()) {
        await directory.delete(recursive: true);
      }
    });
    final logFile = File('${directory.path}/app_logs.txt');
    await logFile.create();
    final logger = AppLogger.forTesting(logFile: logFile);
    final dio = Dio(BaseOptions(baseUrl: 'https://api.openai.com/v1'));
    dio.httpClientAdapter = _RejectedRequestAdapter();
    dio.interceptors.add(ApiLoggingInterceptor(logger: logger));

    await expectLater(
      dio.post<void>(
        '/models',
        queryParameters: {'key': 'SECRET_QUERY_KEY'},
        data: {'prompt': 'SECRET_REQUEST_BODY'},
        options: Options(
          headers: {'Authorization': 'Bearer SECRET_HEADER_KEY'},
        ),
      ),
      throwsA(isA<DioException>()),
    );
    await logger.waitForPendingWrites();

    final output = await logFile.readAsString();
    expect(
      output,
      matches(
        RegExp(
          'event=${RegExp.escape(LogEvents.apiProviderFailed.id)} '
          r'operation=http_request method=post host=openai '
          r'path=openai_models statusCode=401 '
          r'elapsedMs=\d+ dioType=bad_response reason=http_auth_rejected '
          r'errorRuntimeType=DioException errorCode=provider_authentication_failed '
          r'errorType=DioException',
        ),
      ),
    );
    expect(output, isNot(contains('SECRET_QUERY_KEY')));
    expect(output, isNot(contains('SECRET_REQUEST_BODY')));
    expect(output, isNot(contains('SECRET_RESPONSE_BODY')));
    expect(output, isNot(contains('SECRET_HEADER_KEY')));
    expect(output, isNot(contains('?key=')));
  });

  test(
    'HTTP breadcrumb has status elapsed and host without path or query',
    () async {
      final directory = await Directory(
        'build',
      ).createTemp('unboundchat-http-breadcrumb-');
      addTearDown(() async {
        if (await directory.exists()) {
          await directory.delete(recursive: true);
        }
      });
      final logFile = File('${directory.path}/app_logs.txt');
      await logFile.create();
      final logger = AppLogger.forTesting(logFile: logFile);
      final breadcrumbs =
          <
            ({
              String event,
              String? category,
              String? type,
              Map<String, Object?>? data,
            })
          >[];
      logger.installBreadcrumbSink((eventName, {category, type, data}) {
        breadcrumbs.add((
          event: eventName,
          category: category,
          type: type,
          data: data,
        ));
      });
      addTearDown(logger.clearBreadcrumbSink);
      final dio = Dio();
      dio.httpClientAdapter = _RejectedRequestAdapter();
      dio.interceptors.add(ApiLoggingInterceptor(logger: logger));
      const filename = 'quarterly-planning.pdf';
      const uuid = '550e8400-e29b-41d4-a716-446655440000';
      const querySecret = 'SECRET_QUERY_KEY';

      await expectLater(
        dio.get<void>(
          'https://openrouter.ai/api/v1/files/$filename/$uuid'
          '?key=$querySecret',
        ),
        throwsA(isA<DioException>()),
      );

      final breadcrumb = breadcrumbs.singleWhere(
        (item) => item.category == 'http',
      );
      expect(breadcrumb.event, LogEvents.apiProviderFailed.id);
      expect(breadcrumb.type, 'http');
      // snake_case: SentryService._scrubBreadcrumbData admits only
      // ^[a-z][a-z0-9_]{0,31}$, so a camelCase key would be dropped and this
      // breadcrumb would arrive carrying nothing but the host.
      expect(breadcrumb.data, containsPair('status_code', 401));
      expect(breadcrumb.data, contains('elapsed_ms'));
      expect(breadcrumb.data, containsPair('host', 'openrouter'));
      final serialized = breadcrumb.toString();
      expect(serialized, isNot(contains(filename)));
      expect(serialized, isNot(contains(uuid)));
      expect(serialized, isNot(contains(querySecret)));
      expect(serialized, isNot(contains('/api/v1/files')));
    },
  );

  test(
    'unknown path and personal host never reach diagnostic fields',
    () async {
      final directory = await Directory(
        'build',
      ).createTemp('unboundchat-http-personal-host-');
      addTearDown(() async {
        if (await directory.exists()) {
          await directory.delete(recursive: true);
        }
      });
      final logFile = File('${directory.path}/app_logs.txt');
      await logFile.create();
      final logger = AppLogger.forTesting(logFile: logFile);
      final dio = Dio();
      dio.httpClientAdapter = _RejectedRequestAdapter();
      dio.interceptors.add(ApiLoggingInterceptor(logger: logger));
      const host = 'homelab.someones-name.duckdns.org';
      const filename = 'family-archive.zip';
      const uuid = '550e8400-e29b-41d4-a716-446655440000';

      await expectLater(
        dio.get<void>('https://$host/private/$filename/$uuid'),
        throwsA(isA<DioException>()),
      );
      await logger.waitForPendingWrites();

      final output = await logFile.readAsString();
      expect(output, contains('host=user_configured'));
      expect(output, contains('path=endpoint_other'));
      expect(output, isNot(contains(host)));
      expect(output, isNot(contains(filename)));
      expect(output, isNot(contains(uuid)));
    },
  );

  group('caller-retried attempts', () {
    Future<List<String>> failOnce(
      ({AppLogger logger, File file}) log, {
      Map<String, Object?> extra = const {},
      HttpClientAdapter? adapter,
    }) async {
      final dio = Dio(BaseOptions(baseUrl: 'https://api.openai.com/v1'));
      dio.httpClientAdapter = adapter ?? _RejectedRequestAdapter();
      dio.interceptors.add(ApiLoggingInterceptor(logger: log.logger));
      await expectLater(
        dio.post<void>('/models', options: Options(extra: extra)),
        throwsA(isA<DioException>()),
      );
      return _loggedEventIds(log);
    }

    test('a non-final retried attempt is degraded, never an error', () async {
      final log = await _fileLogger();
      final breadcrumbs = <String>[];
      log.logger.installBreadcrumbSink((eventName, {category, type, data}) {
        if (category == 'http') breadcrumbs.add(eventName);
      });
      addTearDown(log.logger.clearBreadcrumbSink);

      final events = await failOnce(
        log,
        extra: {apiCallerRetriesFailureOption: true},
      );

      expect(events, [LogEvents.apiProviderDegraded.id]);
      expect(breadcrumbs, [LogEvents.apiProviderDegraded.id]);
      final output = await log.file.readAsString();
      // Same sanitized field set as the error line.
      expect(
        output,
        matches(
          RegExp(
            'event=${RegExp.escape(LogEvents.apiProviderDegraded.id)} '
            r'operation=http_request method=post host=openai '
            r'path=openai_models statusCode=401 '
            r'elapsedMs=\d+ dioType=bad_response reason=http_auth_rejected '
            r'errorRuntimeType=DioException errorCode=provider_authentication_failed '
            r'errorType=DioException',
          ),
        ),
      );
    });

    test('the final attempt is still an error', () async {
      final log = await _fileLogger();

      final events = await failOnce(
        log,
        extra: {apiCallerRetriesFailureOption: false},
      );

      expect(events, [LogEvents.apiProviderFailed.id]);
    });

    test('an unmarked request is still an error', () async {
      final log = await _fileLogger();

      expect(await failOnce(log), [LogEvents.apiProviderFailed.id]);
    });

    test(
      'unavailable admission authority stays an error on a marked attempt',
      () async {
        final log = await _fileLogger();

        final events = await failOnce(
          log,
          extra: {apiCallerRetriesFailureOption: true},
          adapter: _AdmissionRefusingAdapter(),
        );

        expect(events, [LogEvents.apiProviderFailed.id]);
      },
    );
  });
}
