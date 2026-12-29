// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:developer' as developer;

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../analytics/route_breadcrumbs.dart';
import '../logging/app_logger.dart';
import '../logging/failure_diagnosis.dart';
import '../../core/errors/exceptions.dart';
import '../../shared/providers/connectivity_monitor.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../privacy/ai_transfer_client_admission.dart';

/// [RequestOptions.extra] key a caller sets to `true` when it will retry a
/// failure of this request itself (bounded, caller-owned retry loop).
///
/// Such a failure is logged as [LogEvents.apiProviderDegraded] rather than
/// [LogEvents.apiProviderFailed], so an attempt that is retried and then
/// succeeds leaves no error behind. A caller that sets it owns the terminal
/// failure: when it decides not to retry after all, it must log that failure
/// at error level itself. Either leave it unset (or `false`) on the last
/// attempt, or keep it set and log every terminal failure in the caller
/// (Gemini, OpenRouter streamMessage and PresignedS3BlobStore.putObject do
/// this, so debug builds, where this interceptor is silent, log it too).
const apiCallerRetriesFailureOption = 'unboundApiCallerRetriesFailure';

/// The client will complete HTTP diagnostics after parsing a streamed refusal
/// with [ApiLoggingInterceptor.completeStreamFailure]. If parsing is abandoned,
/// the interceptor records the status-based diagnosis after five seconds.
const apiCallerParsesStreamFailureOption =
    'unboundApiCallerParsesStreamFailure';

/// Release-only, metadata-only diagnostics for provider HTTP failures.
///
/// Headers and query parameters are never inspected. The shared diagnosis
/// recognizes fixed credential-rejection discriminators in error bodies; only
/// its allowlisted code is exported, never response content. In particular,
/// query parameters can contain provider API keys.
final class ApiLoggingInterceptor extends Interceptor {
  ApiLoggingInterceptor({AppLogger? logger})
    : _logger = logger ?? AppLogger.instance;

  static const _requestTimerKey = 'unboundApiLoggingRequestTimer';
  static const _streamFailureKey = 'unboundApiLoggingStreamFailure';

  /// Completes deferred HTTP diagnostics after the client parses its error body.
  /// The interceptor never reads the stream. Removing the callback makes this
  /// completion idempotent and keeps the original HTTP event's logging owner.
  static void completeStreamFailure(
    DioException error, {
    required bool modelUnavailable,
    FailureDiagnosis? parsedDiagnosis,
  }) {
    final record = error.requestOptions.extra.remove(_streamFailureKey);
    if (record is void Function(bool, FailureDiagnosis?)) {
      record(modelUnavailable, parsedDiagnosis);
    }
  }

  final AppLogger _logger;

  /// Exercises the real release attachment path in debug-mode unit tests.
  @visibleForTesting
  static bool debugForceAttach = false;

  /// Attaches production diagnostics without overlapping the debug-only
  /// [SessionLogger] network trace.
  static void attachTo(Dio dio) {
    var enabled = kReleaseMode;
    assert(() {
      enabled = enabled || debugForceAttach;
      return true;
    }());
    if (!enabled) return;
    dio.interceptors.add(ApiLoggingInterceptor());
  }

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    _guardDiagnostics(() {
      options.extra[_requestTimerKey] = Stopwatch()..start();
    });
    handler.next(options);
  }

  @override
  void onResponse(
    Response<dynamic> response,
    ResponseInterceptorHandler handler,
  ) {
    _guardDiagnostics(() {
      _takeTimer(response.requestOptions)?.stop();
    });
    // validateStatus can admit error responses; only HTTP success is positive
    // evidence. No request metadata crosses into device connectivity state.
    final status = response.statusCode;
    if (status != null && status >= 200 && status < 300) {
      ConnectivityMonitor.reportTrafficSuccess();
    }
    handler.next(response);
  }

  @override
  void onError(DioException err, ErrorInterceptorHandler handler) {
    _guardDiagnostics(() {
      final timer = _takeTimer(err.requestOptions);
      timer?.stop();
      final elapsed = timer?.elapsed ?? Duration.zero;
      final path = TelemetryBreadcrumbNormalizer.httpPathToken(
        err.requestOptions.uri,
      );
      final directProviderStream = const {
        'openrouter.chat',
        'gemini.stream',
        'self_hosted.chat',
        'codex.responses',
      }.contains(path);
      if (err.requestOptions.extra[apiCallerParsesStreamFailureOption] ==
              true &&
          (directProviderStream || path == 'free_tier.chat') &&
          err.response?.statusCode == 403 &&
          err.requestOptions.responseType == ResponseType.stream &&
          err.response?.data is ResponseBody) {
        // Only the client can classify a streamed refusal. The deadline
        // owns completion even if cancellation, disposal or a stalled reader
        // prevents the client from reaching its finally. Both paths remove the
        // same callback before logging, so a late parser cannot log twice.
        Timer? fallback;
        err.requestOptions.extra[_streamFailureKey] =
            (bool modelUnavailable, FailureDiagnosis? parsedDiagnosis) {
              fallback?.cancel();
              _guardDiagnostics(
                () => _recordFailure(
                  err,
                  elapsed,
                  parsedModelUnavailable: modelUnavailable,
                  directProviderDiagnosis: parsedDiagnosis,
                ),
              );
            };
        fallback = Timer(
          const Duration(seconds: 5),
          () => completeStreamFailure(
            err,
            modelUnavailable: false,
            parsedDiagnosis: directProviderStream
                ? directProviderAccessDeniedDiagnosis
                : null,
          ),
        );
      } else {
        _recordFailure(err, elapsed);
      }
    });
    handler.next(err);
  }

  void _recordFailure(
    DioException err,
    Duration elapsed, {
    bool parsedModelUnavailable = false,
    FailureDiagnosis? directProviderDiagnosis,
  }) {
    final uri = err.requestOptions.uri;
    final host = TelemetryBreadcrumbNormalizer.httpHostToken(uri.host);
    final path = TelemetryBreadcrumbNormalizer.httpPathToken(uri);
    final admission = err.error;
    final body = err.response?.data;
    // The proxy's stable rejection discriminator, never its message text.
    final modelRefused =
        parsedModelUnavailable ||
        err.response?.statusCode == 403 &&
            path == 'free_tier.chat' &&
            body is Map &&
            body['code'] == 'free_tier_bad_request' &&
            body['reason'] == 'model_unavailable';
    final event =
        admission is AiTransferAdmissionException &&
            admission.reason != AiTransferAdmissionFailure.unavailable
        ? LogEvents.apiProviderBlocked
        : admission is AiTransferAdmissionException
        ? LogEvents.apiProviderFailed
        : failureIsCancelled(err)
        ? LogEvents.apiProviderCancelled
        : failureIsTimedOut(err)
        ? LogEvents.apiProviderTimedOut
        : failureIsUnavailable(err) ||
              err.requestOptions.extra[apiCallerRetriesFailureOption] == true
        ? LogEvents.apiProviderDegraded
        : LogEvents.apiProviderFailed;

    _logger.addBreadcrumb(
      event.id,
      category: 'http',
      type: 'http',
      // snake_case, unlike the structured log fields below. Breadcrumb data
      // is scrubbed by a different rule than the telemetry field grammar:
      // SentryService._scrubBreadcrumbData admits only keys matching
      // ^[a-z][a-z0-9_]{0,31}$, so camelCase keys are silently dropped and
      // the breadcrumb arrives carrying nothing but the host.
      data: {
        'status_code': err.response?.statusCode,
        'elapsed_ms': elapsed.inMilliseconds,
        'host': host,
      },
    );

    _logger.event(
      event,
      fields: {
        ...apiRequestFailureFields(
          method: err.requestOptions.method,
          host: host,
          path: path,
          statusCode: err.response?.statusCode,
          elapsed: elapsed,
          dioExceptionType: err.type,
        ),
        ...failureReasonFields(
          err,
          fallbackCode: AppErrorCode.providerApiError,
        ),
        if (modelRefused) ...{
          'reason': LogValue.token('model_unavailable'),
          'errorCode': LogValue.errorCode(AppErrorCode.providerModelNotFound),
        },
        if (directProviderDiagnosis case final diagnosis?) ...{
          'reason': LogValue.token(diagnosis.reason),
          'errorCode': LogValue.errorCode(diagnosis.code),
        },
      },
      error: err.error ?? err,
    );
  }

  Stopwatch? _takeTimer(RequestOptions options) {
    final value = options.extra.remove(_requestTimerKey);
    return value is Stopwatch ? value : null;
  }

  void _guardDiagnostics(void Function() operation) {
    runZonedGuarded<void>(operation, (error, stackTrace) {
      developer.log(
        'API diagnostics failed',
        name: 'unboundchat.api.logging',
        error: LogValue.errorType(error).encoded,
      );
    });
  }
}
