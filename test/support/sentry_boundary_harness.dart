// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:sentry_flutter/sentry_flutter.dart' as sentry;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unbound_platform/src/diagnostics.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

final class SentryBoundaryHarness {
  final adapter = PlayDiagnostics();
  final options = sentry.SentryFlutterOptions();
  final transport = BoundaryTransport();
  final ingress = <sentry.Breadcrumb>[];
  final sink = <sentry.Breadcrumb>[];
  final _pending = <Future<void>>[];

  Future<SentryService> start({sentry.EventProcessor? processor}) async {
    SharedPreferences.setMockInitialValues({});
    final analytics = AnalyticsService(emitRemotely: false);
    await analytics.setEnabled(true);
    final host = serviceFor(analytics, processor: processor);
    addTearDown(sentry.Sentry.close);
    addTearDown(host.dispose);
    await host.initialize(() {});
    expect(host.isActive, isTrue);
    return host;
  }

  SentryService serviceFor(
    AnalyticsService analytics, {
    sentry.EventProcessor? processor,
  }) => _BoundaryService(analytics, this, processor);

  Future<void> startSdk(
    DiagnosticsPrivacyPolicy policy, {
    sentry.EventProcessor? processor,
  }) async {
    adapter.configureOptionsForTesting(
      options,
      DiagnosticsConfiguration(
        endpoint: 'https://fixture@example.invalid/1',
        consentGranted: true,
        privacy: policy,
      ),
    );
    await sentry.Sentry.init((sdk) {
      sdk.dsn = options.dsn;
      sdk.transport = transport;
      sdk.sendClientReports = false;
      sdk.enableDeduplication = false;
      sdk.beforeSend = options.beforeSend;
      sdk.beforeBreadcrumb = (breadcrumb, hint) {
        // A deep copy keeps ingress exact if a hook edits the crumb in place.
        if (breadcrumb != null) {
          ingress.add(
            sentry.Breadcrumb.fromJson(
              jsonDecode(jsonEncode(breadcrumb.toJson()))
                  as Map<String, dynamic>,
            ),
          );
        }
        return options.beforeBreadcrumb!(breadcrumb, hint);
      };
      for (final integration in sdk.integrations) {
        sdk.removeIntegration(integration);
      }
      if (processor != null) sdk.addEventProcessor(processor);
    });
  }

  void watchBreadcrumbSink(SentryService host) {
    final logger = AppLogger.instance;
    logger.installBreadcrumbSink((message, {category, type, data}) {
      sink.add(
        sentry.Breadcrumb(
          message: message,
          category: category,
          type: type,
          data: data,
        ),
      );
      host.addBreadcrumb(message, category: category, type: type, data: data);
    });
    addTearDown(logger.clearBreadcrumbSink);
  }

  Future<Map<String, dynamic>> captureEmbeddedBreadcrumbs() async {
    await Future.wait(_pending);
    await adapter.captureReport(DiagnosticReport(message: 'application_error'));
    return transport.singleEvent();
  }
}

final class _BoundaryService extends SentryService {
  _BoundaryService(AnalyticsService analytics, this.harness, this.processor)
    : super(analytics: analytics, diagnostics: harness.adapter);

  final SentryBoundaryHarness harness;
  final sentry.EventProcessor? processor;

  @override
  bool get isSdkConfigured => true;

  @override
  Future<void> initializeSdk(PlatformAppRunner appRunner) async {
    await harness.startSdk(privacyPolicy, processor: processor);
    await appRunner();
  }

  @override
  Future<void> addSdkBreadcrumb(DiagnosticBreadcrumb breadcrumb) {
    final pending = super.addSdkBreadcrumb(breadcrumb);
    harness._pending.add(pending);
    return pending;
  }
}

final class BoundaryTransport extends sentry.Transport {
  final envelopes = <sentry.SentryEnvelope>[];

  @override
  Future<sentry.SentryId?> send(sentry.SentryEnvelope envelope) async {
    envelopes.add(envelope);
    return envelope.header.eventId;
  }

  Future<Map<String, dynamic>> singleEvent() async {
    final item = envelopes.single.items.single;
    return jsonDecode(utf8.decode(await item.dataFactory()))
        as Map<String, dynamic>;
  }
}
