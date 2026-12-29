// SPDX-License-Identifier: MIT
import '../../../helpers/diagnostics_sdk_test_bridge.dart';
import 'dart:async';
import 'dart:io';
import '../../../helpers/deployment_fixtures.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:sentry_flutter/sentry_flutter.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/core/config/theme_preference_format.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/engagement_analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart' show AppLogger;
import 'package:unboundchat/services/logging/log_events.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AnalyticsService(emitRemotely: false).setEnabled(true);
  });

  test(
    'shared withdrawal cannot be undone by held Sentry initialization',
    () async {
      final analytics = AnalyticsService(
        rpc: (_, _) async => 'recorded',
        authBootstrap: () async => null,
      );
      await analytics.bootstrapAuth();
      final sentry = _HeldSentry(analytics: analytics);
      var appStarts = 0;
      final initializing = sentry.initialize(() => appStarts++);
      await sentry.entered.future.timeout(const Duration(seconds: 2));
      await analytics.setEnabled(false);
      expect(analytics.isEnabled, isFalse);
      sentry.release.complete();
      await initializing.timeout(const Duration(seconds: 2));
      expect(appStarts, 1);
      expect(
        sentry.isActive,
        isFalse,
        reason:
            'A shared opt-out remains authoritative after late SDK completion.',
      );
      sentry.captureException(StateError('synthetic subsequent exception'));
      await Future<void>.delayed(Duration.zero);
      expect(sentry.captures, 0);
    },
  );
  test('failed opt-out persistence never restores either transport', () async {
    final preferences = _ConsentPreferences()..acknowledge = false;
    final analytics = AnalyticsService(
      rpc: (_, _) async => 'recorded',
      authBootstrap: () async => null,
      preferencesLoader: () async => preferences,
    );
    await analytics.bootstrapAuth();
    final sentry = _SdkSpy(analytics: analytics);
    await sentry.initialize(() {});
    expect(sentry.isActive, isTrue);
    final withdrawal = sentry.setTelemetryEnabled(false);
    expect(analytics.isEnabled, isFalse);
    expect(sentry.isEnabled, isFalse);
    await expectLater(
      withdrawal,
      throwsA(isA<TelemetryConsentPersistenceException>()),
    );
    expect(preferences.enabled, isTrue);
    expect(analytics.isEnabled, isFalse);
    expect(sentry.isActive, isFalse);
    expect(sentry.closes, 1);
    sentry.dispose();
    await sentry.setEnabled(false);
  });

  test(
    'late bootstrap cannot restore consent withdrawn before its read',
    () async {
      final preferences = _ConsentPreferences();
      final gate = Completer<SharedPreferences>();
      final analytics = AnalyticsService(
        rpc: (_, _) async => 'recorded',
        authBootstrap: () async => null,
        preferencesLoader: () => gate.future,
      );
      final bootstrap = analytics.bootstrapAuth();
      final saving = analytics.setEnabled(false);
      expect(analytics.isEnabled, isFalse);
      gate.complete(preferences);
      await Future.wait([bootstrap, saving]);
      expect(analytics.isEnabled, isFalse);
      expect(preferences.enabled, isFalse);
    },
  );

  test(
    'backing readback failure remains withdrawn with visible refusal',
    () async {
      final preferences = _ConsentPreferences()..reloadFails = true;
      final analytics = AnalyticsService(
        rpc: (_, _) async => 'recorded',
        authBootstrap: () async => null,
        preferencesLoader: () async => preferences,
      );
      await analytics.bootstrapAuth();
      await expectLater(
        analytics.setEnabled(false),
        throwsA(isA<TelemetryConsentPersistenceException>()),
      );
      expect(analytics.isEnabled, isFalse);
      preferences.reloadFails = false;
      await analytics.setEnabled(false);
      expect(preferences.enabled, isFalse);
    },
  );

  test(
    'reconstructed SDK waits for the withdrawn native owner to close',
    () async {
      final analytics = AnalyticsService(
        rpc: (_, _) async => 'recorded',
        authBootstrap: () async => null,
      );
      await analytics.bootstrapAuth();
      final first = _SdkSpy(analytics: analytics)
        ..closeGate = Completer<void>();
      await first.initialize(() {});
      final persistence = analytics.setEnabled(false);
      final withdrawal = first.setEnabled(false);
      await first.closeEntered.future.timeout(const Duration(seconds: 2));
      await persistence;
      expect(first.isActive, isFalse);
      await analytics.setEnabled(true);
      final rebuilt = _SdkSpy(analytics: analytics);
      final initializing = rebuilt.initialize(() {});
      await Future<void>.delayed(Duration.zero);
      expect(
        rebuilt.initializations,
        0,
        reason: 'A held native close must prevent overlapping singleton init.',
      );
      first.closeGate!.complete();
      await withdrawal;
      await initializing.timeout(const Duration(seconds: 2));
      expect(rebuilt.initializations, 1);
      expect(rebuilt.isActive, isTrue);
      first.dispose();
      rebuilt.dispose();
      await rebuilt.setEnabled(false);
    },
  );
  test(
    'failed native close retains debt and prevents a reconstructed init',
    () async {
      final analytics = AnalyticsService(
        rpc: (_, _) async => 'recorded',
        authBootstrap: () async => null,
      );
      await analytics.bootstrapAuth();
      final first = _SdkSpy(analytics: analytics)..closeFails = true;
      await first.initialize(() {});
      await expectLater(first.setTelemetryEnabled(false), throwsStateError);
      expect(analytics.isEnabled, isFalse);
      expect(first.isActive, isFalse);
      await analytics.setEnabled(true);
      final rebuilt = _SdkSpy(analytics: analytics);
      await expectLater(rebuilt.initialize(() {}), throwsStateError);
      expect(
        rebuilt.initializations,
        0,
        reason: 'A failed old native close cannot authorize overlapping init.',
      );
      first.closeFails = false;
      await rebuilt.initialize(() {});
      expect(rebuilt.initializations, 1);
      expect(rebuilt.isActive, isTrue);
      first.dispose();
      rebuilt.dispose();
      await rebuilt.setEnabled(false);
    },
  );
  test(
    'new facade withdrawal denies the actual old SDK and analytics owner',
    () async {
      final prefs = _ConsentPreferences();
      AnalyticsService analytics() => AnalyticsService(
        rpc: (_, _) async => 'recorded',
        authBootstrap: () async => null,
        preferencesLoader: () async => prefs,
      );
      final originalAnalytics = analytics();
      await originalAnalytics.bootstrapAuth();
      final original = _SdkSpy(analytics: originalAnalytics);
      await original.initialize(() {});
      final currentAnalytics = analytics();
      await currentAnalytics.bootstrapAuth();
      final current = _SdkSpy(analytics: currentAnalytics);
      try {
        await current.setTelemetryEnabled(false);
        expect(
          originalAnalytics.isEnabled,
          isFalse,
          reason: 'Device consent withdrawal covers a still-live older facade.',
        );
        expect(original.isActive, isFalse);
        expect(
          original.closes,
          1,
          reason:
              'The SDK belongs to the original facade, not the withdrawing one.',
        );
        expect(current.isActive, isFalse);
      } finally {
        original.dispose();
        current.dispose();
        await original.setEnabled(false);
        await current.setEnabled(false);
      }
    },
  );

  test(
    'failed false ACK cannot resurrect SDK from an old true on reconstruction',
    () async {
      final prefs = _ConsentPreferences()..acknowledge = false;
      AnalyticsService analytics() => AnalyticsService(
        rpc: (_, _) async => 'recorded',
        authBootstrap: () async => null,
        preferencesLoader: () async => prefs,
      );
      final originalAnalytics = analytics();
      await originalAnalytics.bootstrapAuth();
      final original = _SdkSpy(analytics: originalAnalytics);
      await original.initialize(() {});
      await expectLater(
        original.setTelemetryEnabled(false),
        throwsA(isA<TelemetryConsentPersistenceException>()),
      );
      final reconstructedAnalytics = analytics();
      await reconstructedAnalytics.bootstrapAuth();
      final reconstructed = _SdkSpy(analytics: reconstructedAnalytics);
      try {
        await reconstructed.initialize(() {});
        expect(
          reconstructed.initializations,
          0,
          reason: 'A stored old true after failed opt-out is not a new opt-in.',
        );
        expect(reconstructedAnalytics.isEnabled, isFalse);
        expect(reconstructed.isActive, isFalse);
        prefs.acknowledge = true;
        await reconstructed.setTelemetryEnabled(true);
        expect(reconstructed.initializations, 1);
        expect(reconstructed.isActive, isTrue);
        expect(reconstructedAnalytics.isEnabled, isTrue);
        expect(originalAnalytics.isEnabled, isFalse);
        original.dispose();
        await original.setEnabled(false);
        expect(
          reconstructed.isActive,
          isTrue,
          reason: 'Disposal closes only the exact retired SDK owner.',
        );
      } finally {
        original.dispose();
        reconstructed.dispose();
        await original.setEnabled(false);
        await reconstructed.setEnabled(false);
      }
    },
  );

  test(
    'failed enable denies both transports and joins held native close',
    () async {
      final prefs = _ConsentPreferences();
      final analytics = AnalyticsService(
        emitRemotely: false,
        preferencesLoader: () async => prefs,
      );
      await analytics.setEnabled(false);
      final sentry = _SdkSpy(analytics: analytics)
        ..initializeFails = true
        ..closeGate = Completer<void>();
      var settled = false;
      final enabling = sentry.setTelemetryEnabled(true).whenComplete(() {
        settled = true;
      });
      final refused = expectLater(enabling, throwsStateError);
      try {
        await Future<void>.delayed(Duration.zero);
        expect(analytics.isEnabled, isFalse);
        expect(sentry.isEnabled, isFalse);
        expect(sentry.isActive, isFalse);
        await sentry.closeEntered.future.timeout(const Duration(seconds: 2));
        expect(
          settled,
          isFalse,
          reason: 'The actual native close still owns completion.',
        );
        expect(prefs.enabled, isFalse);
        sentry.closeGate!.complete();
        await refused;
        expect(sentry.closes, 1);
      } finally {
        if (!sentry.closeGate!.isCompleted) sentry.closeGate!.complete();
        sentry.dispose();
        await sentry.setEnabled(false);
        await refused;
      }
    },
  );

  test(
    'failed enable and failed denial retain both errors and native debt',
    () async {
      final analytics = AnalyticsService(emitRemotely: false);
      await analytics.setEnabled(false);
      final sentry = _SdkSpy(analytics: analytics)
        ..initializeFails = true
        ..closeFails = true;
      await expectLater(
        sentry.setTelemetryEnabled(true),
        throwsA(
          isA<TelemetryEnablementException>()
              .having(
                (error) => error.enableFailure,
                'enable failure',
                isA<StateError>(),
              )
              .having(
                (error) => error.denialFailure,
                'denial failure',
                isA<StateError>(),
              ),
        ),
      );
      expect(analytics.isEnabled, isFalse);
      expect(sentry.isActive, isFalse);
      final replacement = _SdkSpy(analytics: analytics);
      await analytics.setEnabled(true);
      await expectLater(replacement.initialize(() {}), throwsStateError);
      expect(replacement.initializations, 0);
      sentry.closeFails = false;
      await replacement.initialize(() {});
      expect(replacement.initializations, 1);
      sentry.dispose();
      replacement.dispose();
      await replacement.setEnabled(false);
    },
  );

  for (var zone = 1; zone <= 2; zone++) {
    testWidgets('retired SDK queue releases widget zone $zone', (tester) async {
      final sentry = SentryService(
        analytics: AnalyticsService(emitRemotely: false),
      );
      var closed = false;
      final closing = sentry.setEnabled(false).then((_) {
        closed = true;
      });
      for (var attempt = 0; attempt < 10 && !closed; attempt++) {
        await tester.pump();
      }
      expect(
        closed,
        isTrue,
        reason:
            'A completed queue must not schedule denial in a retired owner zone.',
      );
      await closing;
      sentry.dispose();
      await tester.pump();
    });
  }

  test(
    'an unwritable Android marker refuses opt-in and blocks SDK restart',
    () async {
      BackendBuildProfile.debugSelectedOverride =
          BackendBuildProfile.fromValues(
            DeploymentFixtures.publicCopyValues('production'),
          );
      addTearDown(() => BackendBuildProfile.debugSelectedOverride = null);
      final root = await Directory.systemTemp.createTemp('blocked-anr-');
      addTearDown(() => root.delete(recursive: true));
      // The marker directory cannot be created below an ordinary file.
      final blocked = await File('${root.path}/blocked').create();
      final lines = _recordLogLines();
      final analytics = AnalyticsService(
        androidCrashCache: Directory(blocked.path),
        authBootstrap: () async => null,
        emitRemotely: false,
      );
      addTearDown(analytics.dispose);
      await analytics.bootstrapAuth();
      final sentry = _SdkSpy(analytics: analytics);
      addTearDown(sentry.dispose);
      var starts = 0;
      await sentry.initialize(() => starts++);
      expect(starts, 1);
      expect(sentry.initializations, 0);
      expect(lines.join(), contains('phase=anr_marker'));
      await analytics.setEnabled(false);
      await expectLater(
        sentry.setTelemetryEnabled(true),
        throwsA(isA<TelemetryConsentPersistenceException>()),
      );
      expect(analytics.isEnabled, isFalse);
      expect(sentry.initializations, 0);
      expect(lines.join(), contains('phase=consent_write'));
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(AnalyticsService.enabledPreferenceKey), isFalse);
      expect(prefs.containsKey(_confirmed), isFalse);
    },
  );

  group('stored choice at launch', () {
    const combined = AnalyticsService.enabledPreferenceKey;
    const legacy = AnalyticsService.legacyCrashReportingPreferenceKey;

    Future<AnalyticsService> launch() async {
      final analytics = AnalyticsService(
        rpc: (_, _) async => 'recorded',
        authBootstrap: () async => null,
      );
      await analytics.bootstrapAuth();
      return analytics;
    }

    for (final (stored, enabled, choice) in [
      (<String, Object>{}, false, TelemetryChoiceState.unanswered),
      ({legacy: true}, false, TelemetryChoiceState.unanswered),
      ({combined: true}, false, TelemetryChoiceState.unanswered),
      ({combined: true, _confirmed: true}, true, TelemetryChoiceState.answered),
      (
        {combined: true, _confirmed: true, _guard: true},
        false,
        TelemetryChoiceState.unanswered,
      ),
      ({_confirmed: true}, false, TelemetryChoiceState.unanswered),
      ({combined: true, legacy: true}, false, TelemetryChoiceState.unanswered),
      ({combined: false}, false, TelemetryChoiceState.answered),
      ({combined: false, legacy: true}, false, TelemetryChoiceState.answered),
      // A yes whose save never answered, over no answer and over a refusal.
      ({combined: true, _guard: true}, false, TelemetryChoiceState.unanswered),
      ({_guard: true}, false, TelemetryChoiceState.unanswered),
      ({combined: true, _guard: false}, false, TelemetryChoiceState.answered),
    ]) {
      test('$stored reads as $choice with reports '
          '${enabled ? 'on' : 'off'}', () async {
        SharedPreferences.setMockInitialValues(stored);
        final analytics = await launch();
        final sentry = _SdkSpy(analytics: analytics);
        await sentry.initialize(() {});
        await pumpEventQueue();
        expect(analytics.isEnabled, enabled);
        expect(analytics.telemetryChoice, choice);
        expect(sentry.initializations, enabled ? 1 : 0);
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getBool(combined), stored[combined]);
        expect(prefs.getBool(legacy), stored[legacy]);
        sentry.dispose();
        await sentry.setEnabled(false);
      });
    }

    for (final stored in [
      <String, Object>{legacy: false},
      <String, Object>{combined: true, legacy: false},
      <String, Object>{combined: false, legacy: false},
    ]) {
      test('$stored refuses at once and migrates durably', () async {
        SharedPreferences.setMockInitialValues(stored);
        final analytics = await launch();
        expect(analytics.isEnabled, isFalse);
        expect(analytics.telemetryChoice, TelemetryChoiceState.answered);
        final sentry = _SdkSpy(analytics: analytics);
        await sentry.initialize(() {});
        expect(sentry.initializations, 0);
        await pumpEventQueue();
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getBool(combined), isFalse);
        expect(prefs.containsKey(legacy), isFalse);

        final relaunched = await launch();
        expect(relaunched.isEnabled, isFalse);
        expect(relaunched.telemetryChoice, TelemetryChoiceState.answered);
        sentry.dispose();
        await sentry.setEnabled(false);
      });
    }

    test('an unacknowledged migration keeps the legacy refusal', () async {
      final lines = _recordLogLines();
      final prefs = _ChoicePreferences({combined: true, legacy: false})
        ..acknowledge = false;
      final analytics = AnalyticsService(
        rpc: (_, _) async => 'recorded',
        authBootstrap: () async => null,
        preferencesLoader: () async => prefs,
      );
      await analytics.bootstrapAuth();
      await pumpEventQueue();
      expect(analytics.isEnabled, isFalse);
      expect(prefs.values, {combined: true, legacy: false});
      expect(
        lines.where(
          (line) =>
              line.contains(LogEvents.analyticsInitializationDegraded.id) &&
              line.contains('phase=consent_write'),
        ),
        isNotEmpty,
      );

      final relaunched = AnalyticsService(
        rpc: (_, _) async => 'recorded',
        authBootstrap: () async => null,
        preferencesLoader: () async => prefs,
      );
      await relaunched.bootstrapAuth();
      expect(relaunched.isEnabled, isFalse);

      // A later acknowledged yes supersedes the legacy refusal for good.
      prefs.acknowledge = true;
      final sentry = _SdkSpy(analytics: relaunched);
      await sentry.setTelemetryEnabled(true);
      expect(relaunched.isEnabled, isTrue);
      expect(prefs.values, {combined: true, _confirmed: true});
      final afterYes = AnalyticsService(
        rpc: (_, _) async => 'recorded',
        authBootstrap: () async => null,
        preferencesLoader: () async => prefs,
      );
      await afterYes.bootstrapAuth();
      expect(afterYes.isEnabled, isTrue);
      sentry.dispose();
      await sentry.setEnabled(false);
    });

    test('a yes that cannot be saved keeps the legacy refusal', () async {
      // The launch migration and every later combined write are refused, while
      // removing keys still succeeds.
      final prefs = _ChoicePreferences({combined: true, legacy: false})
        ..acknowledgeSetBool = false;
      final analytics = AnalyticsService(
        emitRemotely: false,
        authBootstrap: () async => null,
        preferencesLoader: () async => prefs,
      );
      await analytics.bootstrapAuth();
      await pumpEventQueue();
      expect(prefs.values, {combined: true, legacy: false});

      final sentry = _SdkSpy(analytics: analytics);
      // An unsaved yes is retired without writing a refusal of its own; the
      // stored legacy refusal stays the answer.
      await expectLater(
        sentry.setTelemetryEnabled(true),
        throwsA(isA<TelemetryConsentPersistenceException>()),
      );
      expect(prefs.values, {combined: true, legacy: false});

      final relaunched = AnalyticsService(
        emitRemotely: false,
        authBootstrap: () async => null,
        preferencesLoader: () async => prefs,
      );
      await relaunched.bootstrapAuth();
      expect(relaunched.isEnabled, isFalse);
      sentry.dispose();
      await sentry.setEnabled(false);
    });

    test(
      'a blocked migration write holds neither startup nor reports',
      () async {
        final prefs = _ChoicePreferences({legacy: false})
          ..writeGate = Completer<void>();
        final analytics = AnalyticsService(
          rpc: (_, _) async => 'recorded',
          authBootstrap: () async => null,
          preferencesLoader: () async => prefs,
        );
        await analytics.bootstrapAuth().timeout(const Duration(seconds: 2));
        expect(analytics.isEnabled, isFalse);
        expect(analytics.telemetryChoice, TelemetryChoiceState.answered);
        expect(prefs.values, {legacy: false});
        prefs.writeGate!.complete();
        await pumpEventQueue();
        expect(prefs.values, {combined: false});
      },
    );

    for (final (name, stored) in [
      ('a read error', null),
      (
        'an unreadable opt-in record',
        <String, Object>{combined: true, _confirmed: 1},
      ),
      (
        'a combined answer of the wrong type',
        <String, Object>{combined: 'yes'},
      ),
      (
        'a legacy answer of the wrong type',
        <String, Object>{combined: true, legacy: 1},
      ),
    ]) {
      test('$name stays off and overwrites nothing', () async {
        final lines = _recordLogLines();
        if (stored != null) SharedPreferences.setMockInitialValues(stored);
        final analytics = AnalyticsService(
          rpc: (_, _) async => 'recorded',
          authBootstrap: () async => null,
          preferencesLoader: stored == null
              ? () async => throw StateError('synthetic read failure')
              : SharedPreferences.getInstance,
        );
        await analytics.bootstrapAuth();
        final sentry = _SdkSpy(analytics: analytics);
        await sentry.initialize(() {});
        await pumpEventQueue();
        expect(analytics.isEnabled, isFalse);
        expect(analytics.telemetryChoice, TelemetryChoiceState.unreadable);
        expect(sentry.initializations, 0);
        expect(
          lines.where(
            (line) =>
                line.contains(LogEvents.analyticsInitializationDegraded.id) &&
                line.contains('phase=load_preference'),
          ),
          hasLength(1),
        );
        if (stored != null) {
          final prefs = await SharedPreferences.getInstance();
          expect(
            {for (final key in prefs.getKeys()) key: prefs.get(key)},
            {...stored},
          );
        }
        sentry.dispose();
        await sentry.setEnabled(false);
      });
    }

    test('a late empty read cannot reverse an acknowledged yes', () async {
      final prefs = _ChoicePreferences({});
      final gate = Completer<void>();
      var loads = 0;
      final analytics = AnalyticsService(
        rpc: (_, _) async => 'recorded',
        authBootstrap: () async => null,
        preferencesLoader: () async {
          if (loads++ == 0) await gate.future;
          return prefs;
        },
      );
      final bootstrap = analytics.bootstrapAuth();
      expect(analytics.isEnabled, isFalse);
      expect(analytics.telemetryChoice, TelemetryChoiceState.pending);
      await analytics.setEnabled(true);
      expect(analytics.telemetryChoice, TelemetryChoiceState.answered);
      gate.complete();
      await bootstrap;
      expect(analytics.isEnabled, isTrue);
      expect(analytics.telemetryChoice, TelemetryChoiceState.answered);
      await analytics.bootstrapAuth();
      expect(analytics.isEnabled, isTrue);
      final nextProfile = AnalyticsService(
        rpc: (_, _) async => 'recorded',
        authBootstrap: () async => null,
        preferencesLoader: () async => prefs,
      );
      await nextProfile.bootstrapAuth();
      expect(nextProfile.isEnabled, isTrue);
      expect(nextProfile.telemetryChoice, TelemetryChoiceState.answered);
    });
  });

  group('cold start after local recovery', () {
    const combined = AnalyticsService.enabledPreferenceKey;
    const legacy = AnalyticsService.legacyCrashReportingPreferenceKey;
    const answered = TelemetryChoiceState.answered;
    for (final (name, startup, recovered, on, choice) in [
      (
        'a recovered no',
        {combined: true, _confirmed: true},
        {combined: false},
        false,
        answered,
      ),
      (
        'a recovered legacy no',
        {combined: true, _confirmed: true},
        {legacy: false},
        false,
        answered,
      ),
      (
        'a recovered yes',
        <String, Object>{},
        {combined: true, _confirmed: true},
        false,
        answered,
      ),
      (
        'an empty recovered store',
        <String, Object>{},
        <String, bool>{},
        false,
        TelemetryChoiceState.unanswered,
      ),
      (
        'an unchanged yes',
        {combined: true, _confirmed: true},
        {combined: true, _confirmed: true},
        true,
        answered,
      ),
    ]) {
      // main.dart can start analytics and engagement before Sentry.
      for (final engagementFirst in [true, false]) {
        test('$name between the two reads decides delivery with engagement '
            '${engagementFirst ? 'before' : 'after'} Sentry', () async {
          SharedPreferences.setMockInitialValues({...startup});
          final rows = <Object?>[];
          final engagementCalls = <String>[];
          final analytics = AnalyticsService(
            emitRemotely: true,
            rpc: (_, parameters) async {
              rows.add(parameters['p_event']);
              return 'recorded';
            },
            authBootstrap: () async => null,
          );
          addTearDown(analytics.dispose);
          final engagement = EngagementAnalyticsService(
            analytics: analytics,
            emitRemotely: true,
            authIdentity: () => null,
            rpc: (name, _) async {
              engagementCalls.add(name);
              return 'recorded';
            },
          );
          addTearDown(engagement.dispose);
          await analytics.bootstrapAuth();
          // Local recovery restores the archived settings after auth.
          final prefs = await SharedPreferences.getInstance();
          await prefs.clear();
          for (final MapEntry(:key, :value) in recovered.entries) {
            await prefs.setBool(key, value);
          }
          final sentry = _SdkSpy(analytics: analytics);
          Future<void> engagementStartup() async {
            await analytics.initialize();
            await engagement.initialize();
            await Future.wait([
              engagement.recordInstall(),
              engagement.onSessionStart(),
            ]);
          }

          if (engagementFirst) await engagementStartup();
          await sentry.initialize(() {});
          if (!engagementFirst) await engagementStartup();
          await analytics.logEvent('app_started');
          await analytics.flushForTesting();
          expect(analytics.isEnabled, on);
          expect(analytics.telemetryChoice, choice);
          expect(sentry.initializations, on ? 1 : 0);
          expect(rows, on ? isNotEmpty : isEmpty);
          if (!on) expect(engagementCalls, isEmpty);
          sentry.dispose();
          await sentry.setEnabled(false);
        });
      }
    }

    for (final engagementFirst in [true, false]) {
      test('a failed second read turns reports off with engagement '
          '${engagementFirst ? 'before' : 'after'} Sentry', () async {
        final lines = _recordLogLines();
        SharedPreferences.setMockInitialValues({
          combined: true,
          _confirmed: true,
        });
        final rows = <Object?>[];
        final engagementCalls = <String>[];
        var loads = 0;
        final analytics = AnalyticsService(
          emitRemotely: true,
          rpc: (_, parameters) async {
            rows.add(parameters['p_event']);
            return 'recorded';
          },
          authBootstrap: () async => null,
          preferencesLoader: () async {
            if (loads++ == 0) return SharedPreferences.getInstance();
            throw StateError('synthetic recheck failure');
          },
        );
        addTearDown(analytics.dispose);
        final engagement = EngagementAnalyticsService(
          analytics: analytics,
          emitRemotely: true,
          authIdentity: () => null,
          rpc: (name, _) async {
            engagementCalls.add(name);
            return 'recorded';
          },
        );
        addTearDown(engagement.dispose);
        await analytics.bootstrapAuth();
        expect(analytics.isEnabled, isTrue);
        final sentry = _SdkSpy(analytics: analytics);
        Future<void> engagementStartup() async {
          await analytics.initialize();
          await engagement.initialize();
          await Future.wait([
            engagement.recordInstall(),
            engagement.onSessionStart(),
          ]);
        }

        if (engagementFirst) await engagementStartup();
        await sentry.initialize(() {});
        if (!engagementFirst) await engagementStartup();
        await analytics.logEvent('app_started');
        await analytics.flushForTesting();
        expect(loads, 2);
        expect(analytics.isEnabled, isFalse);
        expect(analytics.telemetryChoice, TelemetryChoiceState.unreadable);
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getBool(combined), isTrue);
        expect(sentry.initializations, 0);
        expect(rows, isEmpty);
        expect(engagementCalls, isEmpty);
        final degraded = lines.where(
          (line) =>
              line.contains(LogEvents.analyticsInitializationDegraded.id) &&
              line.contains('phase='),
        );
        expect(degraded, hasLength(1));
        expect(degraded.single, contains('phase=recheck_preference'));
        expect(degraded.single, contains('fallback=disabled'));
        expect(lines.join('\n'), isNot(contains('phase=load_preference')));
        sentry.dispose();
        await sentry.setEnabled(false);
      });
    }
  });

  group('an ordinary row in flight across a saved withdrawal', () {
    late AnalyticsService analytics;
    late List<Map<String, dynamic>> sent;
    Completer<String>? held;
    String? heldRpc;
    Object? heldRowId;

    setUp(() async {
      sent = [];
      held = null;
      heldRpc = null;
      heldRowId = null;
      analytics = AnalyticsService(
        emitRemotely: true,
        authBootstrap: () async => null,
        rpc: (name, parameters) {
          final gate = held;
          if (gate != null && heldRowId == null) {
            heldRpc = name;
            heldRowId = parameters['p_client_row_id'];
            return gate.future;
          }
          sent.add(Map<String, dynamic>.from(parameters));
          return Future<String>.value('recorded');
        },
      );
      addTearDown(analytics.dispose);
      await analytics.initialize();
      await analytics.setEnabled(true);
      expect(analytics.isEnabled, isTrue);
      sent.clear();
    });

    Future<void> holdOrdinaryRow() async {
      held = Completer<String>();
      heldRowId = null;
      unawaited(
        analytics.logEvent(
          LogEvents.apiProviderDegraded.id,
          level: LogLevel.warning,
        ),
      );
      await pumpEventQueue();
      expect(heldRpc, 'record_app_log_v2');
      expect(heldRowId, isA<String>());
    }

    Future<void> saveAndVerify(bool value) async {
      await analytics.setEnabled(value);
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      expect(prefs.getBool(AnalyticsService.enabledPreferenceKey), value);
    }

    Future<List<Object?>> replayedRowIds() async {
      analytics.clearRemoteCooldownForTesting();
      await analytics.flushForTesting();
      return [for (final row in sent) row['p_client_row_id']];
    }

    /// Logs a fresh warning without clearing any cooldown and returns the
    /// events that reached the RPC at once.
    Future<List<Object?>> sendFreshEvent() async {
      sent.clear();
      await analytics.logEvent(
        LogEvents.settingsAppLockBiometricDegraded.id,
        level: LogLevel.warning,
      );
      await pumpEventQueue();
      return [for (final row in sent) row['p_event']];
    }

    late Future<void> heldReplay;

    /// Fails the ordinary row once so it waits in the buffer, then holds its
    /// replay RPC in [heldReplay].
    Future<void> holdBufferedReplay() async {
      await holdOrdinaryRow();
      final rowId = heldRowId;
      held!.completeError(StateError('synthetic transport failure'));
      await pumpEventQueue();
      expect(
        analytics.pendingLogsForTesting.map((row) => row['client_row_id']),
        [rowId],
      );
      held = Completer<String>();
      heldRowId = null;
      analytics.clearRemoteCooldownForTesting();
      heldReplay = analytics.flushForTesting();
      await pumpEventQueue();
      expect(heldRowId, rowId);
    }

    test('a failure after withdrawal and a new yes is not replayed', () async {
      await holdOrdinaryRow();
      await saveAndVerify(false);
      await saveAndVerify(true);
      sent.clear();
      held!.completeError(StateError('synthetic transport failure'));
      await pumpEventQueue();
      expect(analytics.pendingLogsForTesting, isEmpty);
      // No cooldown from the retired row holds back the current consent.
      expect(await sendFreshEvent(), [
        LogEvents.settingsAppLockBiometricDegraded.id,
      ]);
      expect(analytics.pendingLogsForTesting, isEmpty);
      expect(await replayedRowIds(), isNot(contains(heldRowId)));
    });

    test(
      'a replay failure after withdrawal and a new yes changes nothing',
      () async {
        await holdBufferedReplay();
        final rowId = heldRowId;
        await saveAndVerify(false);
        expect(analytics.isEnabled, isFalse);
        expect(analytics.pendingLogsForTesting, isEmpty);
        await saveAndVerify(true);
        held!.completeError(StateError('synthetic transport failure'));
        await heldReplay;
        expect(analytics.pendingLogsForTesting, isEmpty);
        expect(await sendFreshEvent(), [
          LogEvents.settingsAppLockBiometricDegraded.id,
        ]);
        expect(analytics.pendingLogsForTesting, isEmpty);
        expect(await replayedRowIds(), isNot(contains(rowId)));
      },
    );

    test('an uninterrupted replay failure still sets the cooldown', () async {
      await holdBufferedReplay();
      final rowId = heldRowId;
      held!.completeError(StateError('synthetic transport failure'));
      await heldReplay;
      expect(await sendFreshEvent(), isEmpty);
      expect(
        analytics.pendingLogsForTesting.map((row) => row['client_row_id']),
        contains(rowId),
      );
      expect(
        analytics.pendingLogsForTesting.map((row) => row['event']),
        contains(LogEvents.settingsAppLockBiometricDegraded.id),
      );
    });

    test('an uninterrupted yes retries the failed row once', () async {
      await holdOrdinaryRow();
      held!.completeError(StateError('synthetic transport failure'));
      await pumpEventQueue();
      expect(
        analytics.pendingLogsForTesting.map((row) => row['client_row_id']),
        [heldRowId],
      );
      expect(await replayedRowIds(), [heldRowId]);
    });

    test('a withdrawal alone retries nothing', () async {
      await holdOrdinaryRow();
      await saveAndVerify(false);
      held!.completeError(StateError('synthetic transport failure'));
      await pumpEventQueue();
      expect(analytics.pendingLogsForTesting, isEmpty);
      expect(await replayedRowIds(), isEmpty);
    });

    test('a stale result after a new yes has no effect', () async {
      await holdOrdinaryRow();
      await saveAndVerify(false);
      await saveAndVerify(true);
      final rejected = analytics.rejectedPayloadCountForTesting;
      held!.complete('unexpected_result');
      await pumpEventQueue();
      expect(analytics.rejectedPayloadCountForTesting, rejected);

      // The same result under uninterrupted consent is still counted.
      await holdOrdinaryRow();
      held!.complete('unexpected_result');
      await pumpEventQueue();
      expect(analytics.rejectedPayloadCountForTesting, rejected + 1);
    });
  });

  test('failed persistence of a yes stays off and can be retried', () async {
    final prefs = _ChoicePreferences({})..acknowledge = false;
    final analytics = AnalyticsService(
      emitRemotely: false,
      authBootstrap: () async => null,
      preferencesLoader: () async => prefs,
    );
    await analytics.bootstrapAuth();
    final sentry = _SdkSpy(analytics: analytics);
    await sentry.initialize(() {});
    final saving = sentry.setTelemetryEnabled(true);
    expect(analytics.isEnabled, isFalse);
    await expectLater(
      saving,
      throwsA(isA<TelemetryConsentPersistenceException>()),
    );
    expect(analytics.isEnabled, isFalse);
    expect(sentry.isEnabled, isFalse);
    expect(sentry.initializations, 0);
    expect(analytics.telemetryChoice, TelemetryChoiceState.unanswered);
    expect(prefs.values, isEmpty);

    prefs.acknowledge = true;
    await sentry.setTelemetryEnabled(true);
    expect(analytics.isEnabled, isTrue);
    expect(sentry.isActive, isTrue);
    expect(sentry.initializations, 1);
    expect(analytics.telemetryChoice, TelemetryChoiceState.answered);
    expect(prefs.values, {
      AnalyticsService.enabledPreferenceKey: true,
      _confirmed: true,
    });
    sentry.dispose();
    await sentry.setEnabled(false);
  });

  // Real time: the consent write queues are process-wide futures that a
  // fake clock started in a later zone cannot drive.
  test('a yes saved after the storage budget never enables', () async {
    final prefs = _ChoicePreferences({});
    final gate = Completer<void>();
    var loads = 0;
    final analytics = AnalyticsService(
      emitRemotely: false,
      authBootstrap: () async => null,
      preferencesLoader: () async {
        // Hold the loader of the first write of true past the budget.
        if (loads++ == 1) await gate.future;
        return prefs;
      },
    );
    await analytics.bootstrapAuth();
    final sentry = _SdkSpy(analytics: analytics);
    final refused = expectLater(
      sentry.setTelemetryEnabled(true),
      throwsA(isA<TimeoutException>()),
    );
    await Future<void>.delayed(
      InteractionBudgets.storage + const Duration(milliseconds: 100),
    );
    expect(loads, 2, reason: 'The save is still held at its loader.');
    expect(analytics.isEnabled, isFalse);
    expect(sentry.isEnabled, isFalse);
    expect(analytics.telemetryChoice, TelemetryChoiceState.unanswered);

    gate.complete();
    await refused;
    expect(analytics.isEnabled, isFalse);
    expect(sentry.isEnabled, isFalse);
    expect(sentry.initializations, 0);
    // The refused yes leaves the choice unanswered; the late yes wrote nothing.
    expect(prefs.values, isEmpty);
    expect(analytics.telemetryChoice, TelemetryChoiceState.unanswered);
    final relaunched = AnalyticsService(
      emitRemotely: false,
      authBootstrap: () async => null,
      preferencesLoader: () async => prefs,
    );
    await relaunched.bootstrapAuth();
    expect(relaunched.isEnabled, isFalse);
    expect(relaunched.telemetryChoice, TelemetryChoiceState.unanswered);

    // The writer stays usable: a prompt retry is acknowledged normally.
    await sentry.setTelemetryEnabled(true);
    expect(analytics.isEnabled, isTrue);
    expect(sentry.initializations, 1);
    expect(prefs.values[AnalyticsService.enabledPreferenceKey], isTrue);
    sentry.dispose();
    await sentry.setEnabled(false);
  });

  // Real time, for the same reason as the test above.
  test('a yes stored but unanswered past the budget is no answer', () async {
    final prefs = _ChoicePreferences({})..storedYesGate = Completer<void>();
    AnalyticsService launch() => AnalyticsService(
      emitRemotely: false,
      authBootstrap: () async => null,
      preferencesLoader: () async => prefs,
    );
    final analytics = launch();
    await analytics.bootstrapAuth();
    final sentry = _SdkSpy(analytics: analytics);
    final refused = expectLater(
      sentry.setTelemetryEnabled(true),
      throwsA(isA<TimeoutException>()),
    );
    await Future<void>.delayed(
      InteractionBudgets.storage + const Duration(milliseconds: 100),
    );
    expect(prefs.values, {
      _guard: true,
      AnalyticsService.enabledPreferenceKey: true,
    }, reason: 'The yes is stored, but its save has not answered.');
    // A launch now, as after the app is killed here, finds no answer.
    final afterKill = launch();
    await afterKill.bootstrapAuth();
    expect(afterKill.isEnabled, isFalse);
    expect(afterKill.telemetryChoice, TelemetryChoiceState.unanswered);

    prefs.storedYesGate!.complete();
    await refused;
    expect(analytics.isEnabled, isFalse);
    expect(sentry.isEnabled, isFalse);
    expect(sentry.initializations, 0);
    // The late yes landed under its guard, which keeps the earlier no answer.
    expect(prefs.values, {
      _guard: true,
      AnalyticsService.enabledPreferenceKey: true,
    });
    final relaunched = launch();
    await relaunched.bootstrapAuth();
    expect(relaunched.isEnabled, isFalse);
    expect(relaunched.telemetryChoice, TelemetryChoiceState.unanswered);
    sentry.dispose();
    await sentry.setEnabled(false);
  });

  group('the device writer', () {
    const combined = AnalyticsService.enabledPreferenceKey;
    late _ChoicePreferences prefs;
    AnalyticsService launch({Future<SharedPreferences> Function()? loader}) =>
        AnalyticsService(
          emitRemotely: false,
          authBootstrap: () async => null,
          preferencesLoader: loader ?? () async => prefs,
        );

    test(
      'a failed yes on a stale unanswered facade keeps a saved no',
      () async {
        prefs = _ChoicePreferences({});
        final stale = launch();
        await stale.bootstrapAuth();
        expect(stale.telemetryChoice, TelemetryChoiceState.unanswered);
        await launch().setEnabled(false);
        prefs.refusedYes.add(combined);
        final sentry = _SdkSpy(analytics: stale);
        await expectLater(
          sentry.setTelemetryEnabled(true),
          throwsA(isA<TelemetryConsentPersistenceException>()),
        );
        expect(prefs.values, {combined: false, _guard: false});
        final relaunched = launch();
        await relaunched.bootstrapAuth();
        expect(relaunched.isEnabled, isFalse);
        expect(relaunched.telemetryChoice, TelemetryChoiceState.answered);
        sentry.dispose();
        await sentry.setEnabled(false);
      },
    );

    for (final readFails in [false, true]) {
      test(
        'a failed first yes while the launch read is '
        '${readFails ? 'unreadable' : 'pending'} invents no answer',
        () async {
          prefs = _ChoicePreferences({})..refusedYes.add(combined);
          final held = Completer<void>();
          var loads = 0;
          final analytics = launch(
            loader: () async {
              if (loads++ > 0) return prefs;
              if (readFails) throw StateError('synthetic read failure');
              await held.future;
              return prefs;
            },
          );
          final bootstrap = analytics.bootstrapAuth();
          if (readFails) await bootstrap;
          final sentry = _SdkSpy(analytics: analytics);
          await expectLater(
            sentry.setTelemetryEnabled(true),
            throwsA(isA<TelemetryConsentPersistenceException>()),
          );
          held.complete();
          await bootstrap;
          expect(analytics.isEnabled, isFalse);
          expect(prefs.values, {_guard: true});
          final relaunched = launch();
          await relaunched.bootstrapAuth();
          expect(relaunched.isEnabled, isFalse);
          expect(relaunched.telemetryChoice, TelemetryChoiceState.unanswered);
          sentry.dispose();
          await sentry.setEnabled(false);
        },
      );
    }

    test('a lost guard cannot replace an earlier refusal', () async {
      final lines = _recordLogLines();
      prefs = _ChoicePreferences({combined: false})..lostWrite = _guard;
      final analytics = launch();
      await analytics.bootstrapAuth();
      await expectLater(
        analytics.setEnabled(true),
        throwsA(isA<TelemetryConsentPersistenceException>()),
      );
      expect(prefs.values, {combined: false});
      expect(analytics.isEnabled, isFalse);
      expect(lines.join(), contains('phase=consent_write'));
    });

    test('a refused opt-in record leaves the old yes unanswered', () async {
      final lines = _recordLogLines();
      prefs = _ChoicePreferences({combined: true})..refusedYes.add(_confirmed);
      final analytics = launch();
      await analytics.bootstrapAuth();
      await expectLater(
        analytics.setEnabled(true),
        throwsA(isA<TelemetryConsentPersistenceException>()),
      );
      expect(analytics.isEnabled, isFalse);
      expect(prefs.values, {combined: true, _guard: true});
      expect(lines.join(), contains('phase=consent_write'));
      final restarted = launch();
      await restarted.bootstrapAuth();
      expect(restarted.isEnabled, isFalse);
      expect(restarted.telemetryChoice, TelemetryChoiceState.unanswered);
    });

    test('the guard is cleared only after the caller is answered', () async {
      prefs = _ChoicePreferences({combined: false})
        ..guardClearGate = Completer();
      final analytics = launch();
      await analytics.bootstrapAuth();
      final sentry = _SdkSpy(analytics: analytics);
      final save = sentry.saveTelemetryChoice(true);
      await save.acknowledged.timeout(const Duration(seconds: 2));
      expect(analytics.isEnabled, isTrue);
      // Killed now, a launch reads the earlier no from this image (see the
      // launch table above).
      expect(prefs.values, {combined: true, _guard: false, _confirmed: true});
      // A second boot in this process keeps the just acknowledged yes.
      final secondBoot = launch();
      await secondBoot.bootstrapAuth();
      expect(secondBoot.isEnabled, isTrue);
      expect(secondBoot.telemetryChoice, TelemetryChoiceState.answered);
      expect(analytics.isEnabled, isTrue);

      // A refusal now wins over the held cleanup of the earlier yes.
      final refusal = sentry.saveTelemetryChoice(false);
      expect(analytics.isEnabled, isFalse);
      expect(secondBoot.isEnabled, isFalse);
      prefs.guardClearGate!.complete();
      await refusal.completion;
      await expectLater(save.completion, completes);
      expect(prefs.values, {combined: false});
      final relaunched = launch();
      await relaunched.bootstrapAuth();
      expect(relaunched.isEnabled, isFalse);
      expect(relaunched.telemetryChoice, TelemetryChoiceState.answered);
      sentry.dispose();
      await sentry.setEnabled(false);
    });

    for (final afterYes in [false, true]) {
      test(
        'a refusal is acknowledged before a held guard removal '
        '${afterYes ? 'of the yes just saved' : 'over a saved yes'}',
        () async {
          prefs = _ChoicePreferences(
            afterYes ? {} : {combined: true, _confirmed: true},
          )..guardClearGate = Completer<void>();
          final analytics = launch();
          await analytics.bootstrapAuth();
          final sentry = _SdkSpy(analytics: analytics);
          final yes = afterYes ? sentry.saveTelemetryChoice(true) : null;
          await yes?.acknowledged.timeout(const Duration(seconds: 2));

          final refusal = sentry.saveTelemetryChoice(false);
          await refusal.acknowledged.timeout(const Duration(seconds: 2));
          expect(analytics.isEnabled, isFalse);
          expect(prefs.values[combined], isFalse);
          final relaunched = launch();
          await relaunched.bootstrapAuth();
          expect(relaunched.isEnabled, isFalse);
          expect(relaunched.telemetryChoice, TelemetryChoiceState.answered);

          prefs.guardClearGate!.complete();
          await refusal.completion.timeout(const Duration(seconds: 2));
          if (yes != null) await expectLater(yes.completion, completes);
          expect(prefs.values, {combined: false});
          sentry.dispose();
          await sentry.setEnabled(false);
        },
      );
    }

    // Real time: the late yes misses the storage budget.
    for (final superseded in [true, false]) {
      test(
        'a ${superseded ? 'superseded' : 'failed'} refusal keeps a later yes '
        'behind an older held guard removal',
        () async {
          var failLoad = false;
          prefs = _ChoicePreferences({})
            ..guardClearGate = Completer<void>()
            ..storedYesGate = Completer<void>();
          final analytics = launch(
            loader: () async {
              if (failLoad) {
                failLoad = false;
                throw StateError('synthetic read failure');
              }
              return prefs;
            },
          );
          await analytics.bootstrapAuth();
          final sentry = _SdkSpy(analytics: analytics);
          // The first refusal is saved; its guard removal is held.
          final first = sentry.saveTelemetryChoice(false);
          await first.acknowledged.timeout(const Duration(seconds: 2));

          // The second refusal ends before its tidy-up: retired by the yes in
          // the same turn, or failed at its read before the yes.
          failLoad = !superseded;
          final second = sentry.saveTelemetryChoice(false);
          final secondDone = expectLater(
            second.completion,
            throwsA(isA<TelemetryConsentPersistenceException>()),
          );
          if (!superseded) {
            await secondDone.timeout(const Duration(seconds: 2));
          }
          final yes = sentry.saveTelemetryChoice(true);
          final yesDone = expectLater(
            yes.completion,
            throwsA(isA<TimeoutException>()),
          );
          await secondDone.timeout(const Duration(seconds: 2));
          await Future<void>.delayed(const Duration(milliseconds: 50));

          prefs.guardClearGate!.complete();
          await first.completion.timeout(const Duration(seconds: 2));
          for (var i = 0; i < 100 && prefs.values[combined] != true; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          // The yes is stored and held; its guard keeps the earlier no.
          expect(prefs.values, {combined: true, _guard: false});
          final afterKill = launch();
          await afterKill.bootstrapAuth();
          expect(afterKill.isEnabled, isFalse);
          expect(afterKill.telemetryChoice, TelemetryChoiceState.answered);

          await Future<void>.delayed(
            InteractionBudgets.storage + const Duration(milliseconds: 100),
          );
          prefs.storedYesGate!.complete();
          await yesDone;
          expect(analytics.isEnabled, isFalse);
          expect(sentry.initializations, 0);
          expect(prefs.values, {combined: true, _guard: false});
          final relaunched = launch();
          await relaunched.bootstrapAuth();
          expect(relaunched.isEnabled, isFalse);
          expect(relaunched.telemetryChoice, TelemetryChoiceState.answered);
          sentry.dispose();
          await sentry.setEnabled(false);
        },
      );
    }

    test('a failed tidy-up after a saved yes writes no refusal', () async {
      prefs = _ChoicePreferences({})..refusedRemovals.add(_guard);
      final analytics = launch();
      await analytics.bootstrapAuth();
      final sentry = _SdkSpy(analytics: analytics);
      final save = sentry.saveTelemetryChoice(true);
      await save.acknowledged.timeout(const Duration(seconds: 2));
      await expectLater(
        save.completion,
        throwsA(isA<TelemetryConsentPersistenceException>()),
      );
      expect(analytics.isEnabled, isTrue);
      expect(sentry.isActive, isTrue);
      // The guard stays, so the yes is no answer at the next launch (see the
      // launch table above); this process keeps its acknowledged yes.
      expect(prefs.values, {combined: true, _guard: true, _confirmed: true});
      final secondBoot = launch();
      await secondBoot.bootstrapAuth();
      expect(secondBoot.isEnabled, isTrue);
      expect(analytics.isEnabled, isTrue);
      sentry.dispose();
      await sentry.setEnabled(false);
    });

    test('a re-read before a saved yes is tidied keeps the yes', () async {
      prefs = _ChoicePreferences({})..guardClearGate = Completer<void>();
      final analytics = launch();
      await analytics.bootstrapAuth();
      final sentry = _SdkSpy(analytics: analytics);
      final save = sentry.saveTelemetryChoice(true);
      await save.acknowledged.timeout(const Duration(seconds: 2));
      expect(prefs.values, {combined: true, _guard: true, _confirmed: true});
      // A fresh facade's cold-start re-read lands while this yes still holds
      // its guard; it reads the store and keeps the yes.
      var loads = 0;
      final secondBoot = launch(
        loader: () async {
          loads++;
          return prefs;
        },
      );
      await secondBoot.bootstrapAuth();
      final bootLoads = loads;
      await secondBoot.recheckStoredChoice();
      expect(loads, bootLoads + 1);
      expect(analytics.isEnabled, isTrue);
      expect(secondBoot.isEnabled, isTrue);
      expect(secondBoot.telemetryChoice, TelemetryChoiceState.answered);

      prefs.guardClearGate!.complete();
      await save.completion.timeout(const Duration(seconds: 2));
      expect(sentry.isActive, isTrue);
      expect(prefs.values, {combined: true, _confirmed: true});
      sentry.dispose();
      await sentry.setEnabled(false);
    });

    // Real time: the deadline is the storage budget.
    test('a yes over a saved yes that never answers keeps the yes', () async {
      prefs = _ChoicePreferences({combined: true, _confirmed: true});
      final analytics = launch();
      await analytics.bootstrapAuth();
      expect(analytics.isEnabled, isTrue);
      prefs.storedYesGate = Completer<void>();
      final sentry = _SdkSpy(analytics: analytics);
      final refused = expectLater(
        sentry.setTelemetryEnabled(true),
        throwsA(isA<TimeoutException>()),
      );
      await Future<void>.delayed(
        InteractionBudgets.storage + const Duration(milliseconds: 100),
      );
      // Refused in this process at once, before any reset.
      expect(analytics.isEnabled, isFalse);
      expect(sentry.isEnabled, isFalse);
      expect(prefs.values, {combined: true, _confirmed: true});
      prefs.storedYesGate!.complete();
      await refused;
      // This yes changed no answer, so it wrote no guard.
      expect(prefs.values, {combined: true, _confirmed: true});
      // A later launch reads the saved yes as an answer. This process keeps
      // the retired attempt's denial until a yes is acknowledged.
      expect(analytics.isEnabled, isFalse);
      final relaunched = launch();
      await relaunched.bootstrapAuth();
      expect(relaunched.telemetryChoice, TelemetryChoiceState.answered);
      sentry.dispose();
      await sentry.setEnabled(false);
    });

    test(
      'a superseded yes whose SDK start fails keeps the newer yes',
      () async {
        prefs = _ChoicePreferences({});
        final analytics = launch();
        await analytics.bootstrapAuth();
        final sentry = _FirstStartFails(analytics: analytics)
          ..initializeGate = Completer<void>();
        final first = sentry.saveTelemetryChoice(true);
        final firstDone = expectLater(first.completion, throwsStateError);
        await first.acknowledged.timeout(const Duration(seconds: 2));
        while (sentry.initializations == 0) {
          await Future<void>.delayed(Duration.zero);
        }
        // The SDK start of the first yes is held while a no is saved, then a
        // newer yes is acknowledged before the old start fails.
        await analytics.setEnabled(false);
        final second = sentry.saveTelemetryChoice(true);
        await second.acknowledged.timeout(const Duration(seconds: 2));
        sentry.initializeGate!.complete();
        await firstDone;
        await second.completion.timeout(const Duration(seconds: 2));
        expect(analytics.isEnabled, isTrue);
        expect(sentry.isActive, isTrue);
        expect(sentry.initializations, 2);
        expect(prefs.values, {combined: true, _confirmed: true});
        final relaunched = launch();
        await relaunched.bootstrapAuth();
        expect(relaunched.isEnabled, isTrue);
        expect(relaunched.telemetryChoice, TelemetryChoiceState.answered);
        sentry.dispose();
        await sentry.setEnabled(false);
      },
    );
  });

  test('a saved yes stands while its report and SDK start are slow', () async {
    SharedPreferences.setMockInitialValues({});
    final rpcGate = Completer<void>();
    final rows = <String?>[];
    final analytics = AnalyticsService(
      emitRemotely: true,
      rpc: (_, params) async {
        rows.add(params['p_event'] as String?);
        await rpcGate.future;
        return 'recorded';
      },
      authBootstrap: () async => null,
    );
    addTearDown(analytics.dispose);
    await analytics.initialize();
    expect(analytics.telemetryChoice, TelemetryChoiceState.unanswered);
    final sentry = _SdkSpy(analytics: analytics)
      ..initializeGate = Completer<void>();
    var settled = false;
    final save = sentry.saveTelemetryChoice(true);
    final saving = save.completion.whenComplete(() {
      settled = true;
    });
    // The caller is answered within the budget while both receivers are held.
    await save.acknowledged.timeout(InteractionBudgets.storage);
    expect(analytics.isEnabled, isTrue);
    expect(settled, isFalse);
    await Future<void>.delayed(
      InteractionBudgets.storage + const Duration(milliseconds: 100),
    );
    expect(rows, ['analytics.analytics_enabled.emitted']);
    expect(sentry.initializations, 1, reason: 'The SDK start is still held.');
    expect(settled, isFalse);

    rpcGate.complete();
    sentry.initializeGate!.complete();
    await saving;
    expect(analytics.isEnabled, isTrue);
    expect(sentry.isActive, isTrue);
    expect(analytics.telemetryChoice, TelemetryChoiceState.answered);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool(AnalyticsService.enabledPreferenceKey), isTrue);
    sentry.dispose();
    await sentry.setEnabled(false);
  });

  group('a refusal while the first yes is still busy', () {
    const combined = AnalyticsService.enabledPreferenceKey;
    late List<Map<String, dynamic>> calls;
    late Completer<String> reportGate;
    late bool holdReport;
    Object? heldRowId;

    Future<AnalyticsService> start({required bool report}) async {
      SharedPreferences.setMockInitialValues({});
      calls = [];
      reportGate = Completer<String>();
      holdReport = report;
      heldRowId = null;
      final analytics = AnalyticsService(
        emitRemotely: true,
        authBootstrap: () async => null,
        rpc: (name, params) {
          final event = params['p_event'] as String?;
          // Holds only the first report of the yes.
          if (holdReport &&
              heldRowId == null &&
              (event?.contains('analytics_enabled') ?? false)) {
            heldRowId = params['p_client_row_id'];
            return reportGate.future;
          }
          calls.add(Map<String, dynamic>.from(params));
          return Future<String>.value('recorded');
        },
      );
      addTearDown(analytics.dispose);
      await analytics.initialize();
      expect(analytics.telemetryChoice, TelemetryChoiceState.unanswered);
      return analytics;
    }

    Future<Object?> outcome(Future<void> future) =>
        future.then<Object?>((_) => null, onError: (Object error) => error);

    for (final (report, sdk) in [
      (true, false),
      (false, true),
      (true, true),
      (false, false),
    ]) {
      for (final reEnable in [false, true]) {
        for (final staleFailure in [true, false]) {
          if (!report && !staleFailure) continue;
          test('is saved at once with the report ${report ? 'held' : 'free'} '
              'and the SDK start ${sdk ? 'held' : 'free'}'
              '${report ? ', a stale ${staleFailure ? 'failure' : 'success'}' : ''}'
              '${reEnable ? ', then a new yes' : ''}', () async {
            final analytics = await start(report: report);
            final sentry = _SdkSpy(analytics: analytics)
              ..initializeGate = sdk ? Completer<void>() : null;
            final yes = sentry.saveTelemetryChoice(true);
            final yesDone = outcome(yes.completion);
            await yes.acknowledged.timeout(const Duration(seconds: 2));
            await pumpEventQueue();
            expect(heldRowId, report ? isA<String>() : isNull);
            expect(sentry.initializations, 1);

            final no = sentry.saveTelemetryChoice(false);
            final noDone = outcome(no.completion);
            expect(analytics.isEnabled, isFalse);
            expect(sentry.isEnabled, isFalse);
            // Saved and acknowledged while the old work is still held.
            await no.acknowledged.timeout(InteractionBudgets.storage);
            final prefs = await SharedPreferences.getInstance();
            await prefs.reload();
            expect(prefs.getBool(combined), isFalse);
            expect(prefs.containsKey(_guard), isFalse);
            final fresh = AnalyticsService(
              emitRemotely: false,
              authBootstrap: () async => null,
            );
            await fresh.bootstrapAuth();
            expect(fresh.isEnabled, isFalse);
            expect(fresh.telemetryChoice, TelemetryChoiceState.answered);
            if (reEnable) {
              final again = sentry.saveTelemetryChoice(true);
              await again.acknowledged.timeout(const Duration(seconds: 2));
              expect(analytics.isEnabled, isTrue);
            }

            if (report) {
              staleFailure
                  ? reportGate.completeError(
                      StateError('synthetic transport failure'),
                    )
                  : reportGate.complete('recorded');
            }
            sentry.initializeGate?.complete();
            expect(await yesDone, isNull);
            expect(await noDone, isNull);
            await pumpEventQueue();
            await prefs.reload();
            expect(prefs.getBool(combined), reEnable);
            expect(analytics.isEnabled, reEnable);
            expect(sentry.isActive, reEnable);
            // The retired report is neither kept nor sent again.
            final rowIds = [
              for (final row in analytics.pendingLogsForTesting)
                row['client_row_id'],
            ];
            analytics.clearRemoteCooldownForTesting();
            await analytics.flushForTesting();
            if (report) {
              expect(rowIds, isNot(contains(heldRowId)));
              expect(
                calls.map((call) => call['p_client_row_id']),
                isNot(contains(heldRowId)),
              );
            }
            sentry.dispose();
            await sentry.setEnabled(false);
          });
        }
      }
    }

    test('an uninterrupted first report that fails is retried once', () async {
      final analytics = await start(report: true);
      final sentry = _SdkSpy(analytics: analytics);
      final yes = sentry.saveTelemetryChoice(true);
      await yes.acknowledged.timeout(const Duration(seconds: 2));
      await pumpEventQueue();
      expect(heldRowId, isA<String>());
      reportGate.completeError(StateError('synthetic transport failure'));
      await yes.completion.timeout(const Duration(seconds: 2));
      expect(
        analytics.pendingLogsForTesting.map((row) => row['client_row_id']),
        [heldRowId],
      );
      analytics.clearRemoteCooldownForTesting();
      await analytics.flushForTesting();
      expect(
        calls.where((call) => call['p_client_row_id'] == heldRowId),
        hasLength(1),
      );
      sentry.dispose();
      await sentry.setEnabled(false);
    });
  });

  // Backup capture and restore read and write the same answer in this queue.
  group('the shared preference queue', () {
    const combined = AnalyticsService.enabledPreferenceKey;
    late _AnswerStore store;
    late AnalyticsService analytics;

    AnalyticsService launch() =>
        AnalyticsService(emitRemotely: false, authBootstrap: () async => null);

    Future<void> start(Map<String, Object> values) async {
      final previous = SharedPreferencesStorePlatform.instance;
      SharedPreferences.setMockInitialValues({});
      store = _AnswerStore(values);
      SharedPreferencesStorePlatform.instance = store;
      addTearDown(() async {
        store
          ..failure = null
          ..release();
        // A refusal waits for every earlier write and tidy-up.
        await analytics.setEnabled(false);
        analytics.dispose();
        SharedPreferencesStorePlatform.instance = previous;
      });
      analytics = launch();
      await analytics.bootstrapAuth();
    }

    /// Queues earlier preference work that ends only when the result completes.
    Completer<void> holdQueue() {
      final held = Completer<void>();
      final predecessor = ThemePreferenceFormat.serialize(() => held.future);
      addTearDown(() async {
        if (!held.isCompleted) held.complete();
        await predecessor;
      });
      return held;
    }

    TelemetryOptIn save(
      bool answer, {
      Duration within = const Duration(minutes: 1),
    }) {
      if (!answer) return analytics.optOut();
      final yes = analytics.optIn(within: within);
      return (acknowledged: yes.acknowledged, completion: yes.completion);
    }

    Future<void> expectRelaunch({required bool answer}) async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      expect(prefs.getBool(combined), answer);
      expect(prefs.containsKey(_guard), isFalse);
      final relaunched = launch();
      await relaunched.bootstrapAuth();
      expect(relaunched.isEnabled, answer);
      expect(relaunched.telemetryChoice, TelemetryChoiceState.answered);
    }

    for (final answer in [true, false]) {
      final name = answer ? 'yes' : 'no';

      test('a $name waits for earlier preference work', () async {
        await start({combined: !answer, if (!answer) _confirmed: true});
        expect(analytics.isEnabled, !answer);
        final held = holdQueue();
        var acknowledged = false;
        final saving = save(answer);
        final acknowledgement = saving.acknowledged.then((_) {
          acknowledged = true;
        });
        expect(analytics.isEnabled, isFalse, reason: 'Reports stop at once.');
        await pumpEventQueue();
        expect(store.answerWrites, isEmpty);
        expect(acknowledged, isFalse);
        expect(analytics.isEnabled, isFalse);

        held.complete();
        await acknowledgement;
        expect(store.answerWrites, [
          if (answer) '$_guard=false',
          '$combined=$answer',
        ]);
        expect(analytics.isEnabled, answer);
        await saving.completion;
        await expectRelaunch(answer: answer);
      });

      test('later preference work waits for the verified $name', () async {
        await start({combined: !answer, if (!answer) _confirmed: true});
        store.hold = combined;
        var acknowledged = false;
        final saving = save(answer);
        final acknowledgement = saving.acknowledged.then((_) {
          acknowledged = true;
        });
        await store.holding.future;
        (bool, bool?)? seen;
        final later = ThemePreferenceFormat.serialize(() async {
          final prefs = await SharedPreferences.getInstance();
          await prefs.reload();
          seen = (acknowledged, prefs.getBool(combined));
        });
        await pumpEventQueue();
        expect(seen, isNull);
        expect(acknowledged, isFalse);

        store.release();
        await Future.wait([acknowledgement, later, saving.completion]);
        expect(seen, (true, answer));
        expect(analytics.isEnabled, answer);
      });

      test('the tidy-up of a $name holds no preference work', () async {
        await start({combined: !answer, _guard: true});
        store.hold = _guard;
        store.holdRemoval = true;
        final saving = save(answer);
        await saving.acknowledged;
        await store.holding.future;
        expect(await ThemePreferenceFormat.serialize(() async => 42), 42);
        store.release();
        await saving.completion;
        await expectRelaunch(answer: answer);
      });

      test('a $name the store fails releases the queue', () async {
        await start({combined: !answer, if (!answer) _confirmed: true});
        final lines = _recordLogLines();
        store.failure = StateError('private_storage_failure_canary');
        final saving = save(answer);
        final refused = throwsA(isA<TelemetryConsentPersistenceException>());
        await Future.wait([
          expectLater(saving.acknowledged, refused),
          expectLater(saving.completion, refused),
        ]);
        expect(analytics.isEnabled, isFalse);
        expect(await ThemePreferenceFormat.serialize(() async => 42), 42);
        final receipt = lines.singleWhere(
          (line) => line.contains('phase=consent_write'),
        );
        expect(receipt, contains(LogEvents.analyticsInitializationDegraded.id));
        expect(receipt, contains('requestedValue=$answer'));
        expect(receipt, contains('errorRuntimeType=StateError'));
        expect(lines.join('\n'), isNot(contains('canary')));

        store.failure = null;
        await save(answer).completion;
        await expectRelaunch(answer: answer);
      });
    }

    test('a refusal retires a yes still waiting in the queue', () async {
      await start({});
      final held = holdQueue();
      final yes = save(true);
      final refused = throwsA(isA<TelemetryConsentPersistenceException>());
      final retired = Future.wait([
        expectLater(yes.acknowledged, refused),
        expectLater(yes.completion, refused),
      ]);
      await pumpEventQueue();
      final no = save(false);
      await pumpEventQueue();
      expect(store.answerWrites, isEmpty);

      held.complete();
      await retired;
      await no.completion;
      expect(store.answerWrites, ['$combined=false']);
      expect(analytics.isEnabled, isFalse);
      await expectRelaunch(answer: false);
    });

    test('a deadline retires a yes still waiting in the queue', () async {
      await start({combined: false});
      final held = holdQueue();
      final yes = save(true, within: Duration.zero);
      final retired = expectLater(
        yes.completion,
        throwsA(isA<TelemetryConsentPersistenceException>()),
      );
      // The deadline answers the caller while the queue is still held.
      await expectLater(yes.acknowledged, throwsA(isA<TimeoutException>()));
      expect(store.answerWrites, isEmpty);

      held.complete();
      await retired;
      expect(store.answerWrites, isEmpty);
      expect(analytics.isEnabled, isFalse);
      await expectRelaunch(answer: false);

      await save(true).completion;
      expect(analytics.isEnabled, isTrue);
      await expectRelaunch(answer: true);
    });

    test('a yes superseded during its write never enables reports', () async {
      await start({});
      final published = <bool>[];
      addTearDown(
        analytics.addConsentListener((enabled, _) => published.add(enabled)),
      );
      store.hold = combined;
      final yes = save(true);
      final refused = throwsA(isA<TelemetryConsentPersistenceException>());
      final retired = Future.wait([
        expectLater(yes.acknowledged, refused),
        expectLater(yes.completion, refused),
      ]);
      await store.holding.future;
      final no = save(false);
      store.release();
      await retired;
      await no.completion;
      expect(published, isNot(contains(true)));
      expect(store.answerWrites, [
        '$_guard=true',
        '$combined=true',
        '$combined=false',
      ]);
      await expectRelaunch(answer: false);
    });
  });
}

/// Device keys used by the consent writer.
const _confirmed = 'analytics_enabled_explicit';
const _guard = 'analytics_enabled_unconfirmed';

List<String> _recordLogLines() {
  final lines = <String>[];
  AppLogger.instance.installSessionSink(lines.add);
  addTearDown(AppLogger.instance.clearSessionSink);
  return lines;
}

/// Synthetic preferences that keep real value types, so a wrong type throws
/// like the plugin, and can refuse or hold every write.
class _ChoicePreferences extends Fake implements SharedPreferences {
  _ChoicePreferences(this.values);
  final Map<String, Object> values;
  bool acknowledge = true;
  bool acknowledgeSetBool = true;
  String? lostWrite;
  Completer<void>? writeGate;

  /// Holds the answer to a combined yes after it is stored, like a native
  /// write that has landed but not answered.
  Completer<void>? storedYesGate;

  /// Keys whose write of true is refused; other writes still land.
  final refusedYes = <String>{};

  /// Holds the removal of the yes guard, the last step of a saved yes.
  Completer<void>? guardClearGate;

  /// Keys whose removal is refused; other writes still land.
  final refusedRemovals = <String>{};

  @override
  bool? getBool(String key) => values[key] as bool?;

  @override
  Future<bool> setBool(String key, bool value) async {
    await writeGate?.future;
    if (!acknowledge || !acknowledgeSetBool) return false;
    if (value && refusedYes.contains(key)) return false;
    if (key == lostWrite) return true;
    values[key] = value;
    if (key == AnalyticsService.enabledPreferenceKey && value) {
      await storedYesGate?.future;
    }
    return true;
  }

  @override
  Future<bool> remove(String key) async {
    await writeGate?.future;
    if (key == _guard) await guardClearGate?.future;
    if (!acknowledge || refusedRemovals.contains(key)) return false;
    values.remove(key);
    return true;
  }

  @override
  Future<void> reload() async {}
  @override
  bool containsKey(String key) => values.containsKey(key);
}

/// Synthetic device storage under the real preferences plugin. It records each
/// write of the answer or its guard and can hold or fail one.
class _AnswerStore extends InMemorySharedPreferencesStore {
  _AnswerStore(Map<String, Object> values)
    : super.withData({
        for (final MapEntry(:key, :value) in values.entries)
          '$_prefix$key': value,
      });
  static const _prefix = 'flutter.';
  final answerWrites = <String>[];

  /// Fails every write of the answer.
  Object? failure;

  /// The key whose next write, or removal with [holdRemoval], is held after it
  /// is stored; [holding] completes once it is.
  String? hold;
  bool holdRemoval = false;
  final holding = Completer<void>();
  final _released = Completer<void>();

  void release() {
    if (!_released.isCompleted) _released.complete();
  }

  Future<void> _holdAt(String key, {required bool removal}) async {
    if (key != '$_prefix$hold' || removal != holdRemoval) return;
    if (!holding.isCompleted) holding.complete();
    await _released.future;
  }

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    final name = key.substring(_prefix.length);
    if (name == AnalyticsService.enabledPreferenceKey || name == _guard) {
      answerWrites.add('$name=$value');
    }
    if (name == AnalyticsService.enabledPreferenceKey) {
      if (failure case final error?) throw error;
    }
    final stored = await super.setValue(valueType, key, value);
    await _holdAt(key, removal: false);
    return stored;
  }

  @override
  Future<bool> remove(String key) async {
    final removed = await super.remove(key);
    await _holdAt(key, removal: true);
    return removed;
  }
}

class _HeldSentry extends SdkTestSentryService {
  _HeldSentry({required super.analytics});
  final entered = Completer<void>();
  final release = Completer<void>();
  int captures = 0;
  int closes = 0;
  final scope = Scope(SentryOptions());
  @override
  bool get isSdkConfigured => true;
  @override
  Future<void> initializeSdk(AppRunner appRunner) async {
    entered.complete();
    await release.future;
    await appRunner();
  }

  @override
  Future<void> closeSdk() async {
    closes++;
  }

  @override
  FutureOr<void> configureSdkScope(ScopeCallback callback) => callback(scope);
  @override
  Future<SentryId> captureExceptionForTest({
    required Object throwable,
    StackTrace? stackTrace,
    ScopeCallback? withScope,
  }) async {
    captures++;
    return const SentryId.empty();
  }
}

class _ConsentPreferences extends _ChoicePreferences {
  _ConsentPreferences()
    : super({AnalyticsService.enabledPreferenceKey: true, _confirmed: true});

  bool get enabled => values[AnalyticsService.enabledPreferenceKey] == true;
  bool reloadFails = false;

  @override
  Future<void> reload() async {
    if (reloadFails) throw StateError('synthetic reload refusal');
  }
}

class _SdkSpy extends SdkTestSentryService {
  _SdkSpy({required super.analytics});
  int initializations = 0;
  int closes = 0;
  Completer<void>? closeGate;
  bool closeFails = false;
  bool initializeFails = false;
  Completer<void>? initializeGate;
  final closeEntered = Completer<void>();
  final scope = Scope(SentryOptions());
  @override
  bool get isSdkConfigured => true;
  @override
  Future<void> initializeSdk(AppRunner appRunner) async {
    initializations++;
    await initializeGate?.future;
    if (initializeFails) {
      throw StateError('synthetic SDK initialization refusal');
    }
    await appRunner();
  }

  @override
  Future<void> closeSdk() async {
    closes++;
    if (closeFails) throw StateError('synthetic native close refusal');
    if (!closeEntered.isCompleted) closeEntered.complete();
    if (closeGate != null) await closeGate!.future;
  }

  @override
  FutureOr<void> configureSdkScope(ScopeCallback callback) => callback(scope);
}

/// Holds its first SDK start at [initializeGate], then fails it; later starts
/// succeed.
class _FirstStartFails extends _SdkSpy {
  _FirstStartFails({required super.analytics});
  @override
  Future<void> initializeSdk(AppRunner appRunner) async {
    if (initializations > 0) return super.initializeSdk(appRunner);
    initializations++;
    await initializeGate!.future;
    throw StateError('synthetic SDK initialization refusal');
  }
}
