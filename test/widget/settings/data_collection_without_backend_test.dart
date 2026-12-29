// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/features/settings/data/providers/settings_service_providers.dart'
    as settings;
import 'package:unboundchat/features/settings/presentation/providers/app_version_provider.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sections/about_section.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/audio/audio_cue_service.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/shared/widgets/open_rail/open_rail_switch.dart';

import '../../helpers/diagnostics_sdk_test_bridge.dart';
import '../../helpers/test_app.dart';

/// A device store whose writes can fail or wait without losing what it holds.
class _Store extends InMemorySharedPreferencesStore {
  _Store() : super.empty();
  bool refuse = false;
  Completer<void>? held;

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    await held?.future;
    return !refuse && await super.setValue(valueType, key, value);
  }
}

const _key = 'flutter.${AnalyticsService.enabledPreferenceKey}';

/// The Settings row over the real consent services of a build without a
/// backend.
class _Row {
  _Row(this.tester);
  final WidgetTester tester;
  final store = _Store();
  late final AnalyticsService analytics;
  late final SdkTestSentryService sentry;

  Future<void> start({bool? saved, bool readFails = false}) async {
    if (saved == true) {
      await store.setValue('Bool', 'flutter.analytics_enabled_explicit', true);
    }
    if (saved != null) await store.setValue('Bool', _key, saved);
    SharedPreferencesStorePlatform.instance = store;
    var failing = readFails;
    analytics = AnalyticsService(
      emitRemotely: false,
      authBootstrap: () async => null,
      preferencesLoader: () async {
        if (failing) throw StateError('synthetic unreadable store');
        return SharedPreferences.getInstance();
      },
    );
    await tester.runAsync(analytics.bootstrapAuth);
    failing = false;
    sentry = SdkTestSentryService(analytics: analytics);
    await open();
  }

  Future<void> open() async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          settings.analyticsServiceProvider.overrideWithValue(analytics),
          settings.sentryServiceProvider.overrideWithValue(sentry),
          // Silent: it was never initialized.
          settings.audioCueServiceProvider.overrideWithValue(AudioCueService()),
          appVersionProvider.overrideWith((_) async => '1.0.0+1'),
          isDebugBuildProvider.overrideWithValue(false),
        ],
        child: const Scaffold(
          body: SingleChildScrollView(child: AboutSection()),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> leave() => tester.pumpWidget(const SizedBox.shrink());

  Future<void> tap() async {
    await tester.tap(find.text(AppLocalizationsEn().helpImproveApp));
    await settle();
  }

  /// Platform calls of the consent queue finish only in real time.
  Future<void> settle() async {
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  bool get shown =>
      tester.widget<OpenRailSwitch>(find.byType(OpenRailSwitch)).value;

  Future<Object?> stored() async => (await store.getAll())[_key];

  /// The consent queue belongs to the process. Its last entry must not stay on
  /// this test's clock, which stops with the test.
  Future<void> finish() async {
    store
      ..refuse = false
      ..held = null;
    await tester.runAsync(() async => unawaited(analytics.setEnabled(false)));
    await settle();
    await leave();
    sentry.dispose();
    analytics.dispose();
  }
}

void main() {
  final failed = find.text(
    AppLocalizationsEn().failedToSave(AppLocalizationsEn().unknownError),
  );

  void testRow(String name, Future<void> Function(_Row row) body) =>
      testWidgets('without a backend $name', (tester) async {
        BackendBuildProfile.debugSelectedOverride =
            BackendBuildProfile.unconfigured;
        addTearDown(() => BackendBuildProfile.debugSelectedOverride = null);
        await initTestPreferences();
        final row = _Row(tester);
        await body(row);
        expect(tester.takeException(), isNull);
        await row.finish();
      });

  testRow('the yes of an earlier build is withdrawn', (row) async {
    await row.start(saved: true);
    expect(row.shown, isTrue);
    expect(find.text(AppLocalizationsEn().notConfigured), findsWidgets);
    await row.tap();
    expect(row.shown, isFalse);
    expect(await row.stored(), isFalse);
    expect(failed, findsNothing);
  });

  testRow('a failed withdrawal is reported and can be repeated', (row) async {
    await row.start(saved: true);
    row.store.refuse = true;
    await row.tap();
    expect(failed, findsOneWidget);
    expect(row.analytics.isEnabled, isFalse, reason: 'reports stop at once');
    expect(row.shown, isFalse);
    expect(await row.stored(), isTrue);

    row.store.refuse = false;
    await row.tap();
    expect(await row.stored(), isFalse);
    expect(row.shown, isFalse);
  });

  testRow('a tap refuses a choice that start-up could not read', (row) async {
    await row.start(saved: true, readFails: true);
    expect(row.analytics.telemetryChoice, TelemetryChoiceState.unreadable);
    expect(row.shown, isFalse);
    await row.tap();
    expect(await row.stored(), isFalse);
    expect(row.shown, isFalse);
  });

  testRow('Settings reopened during a slow withdrawal shows off', (row) async {
    await row.start(saved: true);
    final held = row.store.held = Completer<void>();
    await row.tap();
    await row.leave();
    await row.open();
    expect(await row.stored(), isTrue, reason: 'the write still waits');
    expect(row.shown, isFalse);
    held.complete();
    await row.settle();
    expect(await row.stored(), isFalse);
    expect(row.shown, isFalse);
  });

  testRow('a tap never turns reports on', (row) async {
    await row.start();
    expect(row.shown, isFalse);
    for (var i = 0; i < 2; i++) {
      await row.tap();
      expect(row.shown, isFalse);
      expect(row.analytics.isEnabled, isFalse);
      expect(await row.stored(), isFalse);
    }
  });
}
