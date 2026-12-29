// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/navigation/notification_route_admission.dart';
import 'package:unboundchat/features/onboarding/presentation/screens/onboarding_screen.dart';
import 'package:unboundchat/features/settings/data/providers/password_recovery_provider.dart';
import 'package:unboundchat/features/settings/data/providers/telemetry_choice_providers.dart';
import 'package:unboundchat/features/settings/presentation/providers/app_version_provider.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sections/about_section.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_toggle_row.dart';
import 'package:unboundchat/home_shell_telemetry_choice.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/shared/utils/app_overlays.dart';
import 'package:unboundchat/shared/widgets/open_rail/open_rail_switch.dart';

import '../../helpers/deployment_fixtures.dart';
import '../../helpers/diagnostics_sdk_test_bridge.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

/// The shared SDK double with the Settings writer held per choice.
class _HeldWriter extends SdkTestSentryService {
  _HeldWriter(AnalyticsService analytics) : super(analytics: analytics);

  final choices = <bool>[];
  final acks = <Completer<void>>[];
  final completions = <Completer<void>>[];

  @override
  ({Future<void> acknowledged, Future<void> completion}) saveTelemetryChoice(
    bool enabled,
  ) {
    choices.add(enabled);
    final ack = Completer<void>();
    acks.add(ack);
    completions.add(Completer<void>());
    // As the real writer: a yes is retired at the storage budget, while a
    // refusal has no deadline of its own.
    if (enabled) {
      final deadline = Timer(InteractionBudgets.storage, () {
        if (!ack.isCompleted) {
          ack.completeError(
            TimeoutException('held', InteractionBudgets.storage),
          );
        }
      });
      ack.future.whenComplete(deadline.cancel).ignore();
    }
    return (
      acknowledged: acks.last.future,
      completion: completions.last.future,
    );
  }
}

final _resolved = StateProvider<bool>((_) => true);
final _locked = StateProvider<bool>((_) => false);
final _recovery = StateProvider<bool>((_) => false);
final _completed = StateProvider<bool>((_) => false);

final _en = AppLocalizationsEn();

void main() {
  late AnalyticsService analytics;
  late _HeldWriter writer;
  late List<String> lines;

  Future<void> start([Map<String, Object> values = const {}]) async {
    await initTestPreferences(values: {'app_locale': 'en', ...values});
    analytics = AnalyticsService(
      emitRemotely: false,
      authBootstrap: () async => null,
    );
    await analytics.bootstrapAuth();
    writer = _HeldWriter(analytics);
    addTearDown(() {
      writer.dispose();
      analytics.dispose();
    });
  }

  setUp(() {
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
    addTearDown(() => BackendBuildProfile.debugSelectedOverride = null);
    lines = [];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
  });

  List<Override> overrides([List<Override> extra = const []]) {
    final (:overrides, :db) = createTestOverrides(onboardingCompleted: false);
    addTearDown(db.close);
    final replacements = <Override>[
      ...extra,
      analyticsServiceProvider.overrideWithValue(analytics),
      sentryServiceProvider.overrideWithValue(writer),
      isAppLockResolvedProvider.overrideWith((ref) => ref.watch(_resolved)),
      isAppLockedProvider.overrideWith((ref) => ref.watch(_locked)),
      passwordRecoveryVisibleProvider.overrideWith(
        (ref) => ref.watch(_recovery),
      ),
      onboardingCompletedProvider.overrideWith(
        (ref) async => ref.watch(_completed),
      ),
    ];
    return [
      ...overrides.where(
        (override) => !replacements.any((r) => r.origin == override.origin),
      ),
      ...replacements,
    ];
  }

  int failures() => lines
      .where(
        (line) => line.contains(LogEvents.settingsAnalyticsPreferenceFailed.id),
      )
      .length;

  Finder dialog() => find.text(_en.telemetryChoiceBody);

  Future<void> frames(WidgetTester tester) async {
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  ProviderContainer container(WidgetTester tester) =>
      ProviderScope.containerOf(tester.element(find.byType(Navigator).first));

  /// As HomeShellGate: the host wraps onboarding, then the completed shell.
  Future<void> pumpHost(
    WidgetTester tester, {
    void Function(ProviderContainer container)? before,
    Widget home = const Scaffold(body: Text('home')),
    List<Override> extra = const [],
  }) async {
    tester.view.physicalSize = const Size(360, 780);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final router = GoRouter(
      routes: [
        ShellRoute(
          builder: (context, state, child) => TelemetryChoiceHost(
            child: Consumer(
              builder: (context, ref, _) =>
                  ref.watch(onboardingCompletedProvider).asData?.value ?? false
                  ? home
                  : const OnboardingScreen(onComplete: _noop),
            ),
          ),
          routes: [
            GoRoute(
              path: '/',
              builder: (context, state) => const SizedBox.shrink(),
            ),
          ],
        ),
      ],
    );
    addTearDown(router.dispose);
    final scope = ProviderContainer(overrides: overrides(extra));
    addTearDown(scope.dispose);
    before?.call(scope);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: scope,
        child: MaterialApp.router(
          routerConfig: router,
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          theme: AppTheme.light,
        ),
      ),
    );
    await frames(tester);
  }

  void set(WidgetTester tester, StateProvider<bool> flag, bool value) =>
      container(tester).read(flag.notifier).state = value;

  /// Acknowledges the held save. The service then reads the saved answer, as
  /// after the real writer, without starting optional sending.
  Future<void> acknowledge(WidgetTester tester) async {
    await tester.runAsync(() async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(
        AnalyticsService.enabledPreferenceKey,
        writer.choices.last,
      );
      if (writer.choices.last) {
        await prefs.setBool('analytics_enabled_explicit', true);
      }
      await analytics.recheckStoredChoice();
    });
    expect(analytics.telemetryChoice, TelemetryChoiceState.answered);
    writer.acks.last.complete();
  }

  Future<void> escape(WidgetTester tester) async {
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await frames(tester);
  }

  group('admission', () {
    testWidgets('asks over Welcome without a write or enablement', (
      tester,
    ) async {
      await start();
      await pumpHost(tester);
      expect(dialog(), findsOneWidget);
      expect(find.byType(OnboardingScreen), findsOneWidget);
      expect(writer.choices, isEmpty);
      expect(analytics.isEnabled, isFalse);
      expect(container(tester).read(analyticsEnabledProvider), isFalse);
    });

    final blockers =
        <
          String,
          (void Function(ProviderContainer), void Function(WidgetTester))
        >{
          'unresolved lock': (
            (c) => c.read(_resolved.notifier).state = false,
            (t) => set(t, _resolved, true),
          ),
          'locked': (
            (c) => c.read(_locked.notifier).state = true,
            (t) => set(t, _locked, false),
          ),
          'password recovery': (
            (c) => c.read(_recovery.notifier).state = true,
            (t) => set(t, _recovery, false),
          ),
          'partition switching': (
            (c) => c
                .read(localDataPartitionAccessProvider.notifier)
                .setAccess(LocalDataPartitionAccess.switching),
            (t) => container(t)
                .read(localDataPartitionAccessProvider.notifier)
                .setAccess(LocalDataPartitionAccess.ready),
          ),
        };
    for (final MapEntry(key: name, value: (block, release))
        in blockers.entries) {
      testWidgets('waits while $name, then asks', (tester) async {
        await start();
        await pumpHost(tester, before: block);
        expect(dialog(), findsNothing);
        release(tester);
        await frames(tester);
        expect(dialog(), findsOneWidget);
      });
    }

    testWidgets('waits while onboarding shows its language step', (
      tester,
    ) async {
      await start();
      await pumpHost(
        tester,
        before: (c) => c.read(_locked.notifier).state = true,
      );
      final languageStep = container(
        tester,
      ).read(onboardingLanguageStepProvider);
      expect(languageStep.value, isFalse, reason: 'Welcome is showing');
      languageStep.value = true;
      set(tester, _locked, false);
      await frames(tester);
      expect(dialog(), findsNothing);
      languageStep.value = false;
      await frames(tester);
      expect(dialog(), findsOneWidget);
    });

    testWidgets('waits while backgrounded, then asks', (tester) async {
      await start();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await pumpHost(tester);
      expect(dialog(), findsNothing);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await frames(tester);
      expect(dialog(), findsOneWidget);
    });

    testWidgets('never opens over another root route', (tester) async {
      await start();
      await pumpHost(
        tester,
        before: (c) => c.read(_locked.notifier).state = true,
      );
      unawaited(
        showAppDialog<void>(
          context: tester.element(find.byType(OnboardingScreen)),
          builder: (_) => const Text('other'),
        ),
      );
      await frames(tester);
      set(tester, _locked, false);
      await frames(tester);
      expect(dialog(), findsNothing);
      await tester.tapAt(const Offset(4, 4));
      await frames(tester);
      expect(find.text('other'), findsNothing);
      expect(dialog(), findsOneWidget);
    });

    testWidgets('on the shell it waits for notification routing', (
      tester,
    ) async {
      await start();
      await pumpHost(
        tester,
        before: (c) {
          c.read(_completed.notifier).state = true;
          c.read(notificationRouteAdmissionProvider).beginStartup();
        },
      );
      expect(find.text('home'), findsOneWidget);
      expect(dialog(), findsNothing);
      container(
        tester,
      ).read(notificationRouteAdmissionProvider).completeStartup();
      await frames(tester);
      expect(dialog(), findsOneWidget);
    });

    testWidgets('an old saved yes asks once and starts off', (tester) async {
      await start({AnalyticsService.enabledPreferenceKey: true});
      expect(analytics.isEnabled, isFalse);
      await pumpHost(tester);
      expect(dialog(), findsOneWidget);
      await tester.tap(find.text(_en.telemetryChoiceDecline));
      await frames(tester);
      await acknowledge(tester);
      writer.completions.last.complete();
      await frames(tester);
      expect(dialog(), findsNothing);
    });

    testWidgets('a saved refusal never asks', (tester) async {
      await start({AnalyticsService.enabledPreferenceKey: false});
      expect(analytics.telemetryChoice, TelemetryChoiceState.answered);
      await pumpHost(tester);
      expect(dialog(), findsNothing);
    });

    testWidgets('an unreadable choice never asks', (tester) async {
      await start({AnalyticsService.enabledPreferenceKey: 'yes'});
      expect(analytics.telemetryChoice, TelemetryChoiceState.unreadable);
      await pumpHost(tester);
      expect(dialog(), findsNothing);
    });
  });

  for (final saved in [false, true]) {
    testWidgets('a build without a backend asks nothing; its Settings row says '
        'so and only withdraws: saved=$saved', (tester) async {
      BackendBuildProfile.debugSelectedOverride =
          BackendBuildProfile.unconfigured;
      await start();
      if (saved) await tester.runAsync(() => analytics.setEnabled(true));
      await pumpHost(
        tester,
        before: (c) => c.read(_completed.notifier).state = true,
        home: const Scaffold(
          body: SingleChildScrollView(child: AboutSection()),
        ),
        extra: [
          appVersionProvider.overrideWith((_) async => '1.0.0+1'),
          isDebugBuildProvider.overrideWithValue(false),
        ],
      );
      expect(dialog(), findsNothing);
      final row = find.ancestor(
        of: find.text(_en.helpImproveApp),
        matching: find.byType(SettingsToggleRow),
      );
      SettingsToggleRow toggle() => tester.widget<SettingsToggleRow>(row);
      expect(toggle().subtitle, _en.notConfigured);
      expect(toggle().value, saved);
      if (saved) {
        await tester.tap(row);
        await frames(tester);
        expect(writer.choices, [false]);
        await tester.runAsync(() => analytics.setEnabled(false));
        writer.acks.last.complete();
        writer.completions.last.complete();
        await frames(tester);
      }
      final choices = [...writer.choices];
      expect(toggle().value, isFalse);
      await tester.tap(row);
      await frames(tester);
      expect(writer.choices, [...choices, false], reason: 'never a yes');
      expect(toggle().value, isFalse);
      writer.acks.last.complete();
      writer.completions.last.complete();
      await frames(tester);
    });
  }

  group('dismissal', () {
    testWidgets(
      'Escape and an outside tap close without a write; not asked again in '
      'this process, even on the shell; a fresh process asks again',
      (tester) async {
        await start();
        await pumpHost(tester);
        await escape(tester);
        expect(dialog(), findsNothing);
        expect(
          container(tester).read(telemetryChoiceDismissedProvider),
          isTrue,
        );
        expect(writer.choices, isEmpty);
        expect(analytics.isEnabled, isFalse);

        set(tester, _completed, true);
        await frames(tester);
        expect(find.text('home'), findsOneWidget);
        expect(dialog(), findsNothing);

        await pumpHost(tester);
        expect(dialog(), findsOneWidget);
        await tester.tapAt(const Offset(4, 4));
        await frames(tester);
        expect(dialog(), findsNothing);
        expect(
          container(tester).read(telemetryChoiceDismissedProvider),
          isTrue,
        );
        expect(writer.choices, isEmpty);
      },
    );
  });

  group('password recovery', () {
    testWidgets(
      'removes only its own route under a covering one, undismissed, and '
      'asks again afterwards',
      (tester) async {
        await start();
        await pumpHost(tester);
        expect(dialog(), findsOneWidget);
        final result = showAppDialog<String>(
          context: tester.element(find.byType(OnboardingScreen)),
          builder: (context) => TextButton(
            onPressed: () => Navigator.of(context).pop('kept'),
            child: const Text('cover'),
          ),
        );
        await frames(tester);
        set(tester, _recovery, true);
        await frames(tester);
        expect(dialog(), findsNothing);
        expect(find.text('cover'), findsOneWidget);
        expect(
          container(tester).read(telemetryChoiceDismissedProvider),
          isFalse,
        );
        expect(writer.choices, isEmpty);

        await tester.tap(find.text('cover'));
        await frames(tester);
        expect(await result, 'kept');
        set(tester, _recovery, false);
        await frames(tester);
        expect(dialog(), findsOneWidget);
      },
    );

    testWidgets('a forced close while saving does not reopen until the save is '
        'decided; a late failure re-admits it, a late success does not', (
      tester,
    ) async {
      await start();
      await pumpHost(tester);
      await tester.tap(find.text(_en.telemetryChoiceSend));
      await frames(tester);
      set(tester, _recovery, true);
      await frames(tester);
      expect(dialog(), findsNothing);
      set(tester, _recovery, false);
      await frames(tester);
      expect(dialog(), findsNothing, reason: 'the save can still win');

      // The first save runs out of budget unacknowledged: asked again.
      await tester.pump(InteractionBudgets.storage);
      await frames(tester);
      final timeoutEvent = LogEvents.settingsAnalyticsPreferenceFailed.id
          .replaceAll('.', '_');
      expect(lines.where((line) => line.contains(timeoutEvent)), hasLength(1));
      expect(analytics.isEnabled, isFalse);
      expect(dialog(), findsOneWidget);
      expect(find.text(_en.telemetryChoiceSaveFailed), findsNothing);

      await tester.tap(find.text(_en.telemetryChoiceDecline));
      await frames(tester);
      set(tester, _recovery, true);
      await frames(tester);
      set(tester, _recovery, false);
      await frames(tester);
      // A late acknowledgement after the forced close is an answer.
      await acknowledge(tester);
      writer.completions.last.complete();
      await frames(tester);
      expect(dialog(), findsNothing);
      expect(container(tester).read(telemetryChoiceDismissedProvider), isFalse);
      expect(find.byType(MaterialBanner), findsNothing);
      expect(tester.takeException(), isNull);
    });

    /// Taps [card], then lets password recovery force the dialog closed.
    Future<void> forceCloseWhileSaving(WidgetTester tester, String card) async {
      await tester.tap(find.text(card));
      await frames(tester);
      set(tester, _recovery, true);
      await frames(tester);
      expect(dialog(), findsNothing);
      set(tester, _recovery, false);
      await frames(tester);
    }

    testWidgets('a forced-closed refusal is not asked again past the budget, '
        'while it can still win', (tester) async {
      await start();
      await pumpHost(tester);
      await forceCloseWhileSaving(tester, _en.telemetryChoiceDecline);
      await tester.pump(InteractionBudgets.storage);
      await frames(tester);
      expect(dialog(), findsNothing, reason: 'the refusal can still win');

      await acknowledge(tester);
      await frames(tester);
      expect(dialog(), findsNothing);
      expect(writer.choices, [false]);
      expect(container(tester).read(telemetryChoiceDismissedProvider), isFalse);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a forced close under a covering route keeps the cover; a late '
        'acknowledgement whose effect fails shows one notice once the cover '
        'is gone', (tester) async {
      await start();
      await pumpHost(tester);
      await tester.tap(find.text(_en.telemetryChoiceDecline));
      await frames(tester);
      final result = showAppDialog<String>(
        context: tester.element(find.byType(OnboardingScreen)),
        builder: (context) => TextButton(
          onPressed: () => Navigator.of(context).pop('kept'),
          child: const Text('cover'),
        ),
      );
      await frames(tester);
      set(tester, _recovery, true);
      await frames(tester);
      expect(dialog(), findsNothing);
      expect(find.text('cover'), findsOneWidget);
      set(tester, _recovery, false);
      await frames(tester);

      await acknowledge(tester);
      await frames(tester);
      writer.completions.last.completeError(StateError('cleanup'));
      await frames(tester);
      expect(find.text(_en.helpImproveAppOffIncomplete), findsNothing);
      expect(find.byType(MaterialBanner), findsNothing);
      expect(failures(), 1);
      expect(dialog(), findsNothing);

      await tester.tap(find.text('cover'));
      await frames(tester);
      expect(await result, 'kept');
      expect(dialog(), findsNothing);
      expect(find.text(_en.helpImproveAppOffIncomplete), findsOneWidget);
      expect(failures(), 1);
      expect(tester.takeException(), isNull);
    });

    testWidgets('an older forced-close acknowledgement after a newer choice '
        'shows nothing', (tester) async {
      await start();
      await pumpHost(tester);
      await forceCloseWhileSaving(tester, _en.telemetryChoiceDecline);
      // A newer Settings choice claims ownership at its tap.
      container(tester).read(telemetryChoiceOwnerProvider).claim();
      await acknowledge(tester);
      await frames(tester);
      writer.completions.last.completeError(StateError('cleanup'));
      await frames(tester);
      expect(find.byType(MaterialBanner), findsNothing);
      expect(find.text(_en.helpImproveAppOffIncomplete), findsNothing);
      expect(failures(), 1, reason: 'the dialog keeps its single diagnostic');
      expect(dialog(), findsNothing);
    });

    int timeouts() => lines
        .where(
          (line) => line.contains(
            LogEvents.settingsAnalyticsPreferenceFailed.id.replaceAll('.', '_'),
          ),
        )
        .length;

    /// A forced-closed refusal whose save is confirmed [at] after its tap:
    /// the forced close itself takes 1.8 s.
    Future<void> confirmRefusalAt(WidgetTester tester, Duration at) async {
      await start();
      await pumpHost(tester);
      await forceCloseWhileSaving(tester, _en.telemetryChoiceDecline);
      await tester.pump(at - const Duration(milliseconds: 1800));
      await frames(tester);
      expect(dialog(), findsNothing, reason: 'the refusal can still win');
    }

    for (final (at, timedOut) in [
      (const Duration(milliseconds: 1800), 0),
      (const Duration(milliseconds: 8400), 1),
    ]) {
      testWidgets('a forced-closed refusal confirmed at ${at.inMilliseconds} '
          'ms whose cleanup fails is logged and warned about once', (
        tester,
      ) async {
        await confirmRefusalAt(tester, at);
        await acknowledge(tester);
        writer.completions.last.completeError(StateError('cleanup'));
        await frames(tester);
        await frames(tester);
        expect(writer.choices, [false]);
        expect(analytics.isEnabled, isFalse);
        expect(writer.isEnabled, isFalse);
        expect(container(tester).read(analyticsEnabledProvider), isFalse);
        expect(dialog(), findsNothing);
        expect(timeouts(), timedOut);
        expect(failures(), 1);
        expect(find.text(_en.helpImproveAppOffIncomplete), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('a refusal confirmed after the budget whose cleanup is slow '
        'but healthy warns of nothing', (tester) async {
      await confirmRefusalAt(tester, const Duration(milliseconds: 8400));
      await acknowledge(tester);
      await tester.pump(const Duration(seconds: 10));
      writer.completions.last.complete();
      await frames(tester);
      expect(find.byType(MaterialBanner), findsNothing);
      expect(failures(), 0);
      expect(timeouts(), 1);
      expect(dialog(), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a refusal confirmed after the budget and replaced by a newer '
        'choice warns of nothing', (tester) async {
      await confirmRefusalAt(tester, const Duration(milliseconds: 8400));
      container(tester).read(telemetryChoiceOwnerProvider).claim();
      await acknowledge(tester);
      writer.completions.last.completeError(StateError('cleanup'));
      await frames(tester);
      expect(find.byType(MaterialBanner), findsNothing);
      expect(find.text(_en.helpImproveAppOffIncomplete), findsNothing);
      expect(failures(), 1, reason: 'the dialog keeps its single diagnostic');
      expect(dialog(), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a forced-closed refusal that fails before it is confirmed '
        'warns of nothing and asks again', (tester) async {
      await confirmRefusalAt(tester, const Duration(milliseconds: 8400));
      writer.acks.last.completeError(StateError('write'));
      writer.completions.last.completeError(StateError('write'));
      await frames(tester);
      await frames(tester);
      expect(find.byType(MaterialBanner), findsNothing);
      expect(failures(), 0);
      expect(timeouts(), 1);
      expect(dialog(), findsOneWidget);
      expect(find.text(_en.telemetryChoiceSaveFailed), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('late failure after the dialog closed', () {
    Future<void> answer(WidgetTester tester, String card) async {
      await tester.tap(find.text(card));
      await frames(tester);
      await acknowledge(tester);
      await frames(tester);
      expect(dialog(), findsNothing);
    }

    testWidgets('a refusal shows the Settings warning once, on the host', (
      tester,
    ) async {
      await start();
      await pumpHost(tester);
      await tester.tap(find.text(_en.telemetryChoiceDecline));
      await frames(tester);
      await acknowledge(tester);
      // A fast failure while the closing transition runs: nothing shows
      // until the dialog is gone. Steps are shorter than the transition.
      writer.completions.last.completeError(StateError('cleanup'));
      var closingFrames = 0;
      for (var i = 0; i < 40 && dialog().evaluate().isNotEmpty; i++) {
        expect(find.text(_en.helpImproveAppOffIncomplete), findsNothing);
        await tester.pump(const Duration(milliseconds: 8));
        closingFrames++;
      }
      expect(closingFrames, greaterThan(1), reason: 'the transition ran');
      await frames(tester);
      expect(dialog(), findsNothing);
      expect(find.text(_en.helpImproveAppOffIncomplete), findsOneWidget);
      expect(
        find.ancestor(
          of: find.text(_en.helpImproveAppOffIncomplete),
          matching: find.byWidgetPredicate(
            (widget) =>
                widget is Semantics && widget.properties.liveRegion == true,
          ),
        ),
        findsWidgets,
      );
      expect(failures(), 1);
      expect(find.text(_en.telemetryChoiceSaveFailed), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a yes left off waits for unlock and says it failed', (
      tester,
    ) async {
      await start();
      await pumpHost(tester);
      await answer(tester, _en.telemetryChoiceSend);
      set(tester, _locked, true);
      writer.completions.last.completeError(StateError('sdk_start'));
      await frames(tester);
      expect(find.byType(MaterialBanner), findsNothing);
      set(tester, _locked, false);
      await frames(tester);
      expect(analytics.isEnabled, isFalse);
      expect(find.text(_en.failedToSave(_en.unknownError)), findsOneWidget);
      expect(find.text(_en.helpImproveAppOnUnconfirmed), findsNothing);
      expect(failures(), 1);
      expect(dialog(), findsNothing);
    });

    testWidgets('a later Settings choice retires the stale failure', (
      tester,
    ) async {
      await start();
      await pumpHost(tester);
      await answer(tester, _en.telemetryChoiceDecline);
      set(tester, _locked, true);
      writer.completions.last.completeError(StateError('cleanup'));
      await frames(tester);
      // As the Settings tile does at the start of its tap.
      container(tester).read(telemetryChoiceOwnerProvider).claim();
      set(tester, _locked, false);
      await frames(tester);
      expect(find.byType(MaterialBanner), findsNothing);
      expect(failures(), 1);
    });

    testWidgets('a later tap on the real Settings tile supersedes a dialog '
        'yes and its late failure', (tester) async {
      await start();
      // The real cue service is never initialized here, so it plays nothing.
      await pumpHost(
        tester,
        before: (c) => c.read(_completed.notifier).state = true,
        home: const Scaffold(
          body: SingleChildScrollView(child: AboutSection()),
        ),
        extra: [
          appVersionProvider.overrideWith((_) async => '1.0.0+1'),
          isDebugBuildProvider.overrideWithValue(false),
        ],
      );
      bool switchValue() =>
          tester.widget<OpenRailSwitch>(find.byType(OpenRailSwitch)).value;

      /// Saves the held choice locally through the real consent writer, which
      /// a later restrictive read cannot turn on, then acknowledges it.
      Future<void> confirm() async {
        await tester.runAsync(() => analytics.setEnabled(writer.choices.last));
        expect(analytics.telemetryChoice, TelemetryChoiceState.answered);
        expect(analytics.isEnabled, writer.choices.last);
        writer.acks.last.complete();
        await frames(tester);
      }

      await tester.tap(find.text(_en.telemetryChoiceSend));
      await frames(tester);
      await confirm();
      expect(dialog(), findsNothing);
      expect(switchValue(), isTrue, reason: 'the tap below must be a no');

      await tester.tap(find.text(_en.helpImproveApp));
      await frames(tester);
      await confirm();
      expect(writer.choices, hasLength(2));
      expect(writer.choices, [true, false]);

      writer.completions.first.completeError(StateError('sdk_start'));
      writer.completions.last.complete();
      await frames(tester);
      expect(find.byType(MaterialBanner), findsNothing);
      expect(find.text(_en.failedToSave(_en.unknownError)), findsNothing);
      expect(find.text(_en.helpImproveAppOnUnconfirmed), findsNothing);
      expect(find.text(_en.helpImproveAppOffIncomplete), findsNothing);
      expect(dialog(), findsNothing);
      final saved = await tester.runAsync(
        () async => (await SharedPreferences.getInstance()).getBool(
          AnalyticsService.enabledPreferenceKey,
        ),
      );
      expect(saved, isFalse);
      expect(analytics.isEnabled, isFalse);
      expect(writer.isEnabled, isFalse);
      expect(container(tester).read(analyticsEnabledProvider), isFalse);
      expect(switchValue(), isFalse);
      expect(failures(), 1, reason: 'the dialog yes keeps its one diagnostic');
      expect(tester.takeException(), isNull);
    });

    testWidgets('a new choice dismisses the shown notice', (tester) async {
      await start();
      await pumpHost(tester);
      await answer(tester, _en.telemetryChoiceDecline);
      writer.completions.last.completeError(StateError('cleanup'));
      await frames(tester);
      expect(find.text(_en.helpImproveAppOffIncomplete), findsOneWidget);
      container(tester).read(telemetryChoiceOwnerProvider).claim();
      await frames(tester);
      expect(find.text(_en.helpImproveAppOffIncomplete), findsNothing);
    });

    testWidgets('a slow healthy completion shows nothing', (tester) async {
      await start();
      await pumpHost(tester);
      await answer(tester, _en.telemetryChoiceSend);
      await tester.pump(const Duration(seconds: 10));
      writer.completions.last.complete();
      await frames(tester);
      expect(find.byType(MaterialBanner), findsNothing);
      expect(failures(), 0);
      expect(dialog(), findsNothing);
    });

    testWidgets('a refusal confirmed after its callout closes the dialog; its '
        'failed cleanup then warns once', (tester) async {
      await start();
      await pumpHost(tester);
      await tester.tap(find.text(_en.telemetryChoiceDecline));
      await frames(tester);
      await tester.pump(InteractionBudgets.storage);
      await frames(tester);
      expect(dialog(), findsOneWidget);
      expect(find.text(_en.telemetryChoiceSaveFailed), findsOneWidget);
      expect(failures(), 0, reason: 'the guard logs only the timeout');

      await acknowledge(tester);
      await frames(tester);
      expect(dialog(), findsNothing, reason: 'acknowledged, as in time');
      expect(find.text(_en.telemetryChoiceSaveFailed), findsNothing);
      expect(find.byType(MaterialBanner), findsNothing);
      writer.completions.last.completeError(StateError('cleanup'));
      await frames(tester);
      expect(find.text(_en.helpImproveAppOffIncomplete), findsOneWidget);
      expect(failures(), 1);
      expect(writer.choices, [false]);
      expect(analytics.isEnabled, isFalse);
      expect(dialog(), findsNothing);
      expect(container(tester).read(telemetryChoiceDismissedProvider), isFalse);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a failure after the host is gone is logged, not shown', (
      tester,
    ) async {
      await start();
      await pumpHost(tester);
      await answer(tester, _en.telemetryChoiceDecline);
      await tester.pumpWidget(const SizedBox.shrink());
      writer.completions.last.completeError(StateError('cleanup'));
      await tester.pump();
      expect(failures(), 1);
      expect(tester.takeException(), isNull);
    });
  });
}

void _noop() {}
