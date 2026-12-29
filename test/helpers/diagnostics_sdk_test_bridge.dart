// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:sentry_flutter/sentry_flutter.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:unbound_platform/src/diagnostics_privacy.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';

/// Keeps existing SDK payload canary tests at the Play boundary.
extension SentryPrivacyTestOptions on SentryService {
  /// Exercises the real Play serializer with the shared host privacy policy.
  void configurePrivacyOptionsForTesting(SentryFlutterOptions options) {
    PlayDiagnosticsPrivacy(privacyPolicy).configurePrivacyOptions(options);
  }

  /// Reads the SDK-free environment selected by the host.
  void configureEnvironmentForTesting(SentryFlutterOptions options) {
    options.environment = diagnosticsEnvironment;
  }
}

/// Adapts old payload spies while production code uses SDK-free port values.
class SdkTestSentryService extends SentryService {
  /// Uses the same host consent and queue implementation as production.
  SdkTestSentryService({required super.analytics, super.crashProbeEnabled});

  @override
  Future<void> configureSdkContext(DiagnosticContext context) async {
    await configureSdkScope((scope) async {
      if (context.clearIdentity) {
        await scope.setUser(null);
        await scope.removeTag('session_id');
        return;
      }
      if (context.replaceIdentity || context.deviceId != null) {
        await scope.setUser(
          context.deviceId == null ? null : SentryUser(id: context.deviceId),
        );
      }
      for (final entry in context.tags.entries) {
        await scope.setTag(entry.key, entry.value);
      }
    });
  }

  /// Existing tests can inspect the final SDK scope without SDK types in lib.
  FutureOr<void> configureSdkScope(ScopeCallback callback) =>
      callback(Scope(SentryOptions()));

  @override
  Future<String?> captureSdkException({
    required Object throwable,
    StackTrace? stackTrace,
    required DiagnosticContext context,
  }) async {
    final id = await captureExceptionForTest(
      throwable: throwable,
      stackTrace: stackTrace,
      withScope: (scope) {
        for (final entry in context.tags.entries) {
          scope.setTag(entry.key, entry.value);
        }
        scope.setUser(
          context.deviceId == null ? null : SentryUser(id: context.deviceId),
        );
      },
    );
    return id.toString();
  }

  /// Existing exception spies retain their SDK-specific assertions here.
  Future<SentryId> captureExceptionForTest({
    required Object throwable,
    StackTrace? stackTrace,
    ScopeCallback? withScope,
  }) async => const SentryId.empty();

  @override
  Future<void> addSdkBreadcrumb(DiagnosticBreadcrumb breadcrumb) =>
      recordSdkBreadcrumbForTest(
        Breadcrumb(
          message: breadcrumb.message,
          category: breadcrumb.category,
          type: breadcrumb.type,
          timestamp: breadcrumb.timestamp,
          data: breadcrumb.data,
        ),
      );

  /// Existing breadcrumb spies inspect the transport representation here.
  Future<void> recordSdkBreadcrumbForTest(Breadcrumb breadcrumb) async {}

  @override
  Future<String?> captureReport(DiagnosticReport report) async =>
      (await captureEvent(
        SentryEvent(
          message: SentryMessage(report.message),
          level: switch (report.level) {
            DiagnosticLevel.info => SentryLevel.info,
            DiagnosticLevel.warning => SentryLevel.warning,
            DiagnosticLevel.error => SentryLevel.error,
          },
          tags: Map.of(report.tags),
          fingerprint: report.fingerprint,
        ),
      )).toString();

  /// Existing event spies inspect the transport representation here.
  Future<SentryId> captureEvent(SentryEvent event) async => event.eventId;
}
