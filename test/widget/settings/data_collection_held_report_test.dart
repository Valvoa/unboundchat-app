// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sentry_flutter/sentry_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/features/settings/data/providers/settings_service_providers.dart'
    as settings;
import 'package:unboundchat/features/settings/presentation/providers/app_version_provider.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sections/about_section.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/shared/widgets/open_rail/open_rail_switch.dart';

import '../../helpers/diagnostics_sdk_test_bridge.dart';
import '../../helpers/test_app.dart';

/// The real consent services with only the SDK start held.
class _HeldSdk extends SdkTestSentryService {
  _HeldSdk({required super.analytics});
  final start = Completer<void>();
  final scope = Scope(SentryOptions());
  @override
  bool get isSdkConfigured => true;
  @override
  Future<void> initializeSdk(AppRunner appRunner) async {
    await start.future;
    await appRunner();
  }

  @override
  Future<void> closeSdk() async {}
  @override
  FutureOr<void> configureSdkScope(ScopeCallback callback) => callback(scope);
}

// Process-wide consent queues span tests, so this real-services fixture has a
// file of its own.
void main() {
  setUp(() async {
    await initTestPreferences();
  });

  bool switchValue(WidgetTester tester) =>
      tester.widget<OpenRailSwitch>(find.byType(OpenRailSwitch)).value;

  /// Lets platform calls that finish only in real time answer, then settles.
  Future<void> realWait(WidgetTester tester) async {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 200)),
    );
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  testWidgets(
    'with the real services a held first report and SDK start never keep '
    'a later decline off the device',
    (tester) async {
      final l10n = AppLocalizationsEn();
      final failed = l10n.failedToSave(l10n.unknownError);
      const held = Duration(milliseconds: 6450);
      final report = Completer<String>();
      Object? heldRowId;
      final sentRowIds = <Object?>[];
      final analytics = AnalyticsService(
        emitRemotely: true,
        authBootstrap: () async => null,
        rpc: (_, params) {
          final event = params['p_event'] as String?;
          if (heldRowId == null &&
              (event?.contains('analytics_enabled') ?? false)) {
            heldRowId = params['p_client_row_id'];
            return report.future;
          }
          sentRowIds.add(params['p_client_row_id']);
          return Future<String>.value('recorded');
        },
      );
      await tester.runAsync(analytics.initialize);
      expect(analytics.telemetryChoice, TelemetryChoiceState.unanswered);
      final sentry = _HeldSdk(analytics: analytics);
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            settings.analyticsServiceProvider.overrideWithValue(analytics),
            settings.analyticsEnabledProvider.overrideWithBuild(
              (ref, notifier) => false,
            ),
            settings.sentryServiceProvider.overrideWithValue(sentry),
            appVersionProvider.overrideWith((_) async => '1.0.0+1'),
            isDebugBuildProvider.overrideWithValue(false),
          ],
          child: const Scaffold(
            body: SingleChildScrollView(child: AboutSection()),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text(l10n.helpImproveApp));
      await realWait(tester);
      expect(switchValue(tester), isTrue);
      expect(heldRowId, isA<String>());
      await tester.pump(held);
      expect(find.text(failed), findsNothing);

      await tester.tap(find.text(l10n.helpImproveApp));
      await realWait(tester);
      expect(switchValue(tester), isFalse);
      expect(analytics.isEnabled, isFalse);
      expect(sentry.isEnabled, isFalse);
      await tester.pump(held);
      // Before the old report or SDK start answers, the decline is saved.
      expect(find.text(failed), findsNothing);
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      expect(prefs.getBool(AnalyticsService.enabledPreferenceKey), isFalse);
      final fresh = AnalyticsService(
        emitRemotely: false,
        authBootstrap: () async => null,
      );
      await fresh.bootstrapAuth();
      expect(fresh.isEnabled, isFalse);
      expect(fresh.telemetryChoice, TelemetryChoiceState.answered);

      report.completeError(StateError('synthetic transport failure'));
      sentry.start.complete();
      await realWait(tester);
      expect(switchValue(tester), isFalse);
      expect(find.text(failed), findsNothing);
      expect(analytics.isEnabled, isFalse);
      expect(sentry.isActive, isFalse);
      await prefs.reload();
      expect(prefs.getBool(AnalyticsService.enabledPreferenceKey), isFalse);
      expect(
        analytics.pendingLogsForTesting.map((row) => row['client_row_id']),
        isNot(contains(heldRowId)),
      );
      expect(sentRowIds, isNot(contains(heldRowId)));
      expect(tester.takeException(), isNull);
      sentry.dispose();
      analytics.dispose();
    },
  );
}
