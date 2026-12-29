// SPDX-License-Identifier: MIT
import 'package:dio/dio.dart';
import 'package:unbound_platform/unbound_platform.dart';

import '../../../core/async/bounded.dart';
import '../../logging/log_events.dart';

/// Records HTTP state without passing URLs, requests or errors to diagnostics.
final class DiagnosticBreadcrumbInterceptor extends Interceptor {
  /// Uses the graph-selected sink unless a test supplies a fake.
  DiagnosticBreadcrumbInterceptor({CrashReportingPort? diagnostics})
    : _diagnostics = diagnostics ?? platformDiagnostics;

  final CrashReportingPort _diagnostics;

  void _record(DiagnosticLevel level) {
    if (!_diagnostics.isActive) return;
    runDetachedAction(
      action: () => _diagnostics.addBreadcrumb(
        DiagnosticRecord(code: 'http', level: level),
      ),
      event: LogEvents.analyticsSentryBreadcrumbDegraded,
    );
  }

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    _record(DiagnosticLevel.info);
    handler.next(options);
  }

  @override
  void onError(DioException err, ErrorInterceptorHandler handler) {
    _record(DiagnosticLevel.error);
    handler.next(err);
  }
}
