// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:sentry_flutter/sentry_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/features/settings/data/providers/settings_service_providers.dart'
    as settings;
import 'package:unboundchat/features/settings/presentation/providers/app_version_provider.dart';
import 'package:unboundchat/features/settings/data/providers/telemetry_choice_providers.dart'
    show telemetryChoiceOwnerProvider;
import 'package:unboundchat/features/settings/presentation/widgets/sections/about_section.dart';
import 'package:unboundchat/features/settings/presentation/widgets/telemetry_choice_dialog.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/audio/audio_cue_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/shared/widgets/app_feedback.dart';
import 'package:unboundchat/shared/widgets/open_rail/open_rail_switch.dart';

import '../../helpers/deployment_fixtures.dart';
import '../../helpers/diagnostics_sdk_test_bridge.dart';
import '../../helpers/test_app.dart';

class _MockAnalyticsService extends Mock implements AnalyticsService {}

class _MockSentryService extends Mock implements SentryService {}

class _MockAudioCueService extends Mock implements AudioCueService {}

/// The real consent services with only the SDK start held or refused.
class _HeldSdk extends SdkTestSentryService {
  _HeldSdk({required super.analytics});
  Completer<void> start = Completer<void>();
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

void main() {
  setUp(() async {
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
    addTearDown(() => BackendBuildProfile.debugSelectedOverride = null);
    await initTestPreferences();
  });

  Future<void> pumpTile(
    WidgetTester tester,
    AnalyticsService analytics,
    SentryService sentry,
    AudioCueService audio,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          settings.analyticsServiceProvider.overrideWithValue(analytics),
          settings.analyticsEnabledProvider.overrideWithBuild(
            (ref, notifier) => false,
          ),
          settings.sentryServiceProvider.overrideWithValue(sentry),
          settings.audioCueServiceProvider.overrideWithValue(audio),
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

  bool switchValue(WidgetTester tester) =>
      tester.widget<OpenRailSwitch>(find.byType(OpenRailSwitch)).value;

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  testWidgets(
    'failed analytics write keeps the switch unchanged and shows a message',
    (tester) async {
      final l10n = AppLocalizationsEn();
      final analytics = _MockAnalyticsService();
      final sentry = _MockSentryService();
      final audio = _MockAudioCueService();

      when(() => audio.playToggle()).thenAnswer((_) async {});
      when(() => audio.playError()).thenAnswer((_) async {});
      when(() => analytics.isEnabled).thenReturn(false);
      when(() => sentry.saveTelemetryChoice(true)).thenAnswer((_) {
        // An unacknowledged yes fails both of its futures.
        final failed = Future<void>.error(
          StateError('preference_write_failed'),
        );
        return (acknowledged: failed, completion: failed);
      });

      await pumpTile(tester, analytics, sentry, audio);

      expect(switchValue(tester), isFalse);
      await tester.tap(find.text(l10n.helpImproveApp));
      await settle(tester);

      expect(switchValue(tester), isFalse);
      expect(find.text(l10n.failedToSave(l10n.unknownError)), findsOneWidget);
      verify(() => sentry.saveTelemetryChoice(true)).called(1);
      verifyNever(() => analytics.setEnabled(any()));
      verifyNever(() => sentry.setEnabled(any()));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'failed Sentry start after a saved yes turns off and shows a message',
    (tester) async {
      final l10n = AppLocalizationsEn();
      final analytics = _MockAnalyticsService();
      final sentry = _MockSentryService();
      final audio = _MockAudioCueService();
      final acknowledged = Completer<void>();
      final completion = Completer<void>();
      var enabled = false;

      when(() => audio.playToggle()).thenAnswer((_) async {});
      when(() => audio.playError()).thenAnswer((_) async {});
      // The consent owner reports failed enablement after its rollback has
      // actually settled. Its service tests verify persisted/native rollback;
      // this fixture verifies the UI consumes that joined result.
      when(() => analytics.isEnabled).thenAnswer((_) => enabled);
      when(() => sentry.saveTelemetryChoice(true)).thenReturn((
        acknowledged: acknowledged.future,
        completion: completion.future,
      ));

      await pumpTile(tester, analytics, sentry, audio);

      expect(switchValue(tester), isFalse);
      await tester.tap(find.text(l10n.helpImproveApp));
      await settle(tester);
      enabled = true;
      acknowledged.complete();
      await settle(tester);
      expect(switchValue(tester), isTrue);

      enabled = false;
      completion.completeError(StateError('sentry_write_failed'));
      await settle(tester);

      verify(() => sentry.saveTelemetryChoice(true)).called(1);
      verifyNever(() => analytics.setEnabled(any()));
      verifyNever(() => sentry.setEnabled(any()));
      expect(switchValue(tester), isFalse);
      expect(find.text(l10n.failedToSave(l10n.unknownError)), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('a saved yes stays on while its SDK start and report are slow', (
    tester,
  ) async {
    final l10n = AppLocalizationsEn();
    final analytics = _MockAnalyticsService();
    final sentry = _MockSentryService();
    final audio = _MockAudioCueService();
    final completion = Completer<void>();
    // The decline's SDK close is serialized behind the held SDK start.
    final declined = Completer<void>();
    var enabled = false;

    when(() => audio.playToggle()).thenAnswer((_) async {});
    when(() => audio.playError()).thenAnswer((_) async {});
    when(() => analytics.isEnabled).thenAnswer((_) => enabled);
    when(() => sentry.saveTelemetryChoice(true)).thenAnswer((_) {
      enabled = true;
      return (
        acknowledged: Future<void>.value(),
        completion: completion.future,
      );
    });
    when(() => sentry.saveTelemetryChoice(false)).thenAnswer((_) {
      enabled = false;
      return (acknowledged: declined.future, completion: declined.future);
    });

    await pumpTile(tester, analytics, sentry, audio);

    await tester.tap(find.text(l10n.helpImproveApp));
    await settle(tester);
    await tester.pump(
      InteractionBudgets.storage + const Duration(milliseconds: 100),
    );
    expect(completion.isCompleted, isFalse);
    expect(switchValue(tester), isTrue);
    expect(find.text(l10n.failedToSave(l10n.unknownError)), findsNothing);

    // The next decline shows off at once, while the SDK start is still held.
    await tester.tap(find.text(l10n.helpImproveApp));
    await settle(tester);
    verify(() => sentry.saveTelemetryChoice(false)).called(1);
    expect(switchValue(tester), isFalse);

    completion.complete();
    declined.complete();
    await settle(tester);
    expect(switchValue(tester), isFalse);
    expect(find.text(l10n.failedToSave(l10n.unknownError)), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'a yes acknowledged after Settings closed keeps the diagnostic for its '
    'late failure without touching the closed screen',
    (tester) async {
      final l10n = AppLocalizationsEn();
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final analytics = _MockAnalyticsService();
      final sentry = _MockSentryService();
      final audio = _MockAudioCueService();
      final acknowledged = Completer<void>();
      final completion = Completer<void>();

      when(() => audio.playToggle()).thenAnswer((_) async {});
      when(() => audio.playError()).thenAnswer((_) async {});
      when(() => analytics.isEnabled).thenReturn(true);
      when(() => sentry.saveTelemetryChoice(true)).thenReturn((
        acknowledged: acknowledged.future,
        completion: completion.future,
      ));

      await pumpTile(tester, analytics, sentry, audio);
      await tester.tap(find.text(l10n.helpImproveApp));
      await settle(tester);

      // Settings closes before the answer is acknowledged within its budget.
      await tester.pumpWidget(const SizedBox.shrink());
      acknowledged.complete();
      await settle(tester);
      completion.completeError(StateError('synthetic tidy-up failure'));
      await settle(tester);

      expect(
        lines.where(
          (line) =>
              line.contains(LogEvents.settingsAnalyticsPreferenceFailed.id),
        ),
        hasLength(1),
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a yes replaced by a no before its late failure reports nothing',
    (tester) async {
      final l10n = AppLocalizationsEn();
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final analytics = _MockAnalyticsService();
      final sentry = _MockSentryService();
      final audio = _MockAudioCueService();
      final completion = Completer<void>();
      var enabled = false;

      when(() => audio.playToggle()).thenAnswer((_) async {});
      when(() => audio.playError()).thenAnswer((_) async {});
      when(() => analytics.isEnabled).thenAnswer((_) => enabled);
      when(() => sentry.isEnabled).thenAnswer((_) => enabled);
      when(() => sentry.saveTelemetryChoice(true)).thenAnswer((_) {
        enabled = true;
        return (
          acknowledged: Future<void>.value(),
          completion: completion.future,
        );
      });
      when(() => sentry.saveTelemetryChoice(false)).thenAnswer((_) {
        enabled = false;
        return (
          acknowledged: Future<void>.value(),
          completion: Future<void>.value(),
        );
      });

      await pumpTile(tester, analytics, sentry, audio);
      await tester.tap(find.text(l10n.helpImproveApp));
      await settle(tester);
      expect(switchValue(tester), isTrue);
      await tester.tap(find.text(l10n.helpImproveApp));
      await settle(tester);
      expect(switchValue(tester), isFalse);

      // The retired yes fails only after the no took over.
      completion.completeError(StateError('synthetic tidy-up failure'));
      await settle(tester);

      expect(switchValue(tester), isFalse);
      expect(find.text(l10n.helpImproveAppOnUnconfirmed), findsNothing);
      expect(find.text(l10n.helpImproveAppOffIncomplete), findsNothing);
      expect(find.text(l10n.failedToSave(l10n.unknownError)), findsNothing);
      expect(
        lines.where(
          (line) =>
              line.contains(LogEvents.settingsAnalyticsPreferenceFailed.id),
        ),
        isEmpty,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'after Settings reopens the next choice closes the old late notice, '
    'never a newer unrelated banner',
    (tester) async {
      final l10n = AppLocalizationsEn();
      const unrelatedMessage = 'Synthetic unrelated error';
      for (final unrelated in [false, true]) {
        final reason = 'unrelated=$unrelated';
        final analytics = _MockAnalyticsService();
        final sentry = _MockSentryService();
        final audio = _MockAudioCueService();
        final completion = Completer<void>();
        var enabled = false;

        when(() => audio.playToggle()).thenAnswer((_) async {});
        when(() => audio.playError()).thenAnswer((_) async {});
        when(() => analytics.isEnabled).thenAnswer((_) => enabled);
        when(() => sentry.isEnabled).thenAnswer((_) => enabled);
        when(() => sentry.saveTelemetryChoice(true)).thenAnswer((_) {
          enabled = true;
          return (
            acknowledged: Future<void>.value(),
            completion: completion.future,
          );
        });
        when(() => sentry.saveTelemetryChoice(false)).thenAnswer((_) {
          enabled = false;
          return (
            acknowledged: Future<void>.value(),
            completion: Future<void>.value(),
          );
        });

        // Settings is a route over a home screen that shares the messenger.
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              settings.analyticsServiceProvider.overrideWithValue(analytics),
              settings.analyticsEnabledProvider.overrideWithBuild(
                (ref, notifier) => false,
              ),
              settings.sentryServiceProvider.overrideWithValue(sentry),
              settings.audioCueServiceProvider.overrideWithValue(audio),
              appVersionProvider.overrideWith((_) async => '1.0.0+1'),
              isDebugBuildProvider.overrideWithValue(false),
            ],
            child: Builder(
              builder: (context) => Scaffold(
                body: TextButton(
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => const Scaffold(
                        body: SingleChildScrollView(child: AboutSection()),
                      ),
                    ),
                  ),
                  child: const Text('Open Settings'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open Settings'));
        await tester.pumpAndSettle();

        await tester.tap(find.text(l10n.helpImproveApp));
        await settle(tester);
        completion.completeError(StateError('synthetic tidy-up failure'));
        await tester.pumpAndSettle();
        expect(
          find.text(l10n.helpImproveAppOnUnconfirmed),
          findsOneWidget,
          reason: reason,
        );

        // Close and reopen Settings; the notice stays on the shared messenger.
        tester.state<NavigatorState>(find.byType(Navigator)).pop();
        await tester.pumpAndSettle();
        expect(find.byType(AboutSection), findsNothing, reason: reason);
        expect(
          find.text(l10n.helpImproveAppOnUnconfirmed),
          findsOneWidget,
          reason: reason,
        );
        await tester.tap(find.text('Open Settings'));
        await tester.pumpAndSettle();
        expect(switchValue(tester), isTrue, reason: reason);

        if (unrelated) {
          AppFeedback.show(
            tester.element(find.byType(AboutSection)),
            message: unrelatedMessage,
            level: FeedbackLevel.error,
          );
          await tester.pumpAndSettle();
          expect(
            find.text(l10n.helpImproveAppOnUnconfirmed),
            findsNothing,
            reason: reason,
          );
          expect(find.text(unrelatedMessage), findsOneWidget, reason: reason);
        }

        await tester.tap(find.text(l10n.helpImproveApp));
        await tester.pumpAndSettle();

        verify(() => sentry.saveTelemetryChoice(false)).called(1);
        expect(switchValue(tester), isFalse, reason: reason);
        expect(
          find.text(l10n.helpImproveAppOnUnconfirmed),
          findsNothing,
          reason: reason,
        );
        expect(
          find.text(unrelatedMessage),
          unrelated ? findsOneWidget : findsNothing,
          reason: reason,
        );
        expect(tester.takeException(), isNull, reason: reason);
      }
    },
  );

  testWidgets(
    'a no from reopened Settings retires the closed tile\'s pending yes, '
    'whose late failure then reports nothing',
    (tester) async {
      final l10n = AppLocalizationsEn();
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final analytics = _MockAnalyticsService();
      final sentry = _MockSentryService();
      final audio = _MockAudioCueService();
      final completion = Completer<void>();
      var enabled = false;

      when(() => audio.playToggle()).thenAnswer((_) async {});
      when(() => audio.playError()).thenAnswer((_) async {});
      when(() => analytics.isEnabled).thenAnswer((_) => enabled);
      when(() => sentry.isEnabled).thenAnswer((_) => enabled);
      when(() => sentry.saveTelemetryChoice(true)).thenAnswer((_) {
        enabled = true;
        return (
          acknowledged: Future<void>.value(),
          completion: completion.future,
        );
      });
      when(() => sentry.saveTelemetryChoice(false)).thenAnswer((_) {
        enabled = false;
        return (
          acknowledged: Future<void>.value(),
          completion: Future<void>.value(),
        );
      });

      // Settings is a route over a home screen that shares the messenger.
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            settings.analyticsServiceProvider.overrideWithValue(analytics),
            settings.analyticsEnabledProvider.overrideWithBuild(
              (ref, notifier) => false,
            ),
            settings.sentryServiceProvider.overrideWithValue(sentry),
            settings.audioCueServiceProvider.overrideWithValue(audio),
            appVersionProvider.overrideWith((_) async => '1.0.0+1'),
            isDebugBuildProvider.overrideWithValue(false),
          ],
          child: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => const Scaffold(
                      body: SingleChildScrollView(child: AboutSection()),
                    ),
                  ),
                ),
                child: const Text('Open Settings'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open Settings'));
      await tester.pumpAndSettle();

      // Tile A's yes is acknowledged; its completion is still pending.
      await tester.tap(find.text(l10n.helpImproveApp));
      await settle(tester);
      expect(switchValue(tester), isTrue);
      expect(completion.isCompleted, isFalse);

      // Settings closes and reopens; tile B takes the next choice.
      tester.state<NavigatorState>(find.byType(Navigator)).pop();
      await tester.pumpAndSettle();
      expect(find.byType(AboutSection), findsNothing);
      await tester.tap(find.text('Open Settings'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(l10n.helpImproveApp));
      await settle(tester);
      verify(() => sentry.saveTelemetryChoice(false)).called(1);
      expect(switchValue(tester), isFalse);

      // Tile A's retired yes fails only after tile B's no took over.
      completion.completeError(StateError('synthetic tidy-up failure'));
      await tester.pumpAndSettle();

      expect(switchValue(tester), isFalse);
      expect(find.text(l10n.helpImproveAppOnUnconfirmed), findsNothing);
      expect(find.text(l10n.helpImproveAppOffIncomplete), findsNothing);
      expect(find.text(l10n.failedToSave(l10n.unknownError)), findsNothing);
      expect(
        lines.where(
          (line) =>
              line.contains(LogEvents.settingsAnalyticsPreferenceFailed.id),
        ),
        isEmpty,
      );
      expect(tester.takeException(), isNull);
    },
  );

  // Process-wide consent and SDK state spans tests, so one test drives both
  // outcomes through the real services in order.
  testWidgets(
    'with the real services a held SDK start keeps the yes, a failed one '
    'turns off with a message',
    (tester) async {
      final l10n = AppLocalizationsEn();
      final failed = l10n.failedToSave(l10n.unknownError);
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final analytics = AnalyticsService(
        emitRemotely: false,
        authBootstrap: () async => null,
      );
      await analytics.bootstrapAuth();
      expect(analytics.telemetryChoice, TelemetryChoiceState.unanswered);
      final sentry = _HeldSdk(analytics: analytics);
      final audio = _MockAudioCueService();
      when(() => audio.playToggle()).thenAnswer((_) async {});
      when(() => audio.playError()).thenAnswer((_) async {});
      await pumpTile(tester, analytics, sentry, audio);

      await tester.tap(find.text(l10n.helpImproveApp));
      await settle(tester);
      await tester.pump(
        InteractionBudgets.storage + const Duration(milliseconds: 100),
      );
      // The yes is saved and shown while its SDK start is held.
      expect(switchValue(tester), isTrue);
      expect(analytics.isEnabled, isTrue);
      expect(find.text(failed), findsNothing);
      sentry.start.complete();
      await settle(tester);
      expect(switchValue(tester), isTrue);
      expect(sentry.isActive, isTrue);
      expect(find.text(failed), findsNothing);

      await tester.tap(find.text(l10n.helpImproveApp));
      await settle(tester);
      expect(switchValue(tester), isFalse);

      // A saved yes whose SDK start then fails is withdrawn and reported.
      sentry.start = Completer<void>();
      // The decline waits for the earlier yes's tidy-up, whose platform calls
      // finish only in real time.
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 200)),
      );
      await settle(tester);
      await tester.tap(find.text(l10n.helpImproveApp));
      await settle(tester);
      expect(switchValue(tester), isTrue);
      sentry.start.completeError(StateError('synthetic SDK refusal'));
      await settle(tester);
      final prefs = await SharedPreferences.getInstance();
      expect(switchValue(tester), isFalse);
      expect(analytics.isEnabled, isFalse);
      expect(sentry.isActive, isFalse);
      expect(prefs.getBool(AnalyticsService.enabledPreferenceKey), isFalse);
      expect(find.text(failed), findsOneWidget);
      expect(
        lines.where(
          (line) =>
              line.contains(LogEvents.settingsAnalyticsPreferenceFailed.id),
        ),
        hasLength(1),
      );
      expect(tester.takeException(), isNull);
      sentry.dispose();
      analytics.dispose();
    },
  );

  group('choice ownership shared with the first-run dialog', () {
    final l10n = AppLocalizationsEn();
    late List<Completer<void>> completions;
    var enabled = false;

    /// Every choice is acknowledged at once; its full effect is held.
    Future<void> pumpOwned(WidgetTester tester) async {
      final analytics = _MockAnalyticsService();
      final sentry = _MockSentryService();
      final audio = _MockAudioCueService();
      completions = [];
      enabled = false;
      when(() => audio.playToggle()).thenAnswer((_) async {});
      when(() => audio.playError()).thenAnswer((_) async {});
      when(() => analytics.isEnabled).thenAnswer((_) => enabled);
      when(() => sentry.isEnabled).thenAnswer((_) => enabled);
      for (final value in [true, false]) {
        when(() => sentry.saveTelemetryChoice(value)).thenAnswer((_) {
          enabled = value;
          completions.add(Completer<void>());
          return (
            acknowledged: Future<void>.value(),
            completion: completions.last.future,
          );
        });
      }
      await pumpTile(tester, analytics, sentry, audio);
    }

    Future<void> toggle(WidgetTester tester) async {
      await tester.tap(find.text(l10n.helpImproveApp));
      await settle(tester);
    }

    Future<void> settleNotice(WidgetTester tester) async {
      await settle(tester);
      await tester.pump(const Duration(milliseconds: 500));
    }

    Future<TelemetryChoiceAnswer?> answerDialog(
      WidgetTester tester,
      String card,
    ) async {
      TelemetryChoiceAnswer? answer;
      unawaited(
        showTelemetryChoiceDialog(
          tester.element(find.byType(AboutSection)),
          onAnswered: (value) => answer = value,
        ),
      );
      await settle(tester);
      await tester.tap(find.text(card));
      await settleNotice(tester);
      expect(find.text(l10n.telemetryChoiceBody), findsNothing);
      return answer;
    }

    final failed = l10n.failedToSave(l10n.unknownError);

    testWidgets('yes / no / yes: only the newest choice reports its failure', (
      tester,
    ) async {
      await pumpOwned(tester);
      await toggle(tester);
      await toggle(tester);
      await toggle(tester);
      expect(completions, hasLength(3));
      expect(switchValue(tester), isTrue);

      completions[0].completeError(StateError('sdk_start'));
      completions[1].completeError(StateError('cleanup'));
      await settleNotice(tester);
      expect(find.text(failed), findsNothing);
      expect(find.text(l10n.helpImproveAppOffIncomplete), findsNothing);

      enabled = false;
      completions[2].completeError(StateError('sdk_start'));
      await settleNotice(tester);
      expect(find.text(failed), findsOneWidget);
      expect(switchValue(tester), isFalse);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a repeated identical choice retires the earlier notice', (
      tester,
    ) async {
      await pumpOwned(tester);
      await toggle(tester);
      // The yes's SDK start fails and turns reports off again.
      enabled = false;
      completions[0].completeError(StateError('sdk_start'));
      await settleNotice(tester);
      expect(find.text(failed), findsOneWidget);
      expect(switchValue(tester), isFalse);

      await toggle(tester);
      await settleNotice(tester);
      expect(find.text(failed), findsNothing);
      completions[1].complete();
      await settleNotice(tester);
      expect(find.text(failed), findsNothing);
      expect(switchValue(tester), isTrue);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a dialog choice retires an older Settings notice', (
      tester,
    ) async {
      await pumpOwned(tester);
      await toggle(tester);
      await toggle(tester);
      completions[1].completeError(StateError('cleanup'));
      await settleNotice(tester);
      expect(find.text(l10n.helpImproveAppOffIncomplete), findsOneWidget);

      await answerDialog(tester, l10n.telemetryChoiceDecline);
      expect(find.text(l10n.helpImproveAppOffIncomplete), findsNothing);
      completions[2].complete();
      await settleNotice(tester);
      expect(find.text(l10n.helpImproveAppOffIncomplete), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a Settings no supersedes a dialog yes and its late failure', (
      tester,
    ) async {
      await pumpOwned(tester);
      final answer = await answerDialog(tester, l10n.telemetryChoiceSend);
      expect(answer, isNotNull);
      expect(switchValue(tester), isTrue);

      await toggle(tester);
      final owner = ProviderScope.containerOf(
        tester.element(find.byType(AboutSection)),
      ).read(telemetryChoiceOwnerProvider);
      expect(owner.isCurrent(answer!.choice), isFalse);
      completions[0].completeError(StateError('sdk_start'));
      completions[1].complete();
      await settleNotice(tester);
      expect(find.text(failed), findsNothing);
      expect(find.text(l10n.helpImproveAppOnUnconfirmed), findsNothing);
      expect(switchValue(tester), isFalse);
      expect(tester.takeException(), isNull);
    });
  });
}
