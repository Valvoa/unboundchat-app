// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/agent/browser/browser_startup_diagnostics.dart';
import 'package:unboundchat/services/agent/browser/in_app_webview_browser_session_engine.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

import 'diagnostic_package_guard.dart';

// The real URL/DNS guards forbid loopback, about:blank and data: opens. Use a
// public HTTPS page instead of changing those guards for the diagnostic.
void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await requireDiagnosticPackage();
  });

  testWidgets('Android production browser opens, snapshots, closes, reopens', (
    tester,
  ) async {
    expect(Platform.isAndroid, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() async {
      // Same factory and persistent profile callback as the app provider. No
      // attachController, test URL policy, headless factory or native override.
      final engine = createBrowserSessionEngine(
        persistentSignIn: () async => true,
      );
      expect(engine, isA<InAppWebViewBrowserSessionEngine>());
      final native = engine as InAppWebViewBrowserSessionEngine;
      final service = AgentBrowserSessionService(engine: native);
      final diagnostics = <Map<String, Object?>>[];
      final logger = AppLogger.instance;
      logger.installBreadcrumbSink((event, {category, type, data}) {
        if (event != LogEvents.agentBrowserStartupDegraded.id &&
            event != LogEvents.agentBrowserStartupTimedOut.id) {
          return;
        }
        final record = <String, Object?>{'event': event, ...?data};
        diagnostics.add(record);
        // Only the production event's already-sanitized diagnostic fields.
        debugPrint(
          record.entries
              .map((entry) => '${entry.key}=${entry.value}')
              .join(' '),
        );
      });
      var stage = 'open';
      var opens = 0, snapshots = 0, closes = 0;
      var redirects = 0;
      void report() {
        binding.reportData = {
          'classification': 'android_production_browser_startup',
          'requires_external_network': true,
          'opens': opens,
          'snapshots': snapshots,
          'closes': closes,
          'redirects': redirects,
          'diagnostics': diagnostics,
        };
      }

      try {
        for (final url in [
          'https://example.com/',
          'https://en.wikipedia.org/',
          'https://example.com/',
        ]) {
          stage = 'open';
          final opened = await service.openUrl(
            runId: 1,
            url: url,
            timeout: const Duration(seconds: 30),
          );
          if (!opened.isSuccess) {
            // The engine logs the precise native stage before returning this
            // verdict. Also cover a service timeout or admission refusal.
            logBrowserStartupIssue(
              stage: 'open_verdict',
              error: BrowserSessionException(
                status: opened.status,
                errorType: opened.errorType ?? 'browser_engine_unavailable',
              ),
            );
          }
          expect(opened.isSuccess, isTrue);
          if (url == 'https://en.wikipedia.org/') {
            expect(opened.url?.host, 'en.wikipedia.org');
            expect(opened.url?.path, '/wiki/Main_Page');
            redirects++;
          }
          opens++;
          stage = 'snapshot';
          final snapshot = await service.snapshot(
            runId: 1,
            sessionId: opened.sessionId,
            timeout: const Duration(seconds: 30),
          );
          expect(snapshot.doc, isNotEmpty);
          if (url == 'https://en.wikipedia.org/') {
            expect(snapshot.url.host, 'en.wikipedia.org');
            expect(snapshot.url.path, '/wiki/Main_Page');
          }
          snapshots++;
          if (url == 'https://example.com/' && opens == 1) {
            stage = 'navigate_redirect';
            final navigated = await service.openUrl(
              runId: 1,
              sessionId: opened.sessionId,
              url: 'https://en.wikipedia.org/',
              timeout: const Duration(seconds: 30),
            );
            expect(navigated.isSuccess, isTrue);
            stage = 'snapshot_redirect';
            final redirected = await service.snapshot(
              runId: 1,
              sessionId: opened.sessionId,
              timeout: const Duration(seconds: 30),
            );
            expect(redirected.url.host, 'en.wikipedia.org');
            expect(redirected.url.path, '/wiki/Main_Page');
            redirects++;
            snapshots++;
          }
          stage = 'close';
          await service.closeSession(opened.sessionId);
          expect(service.sessionsForRun(1), isEmpty);
          closes++;
        }
      } on Object catch (error) {
        logBrowserStartupIssue(stage: stage, error: error);
        rethrow;
      } finally {
        try {
          await service.dispose();
        } on Object catch (error) {
          logBrowserStartupIssue(stage: 'service_cleanup', error: error);
          rethrow;
        } finally {
          try {
            await native.dispose();
          } on Object catch (error) {
            logBrowserStartupIssue(stage: 'engine_cleanup', error: error);
            rethrow;
          } finally {
            report();
            logger.clearBreadcrumbSink();
          }
        }
      }
    });
  });
}
