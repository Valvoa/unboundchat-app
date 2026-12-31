// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:device_info_plus/device_info_plus.dart';
// ignore: depend_on_referenced_packages
import 'package:device_info_plus_platform_interface/device_info_plus_platform_interface.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:sentry_flutter/sentry_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/features/settings/data/providers/settings_service_providers.dart'
    as settings;
import 'package:unboundchat/features/settings/presentation/providers/app_version_provider.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sections/about_section.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart' hide LogLevel;
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/shared/widgets/open_rail/open_rail_switch.dart';

import '../../helpers/diagnostics_sdk_test_bridge.dart';
import '../../helpers/test_app.dart';

/// The writer's provisional yes guard, as stored on the device.
const _guard = 'analytics_enabled_unconfirmed';

enum _GuardFailure { beforeDelete, afterDelete }

/// Synthetic preferences whose next removal of the yes guard fails once:
/// either the key stays, or it is deleted and the store still reports an
/// error.
class _GuardPreferences extends Fake implements SharedPreferences {
  _GuardPreferences(this.values);
  final Map<String, Object> values;
  _GuardFailure? failNextGuardRemoval;
  int guardRemovalFailures = 0;

  @override
  bool? getBool(String key) => values[key] as bool?;
  @override
  String? getString(String key) => values[key] as String?;
  @override
  Future<bool> setBool(String key, bool value) async {
    values[key] = value;
    return true;
  }

  @override
  Future<bool> setString(String key, String value) async {
    values[key] = value;
    return true;
  }

  @override
  Future<bool> remove(String key) async {
    final failure = failNextGuardRemoval;
    if (key == _guard && failure != null) {
      failNextGuardRemoval = null;
      guardRemovalFailures++;
      if (failure == _GuardFailure.beforeDelete) return false;
      values.remove(key);
      throw StateError('synthetic store error after removal');
    }
    values.remove(key);
    return true;
  }

  @override
  Future<void> reload() async {}
  @override
  bool containsKey(String key) => values.containsKey(key);
}

/// The real consent services with an SDK that starts at once and records the
/// exceptions that reach it.
class _Sdk extends SdkTestSentryService {
  _Sdk({required super.analytics});
  final scope = Scope(SentryOptions());
  int captures = 0;
  @override
  Future<SentryId> captureExceptionForTest({
    required Object throwable,
    StackTrace? stackTrace,
    ScopeCallback? withScope,
  }) async {
    captures++;
    return const SentryId.empty();
  }

  @override
  bool get isSdkConfigured => true;
  @override
  Future<void> initializeSdk(AppRunner appRunner) async => appRunner();
  @override
  Future<void> closeSdk() async {}
  @override
  FutureOr<void> configureSdkScope(ScopeCallback callback) => callback(scope);
}

/// Answers the device read at once with synthetic data, so analytics starts
/// in widget fake time.
class _SyntheticLinuxDevice extends DeviceInfoPlatform {
  @override
  Future<BaseDeviceInfo> deviceInfo() async => LinuxDeviceInfo(
    name: 'Synthetic Linux',
    id: 'synthetic',
    prettyName: 'Synthetic Linux 1',
    versionId: '1',
    machineId: 'synthetic-machine',
  );
}

// Process-wide consent and SDK queues span tests, so one test drives every
// case through the real services in order, each with a fresh store.
void main() {
  final l10n = AppLocalizationsEn();
  final failed = l10n.failedToSave(l10n.unknownError);

  setUp(() async {
    await initTestPreferences();
    PackageInfo.setMockInitialValues(
      appName: 'Synthetic',
      packageName: 'test.synthetic',
      version: '1.0.0',
      buildNumber: '1',
      buildSignature: '',
    );
    final device = DeviceInfoPlatform.instance;
    DeviceInfoPlatform.instance = _SyntheticLinuxDevice();
    addTearDown(() => DeviceInfoPlatform.instance = device);
  });

  bool switchValue(WidgetTester tester) =>
      tester.widget<OpenRailSwitch>(find.byType(OpenRailSwitch)).value;

  /// Advances widget time until queued work has settled.
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  int preferenceFailures(List<String> lines) => lines
      .where(
        (line) => line.contains(LogEvents.settingsAnalyticsPreferenceFailed.id),
      )
      .length;

  /// Starts the real services as the app does, with a receiver that records
  /// the event of each analytics row it accepts.
  Future<(AnalyticsService, _Sdk, List<Object?>)> pumpTile(
    WidgetTester tester,
    _GuardPreferences prefs,
  ) async {
    final events = <Object?>[];
    final analytics = AnalyticsService(
      emitRemotely: true,
      rpc: (name, params) async {
        events.add(params['p_event']);
        return 'recorded';
      },
      authBootstrap: () async => null,
      preferencesLoader: () async => prefs,
    );
    await analytics.bootstrapAuth();
    final sentry = _Sdk(analytics: analytics);
    await sentry.initialize(() {});
    await analytics.initialize();
    await analytics.replayAfterStartup();
    events.clear();
    AppLogger.instance.installRemoteSink(analytics);
    final initial = analytics.isEnabled;
    // A fresh scope for each case's services.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          settings.analyticsServiceProvider.overrideWithValue(analytics),
          settings.analyticsEnabledProvider.overrideWithBuild(
            (ref, notifier) => initial,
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
    return (analytics, sentry, events);
  }

  testWidgets(
    'a saved choice stays effective when cleanup fails or times out',
    (tester) async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      addTearDown(AppLogger.instance.clearRemoteSink);

      // A yes over no answer or a prior refusal, its guard removal failing
      // before or after the key is deleted.
      for (final refusedBefore in [false, true]) {
        for (final failure in _GuardFailure.values) {
          final reason = 'yes, refusedBefore=$refusedBefore, ${failure.name}';
          lines.clear();
          final prefs = _GuardPreferences({
            if (refusedBefore) AnalyticsService.enabledPreferenceKey: false,
          });
          final (analytics, sentry, events) = await pumpTile(tester, prefs);
          expect(analytics.isEnabled, isFalse, reason: reason);
          expect(
            analytics.telemetryChoice,
            refusedBefore
                ? TelemetryChoiceState.answered
                : TelemetryChoiceState.unanswered,
            reason: reason,
          );
          prefs.failNextGuardRemoval = failure;

          await tester.tap(find.text(l10n.helpImproveApp));
          await settle(tester);

          // The yes was acknowledged and read back; only its tidy-up failed.
          expect(prefs.guardRemovalFailures, 1, reason: reason);
          expect(
            prefs.values[AnalyticsService.enabledPreferenceKey],
            isTrue,
            reason: reason,
          );
          expect(
            prefs.values.containsKey(_guard),
            failure == _GuardFailure.beforeDelete,
            reason: reason,
          );
          // Both reporting paths are live, and the tile says so honestly.
          expect(analytics.isEnabled, isTrue, reason: reason);
          expect(sentry.isEnabled, isTrue, reason: reason);
          expect(switchValue(tester), isTrue, reason: reason);
          expect(
            find.text(l10n.helpImproveAppOnUnconfirmed),
            findsOneWidget,
            reason: reason,
          );
          expect(find.text(failed), findsNothing, reason: reason);
          expect(preferenceFailures(lines), 1, reason: reason);
          // A new synthetic exception reaches the recording SDK receiver.
          final capturesBefore = sentry.captures;
          sentry.captureException(StateError('synthetic later exception'));
          await settle(tester);
          expect(sentry.captures, capturesBefore + 1, reason: reason);
          // A new analytics event reaches the recording receiver once.
          await analytics.flushForTesting();
          final mark = events.length;
          await analytics.logEvent(
            LogEvents.apiProviderDegraded.id,
            level: LogLevel.warning,
          );
          await analytics.flushForTesting();
          expect(
            events
                .skip(mark)
                .where((e) => e == LogEvents.apiProviderDegraded.id),
            hasLength(1),
            reason: reason,
          );

          // The next choice closes this tile's notice and owns the state.
          await tester.tap(find.text(l10n.helpImproveApp));
          await settle(tester);
          expect(switchValue(tester), isFalse, reason: reason);
          expect(analytics.isEnabled, isFalse, reason: reason);
          expect(sentry.isEnabled, isFalse, reason: reason);
          expect(
            find.text(l10n.helpImproveAppOnUnconfirmed),
            findsNothing,
            reason: reason,
          );
          expect(find.text(failed), findsNothing, reason: reason);
          expect(preferenceFailures(lines), 1, reason: reason);
          expect(tester.takeException(), isNull, reason: reason);
          AppLogger.instance.clearRemoteSink();
          sentry.dispose();
          analytics.dispose();
          await settle(tester);
        }
      }

      // A refusal after a healthy yes, its guard removal failing either way.
      for (final failure in _GuardFailure.values) {
        final reason = 'no, ${failure.name}';
        lines.clear();
        final prefs = _GuardPreferences({});
        final (analytics, sentry, _) = await pumpTile(tester, prefs);
        await tester.tap(find.text(l10n.helpImproveApp));
        await settle(tester);
        expect(analytics.isEnabled, isTrue, reason: reason);
        expect(switchValue(tester), isTrue, reason: reason);
        expect(preferenceFailures(lines), 0, reason: reason);
        prefs.failNextGuardRemoval = failure;

        await tester.tap(find.text(l10n.helpImproveApp));
        await settle(tester);

        expect(prefs.guardRemovalFailures, 1, reason: reason);
        expect(
          prefs.values[AnalyticsService.enabledPreferenceKey],
          isFalse,
          reason: reason,
        );
        expect(analytics.isEnabled, isFalse, reason: reason);
        expect(sentry.isEnabled, isFalse, reason: reason);
        expect(switchValue(tester), isFalse, reason: reason);
        expect(
          find.text(l10n.helpImproveAppOffIncomplete),
          findsOneWidget,
          reason: reason,
        );
        expect(find.text(failed), findsNothing, reason: reason);
        expect(preferenceFailures(lines), 1, reason: reason);
        expect(tester.takeException(), isNull, reason: reason);
        AppLogger.instance.clearRemoteSink();
        sentry.dispose();
        analytics.dispose();
        await settle(tester);
      }

      // Hold Android's deletion after a live refusal has been saved.
      lines.clear();
      final prefs = _GuardPreferences({});
      final (analytics, sentry, _) = await pumpTile(tester, prefs);
      await tester.tap(find.text(l10n.helpImproveApp));
      await settle(tester);
      expect(sentry.isActive, isTrue);
      final deletion = Completer<void>();
      var deleting = false;
      final unregister = analytics.registerCrashQueueCleanup(({
        required prepareForOptIn,
      }) {
        deleting = !prepareForOptIn;
        return deletion.future;
      });
      try {
        await tester.tap(find.text(l10n.helpImproveApp));
        await settle(tester);
        expect(deleting, isTrue);
        expect(prefs.values[AnalyticsService.enabledPreferenceKey], isFalse);
        expect(switchValue(tester), isFalse);
        expect(find.text(l10n.helpImproveAppOffIncomplete), findsNothing);

        await tester.pump(InteractionBudgets.storage);
        await settle(tester);
        expect(find.text(l10n.helpImproveAppOffIncomplete), findsOneWidget);
        expect(find.text(failed), findsNothing);
        expect(preferenceFailures(lines), 1);
        expect(sentry.isEnabled, isFalse);
        expect(analytics.isEnabled, isFalse);
      } finally {
        deletion.complete();
        await settle(tester);
        unregister();
        AppLogger.instance.clearRemoteSink();
        sentry.dispose();
        analytics.dispose();
        await settle(tester);
      }
      expect(prefs.values[AnalyticsService.enabledPreferenceKey], isFalse);
      expect(switchValue(tester), isFalse);
      expect(preferenceFailures(lines), 1);
    },
  );
}
