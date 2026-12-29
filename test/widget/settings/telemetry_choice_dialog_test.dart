// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/onboarding/presentation/screens/onboarding_screen.dart';
import 'package:unboundchat/features/settings/data/providers/settings_service_providers.dart'
    as settings;
import 'package:unboundchat/features/settings/presentation/widgets/telemetry_choice_dialog.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/l10n/app_localizations_ru.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/shared/utils/app_overlays.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/option_card.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/diagnostics_sdk_test_bridge.dart';
import '../../helpers/open_rail_golden_harness.dart';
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
    acks.add(Completer<void>());
    completions.add(Completer<void>());
    return (
      acknowledged: acks.last.future,
      completion: completions.last.future,
    );
  }
}

final _en = AppLocalizationsEn();

void main() {
  setUpAll(loadDesignGoldenFonts);

  late AnalyticsService analytics;
  late _HeldWriter writer;
  late List<TelemetryChoiceAnswer> answers;
  late List<String> lines;

  setUp(() async {
    await initTestPreferences(values: {'app_locale': 'en'});
    analytics = AnalyticsService(
      emitRemotely: false,
      authBootstrap: () async => null,
    );
    writer = _HeldWriter(analytics);
    answers = [];
    lines = [];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    addTearDown(() {
      writer.dispose();
      analytics.dispose();
    });
  });

  List<Override> overrides({
    AnalyticsService? analyticsService,
    SentryService? sentry,
  }) {
    final (:overrides, :db) = createTestOverrides(onboardingCompleted: false);
    addTearDown(db.close);
    return [
      ...overrides,
      settings.analyticsServiceProvider.overrideWithValue(
        analyticsService ?? analytics,
      ),
      settings.sentryServiceProvider.overrideWithValue(sentry ?? writer),
    ];
  }

  int failures() => lines
      .where(
        (line) => line.contains(LogEvents.settingsAnalyticsPreferenceFailed.id),
      )
      .length;

  Finder card(String title) =>
      find.ancestor(of: find.text(title), matching: find.byType(OptionCard));
  OptionCard cardOf(WidgetTester tester, String title) =>
      tester.widget<OptionCard>(card(title));
  Finder dialog() => find.text(_en.telemetryChoiceBody);
  bool enabledState(WidgetTester tester) => ProviderScope.containerOf(
    tester.element(find.byType(OnboardingScreen)),
  ).read(settings.analyticsEnabledProvider);

  Future<void> frames(WidgetTester tester) async {
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  /// As HomeShellGate on first launch: the shell serves onboarding while it
  /// withholds the routed workspace child.
  Future<void> pumpRouter(
    WidgetTester tester, {
    Size size = const Size(360, 780),
    double textScale = 1,
    List<Override>? providerOverrides,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final router = GoRouter(
      routes: [
        ShellRoute(
          builder: (context, state, child) =>
              const OnboardingScreen(onComplete: _noop),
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
    await tester.pumpWidget(
      ProviderScope(
        overrides: providerOverrides ?? overrides(),
        child: MaterialApp.router(
          routerConfig: router,
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          theme: AppTheme.light,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: TextScaler.linear(textScale)),
            child: child!,
          ),
        ),
      ),
    );
    await frames(tester);
  }

  /// Opens the dialog as its host will; true once its route is gone.
  Future<bool Function()> open(WidgetTester tester) async {
    var closed = false;
    unawaited(
      showTelemetryChoiceDialog(
        tester.element(find.byType(OnboardingScreen)),
        onAnswered: answers.add,
      ).then((_) => closed = true),
    );
    await frames(tester);
    return () => closed;
  }

  Future<void> outsideTap(WidgetTester tester) async {
    await tester.tapAt(const Offset(4, 4));
    await frames(tester);
  }

  group('in the startup router over Welcome', () {
    testWidgets('opens neutral, named, ordered and without a write', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      await pumpRouter(tester);
      await open(tester);

      expect(find.text(_en.helpImproveApp), findsOneWidget);
      expect(find.text(_en.telemetryChoiceContents), findsOneWidget);
      expect(find.text(_en.telemetryChoiceSettingsHint), findsOneWidget);
      expect(find.text(_en.telemetryChoiceSaveFailed), findsNothing);
      expect(writer.choices, isEmpty);
      expect(analytics.isEnabled, isFalse);
      // No card is preselected, busy or focused.
      for (final title in [
        _en.telemetryChoiceSend,
        _en.telemetryChoiceDecline,
      ]) {
        final option = cardOf(tester, title);
        expect(option.selected, isFalse);
        expect(option.busy, isFalse);
        expect(option.description, isNull);
        expect(option.onTap, isNotNull);
      }
      expect(
        FocusManager.instance.primaryFocus?.context
            ?.findAncestorWidgetOfExactType<OptionCard>(),
        isNull,
      );
      expect(find.bySemanticsLabel(_en.helpImproveApp).evaluate(), isNotEmpty);
      expect(
        tester.getSemantics(
          find.byWidgetPredicate(
            (widget) =>
                widget is Semantics && widget.properties.namesRoute == true,
          ),
        ),
        isSemantics(
          label: _en.helpImproveApp,
          namesRoute: true,
          scopesRoute: true,
        ),
      );
      expect(
        tester.getSemantics(card(_en.telemetryChoiceSend)),
        isSemantics(
          label: '${_en.telemetryChoiceSend}. ',
          isButton: true,
          isEnabled: true,
        ),
      );
      // Reading order: title, body, contents, Send, Don't send, hint.
      final tops = [
        find.text(_en.helpImproveApp),
        find.text(_en.telemetryChoiceBody),
        find.text(_en.telemetryChoiceContents),
        card(_en.telemetryChoiceSend),
        card(_en.telemetryChoiceDecline),
        find.text(_en.telemetryChoiceSettingsHint),
      ].map((finder) => tester.getTopLeft(finder).dy).toList();
      expect(tops, orderedEquals([...tops]..sort()));
      expect(
        tester.getSize(card(_en.telemetryChoiceSend)),
        tester.getSize(card(_en.telemetryChoiceDecline)),
      );
      expect(tester.takeException(), isNull);
      semantics.dispose();
    });

    testWidgets('system Back, Escape and an outside tap dismiss unanswered', (
      tester,
    ) async {
      await pumpRouter(tester);
      for (final dismiss in <Future<void> Function()>[
        () async {
          await tester.binding.handlePopRoute();
          await frames(tester);
        },
        () async {
          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
          await frames(tester);
        },
        () => outsideTap(tester),
      ]) {
        final closed = await open(tester);
        await dismiss();
        expect(dialog(), findsNothing);
        expect(closed(), isTrue);
        // Onboarding stayed on Welcome; the dismissal was never its own.
        expect(find.text('Continue'), findsOneWidget);
      }
      expect(writer.choices, isEmpty);
      expect(answers, isEmpty);
      expect(analytics.isEnabled, isFalse);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'while saving Back, Escape and outside taps keep it open, busy and '
      'equal',
      (tester) async {
        final semantics = tester.ensureSemantics();
        await pumpRouter(tester);
        final closed = await open(tester);
        final before = tester.getRect(card(_en.telemetryChoiceSend));
        await tester.tap(find.text(_en.telemetryChoiceSend));
        await frames(tester);

        expect(writer.choices, [true]);
        expect(cardOf(tester, _en.telemetryChoiceSend).busy, isTrue);
        expect(cardOf(tester, _en.telemetryChoiceDecline).onTap, isNull);
        expect(
          tester.getSemantics(card(_en.telemetryChoiceSend)),
          isSemantics(value: _en.loading),
        );
        expect(
          tester.getSemantics(card(_en.telemetryChoiceDecline)),
          isSemantics(isEnabled: false, value: ''),
        );
        // The indicator keeps the chevron's footprint.
        expect(tester.getRect(card(_en.telemetryChoiceSend)), before);

        await tester.binding.handlePopRoute();
        await frames(tester);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await frames(tester);
        await outsideTap(tester);
        expect(dialog(), findsOneWidget);
        expect(closed(), isFalse);

        writer.acks.single.complete();
        await frames(tester);
        expect(dialog(), findsNothing);
        expect(closed(), isTrue);
        expect(answers.single.granted, isTrue);
        writer.completions.single.complete();
        expect(await answers.single.effect, isNull);
        expect(failures(), 0);
        expect(tester.takeException(), isNull);
        semantics.dispose();
      },
    );

    testWidgets('a route on top owns Back, Escape and outside taps', (
      tester,
    ) async {
      await pumpRouter(tester);
      final closed = await open(tester);
      Future<void> cover({bool ownsBack = true}) async {
        unawaited(
          showAppDialog<void>(
            context: tester.element(dialog()),
            builder: (context) => ownsBack
                ? BackButtonListener(
                    onBackButtonPressed: () => Navigator.of(context).maybePop(),
                    child: const Text('Cover'),
                  )
                : const Text('Cover'),
          ),
        );
        await frames(tester);
        expect(find.text('Cover'), findsOneWidget);
      }

      for (final dismiss in <Future<void> Function()>[
        () => tester.binding.handlePopRoute(),
        () => tester.sendKeyEvent(LogicalKeyboardKey.escape),
        () => tester.tapAt(const Offset(4, 4)),
      ]) {
        await cover();
        await dismiss();
        await frames(tester);
        expect(find.text('Cover'), findsNothing);
        expect(dialog(), findsOneWidget);
        expect(closed(), isFalse);
      }

      // An ordinary app dialog on top registers no Back handler. Back then
      // stays with this route: it pops neither modal and never reaches
      // onboarding or the router beneath.
      await cover(ownsBack: false);
      await tester.binding.handlePopRoute();
      await frames(tester);
      expect(tester.takeException(), isNull);
      expect(find.text('Cover'), findsOneWidget);
      expect(dialog(), findsOneWidget);
      expect(closed(), isFalse);
      expect(find.text('Continue'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await frames(tester);
      expect(find.text('Cover'), findsNothing);
      expect(dialog(), findsOneWidget);

      // An answer acknowledged under the cover closes only this dialog.
      await tester.tap(find.text(_en.telemetryChoiceDecline));
      await frames(tester);
      await cover();
      writer.acks.single.complete();
      writer.completions.single.complete();
      await frames(tester);
      expect(find.text('Cover'), findsOneWidget);
      expect(dialog(), findsNothing);
      expect(closed(), isTrue);
      expect(answers.single.granted, isFalse);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'a failed Send keeps it open and off, focuses Send, and a retry and a '
      'later refusal use the same writer',
      (tester) async {
        final semantics = tester.ensureSemantics();
        await pumpRouter(tester);
        final closed = await open(tester);
        await tester.tap(find.text(_en.telemetryChoiceSend));
        await frames(tester);
        // An unacknowledged yes fails both of its futures.
        writer.acks[0].completeError(StateError('preference_write_failed'));
        writer.completions[0].completeError(
          StateError('preference_write_failed'),
        );
        await frames(tester);

        expect(dialog(), findsOneWidget);
        expect(find.text(_en.telemetryChoiceSaveFailed), findsOneWidget);
        expect(
          tester.getSemantics(find.text(_en.telemetryChoiceSaveFailed)),
          isSemantics(isLiveRegion: true),
        );
        expect(cardOf(tester, _en.telemetryChoiceSend).busy, isFalse);
        expect(cardOf(tester, _en.telemetryChoiceSend).onTap, isNotNull);
        expect(cardOf(tester, _en.telemetryChoiceDecline).onTap, isNotNull);
        expect(
          FocusManager.instance.primaryFocus?.context
              ?.findAncestorWidgetOfExactType<OptionCard>()
              ?.title,
          _en.telemetryChoiceSend,
        );
        expect(analytics.isEnabled, isFalse);
        expect(enabledState(tester), isFalse);
        expect(answers, isEmpty);
        expect(failures(), 1);

        // Retry: the callout clears while the next attempt runs.
        await tester.tap(find.text(_en.telemetryChoiceSend));
        await frames(tester);
        expect(find.text(_en.telemetryChoiceSaveFailed), findsNothing);
        await tester.pump(
          InteractionBudgets.storage + const Duration(milliseconds: 100),
        );
        await frames(tester);
        expect(find.text(_en.telemetryChoiceSaveFailed), findsOneWidget);
        expect(analytics.isEnabled, isFalse);
        expect(enabledState(tester), isFalse);
        // The retired yes may still fail after the warning, unreported again.
        writer.acks[1].completeError(StateError('late'));
        writer.completions[1].completeError(StateError('late'));
        await frames(tester);

        // A subsequent refusal is acknowledged and handed to the host.
        await tester.tap(find.text(_en.telemetryChoiceDecline));
        expect(enabledState(tester), isFalse);
        await frames(tester);
        writer.acks[2].complete();
        await frames(tester);
        expect(writer.choices, [true, true, false]);
        expect(dialog(), findsNothing);
        expect(closed(), isTrue);
        expect(answers.single.granted, isFalse);
        writer.completions[2].complete();
        expect(await answers.single.effect, isNull);
        expect(analytics.isEnabled, isFalse);
        expect(failures(), 1);
        expect(tester.takeException(), isNull);
        semantics.dispose();
      },
    );

    testWidgets('a failed refusal returns focus to Don\'t send by keyboard', (
      tester,
    ) async {
      await pumpRouter(tester);
      await open(tester);
      // Both equal choices are reachable in order with the keyboard.
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(
        FocusManager.instance.primaryFocus?.context
            ?.findAncestorWidgetOfExactType<OptionCard>()
            ?.title,
        _en.telemetryChoiceSend,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(
        FocusManager.instance.primaryFocus?.context
            ?.findAncestorWidgetOfExactType<OptionCard>()
            ?.title,
        _en.telemetryChoiceDecline,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await frames(tester);
      expect(writer.choices, [false]);
      writer.acks.single.completeError(StateError('preference_write_failed'));
      writer.completions.single.completeError(
        StateError('preference_write_failed'),
      );
      await frames(tester);

      expect(find.text(_en.telemetryChoiceSaveFailed), findsOneWidget);
      expect(
        FocusManager.instance.primaryFocus?.context
            ?.findAncestorWidgetOfExactType<OptionCard>()
            ?.title,
        _en.telemetryChoiceDecline,
      );
      expect(enabledState(tester), isFalse);
      expect(answers, isEmpty);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'with the real writer a timed-out yes saved late never enables, and a '
      'later refusal is acknowledged',
      (tester) async {
        final gate = Completer<void>();
        var hold = false;
        final held = AnalyticsService(
          emitRemotely: false,
          authBootstrap: () async => null,
          preferencesLoader: () async {
            // Holds the yes's write in the store past the storage budget.
            if (hold) await gate.future;
            return SharedPreferences.getInstance();
          },
        );
        final real = SdkTestSentryService(analytics: held);
        addTearDown(() {
          real.dispose();
          held.dispose();
        });
        await pumpRouter(
          tester,
          providerOverrides: overrides(analyticsService: held, sentry: real),
        );
        final closed = await open(tester);
        final timeoutEvent = LogEvents.settingsAnalyticsPreferenceFailed.id
            .replaceAll('.', '_');

        hold = true;
        await tester.tap(find.text(_en.telemetryChoiceSend));
        await frames(tester);
        await tester.pump(
          InteractionBudgets.storage + const Duration(milliseconds: 100),
        );
        await frames(tester);
        expect(find.text(_en.telemetryChoiceSaveFailed), findsOneWidget);
        expect(held.isEnabled, isFalse);
        expect(enabledState(tester), isFalse);
        expect(
          lines.where((line) => line.contains(timeoutEvent)),
          hasLength(1),
          reason: lines.join('\n'),
        );

        // The held yes reaches the store late; it is retired and enables
        // nothing.
        hold = false;
        gate.complete();
        await frames(tester);
        expect(held.isEnabled, isFalse);
        expect(real.isEnabled, isFalse);
        expect(enabledState(tester), isFalse);
        expect(answers, isEmpty);

        await tester.tap(find.text(_en.telemetryChoiceDecline));
        await frames(tester);
        expect(dialog(), findsNothing);
        expect(closed(), isTrue);
        expect(answers.single.granted, isFalse);
        expect(await answers.single.effect, isNull);
        expect(held.isEnabled, isFalse);
        expect(real.isEnabled, isFalse);
        expect(enabledState(tester), isFalse);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'an acknowledged choice hands its late failure to the host once and '
      'a slow healthy one is no failure',
      (tester) async {
        await pumpRouter(tester);
        await open(tester);
        await tester.tap(find.text(_en.telemetryChoiceSend));
        await frames(tester);
        writer.acks.single.complete();
        // A fast failure while the dialog is still closing.
        writer.completions.single.completeError(StateError('sdk_start'));
        await tester.pump();
        expect(answers.single.granted, isTrue);
        final failure = await answers.single.effect;
        expect(failure?.$1, isA<StateError>());
        await frames(tester);
        expect(dialog(), findsNothing);
        expect(failures(), 1);

        await open(tester);
        await tester.tap(find.text(_en.telemetryChoiceSend));
        await frames(tester);
        writer.acks.last.complete();
        await frames(tester);
        await tester.pump(const Duration(seconds: 10));
        writer.completions.last.complete();
        expect(await answers.last.effect, isNull);
        await frames(tester);
        expect(failures(), 1);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'a host closure during the save still hands over the acknowledgement '
      'and its late failure without touching the disposed dialog',
      (tester) async {
        await pumpRouter(tester);
        final closed = await open(tester);
        await tester.tap(find.text(_en.telemetryChoiceSend));
        await frames(tester);
        // The host closes its own route while the answer is pending.
        Navigator.of(tester.element(dialog()), rootNavigator: true).pop();
        await frames(tester);
        expect(dialog(), findsNothing);
        expect(closed(), isTrue);
        expect(answers, isEmpty);

        writer.acks.single.complete();
        await frames(tester);
        expect(answers.single.granted, isTrue);
        writer.completions.single.completeError(StateError('sdk_start'));
        expect((await answers.single.effect)?.$1, isA<StateError>());
        await frames(tester);
        expect(failures(), 1);
        expect(find.text('Continue'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'at 320 x 568 and 200 % text both wrapped choices stay equal and usable',
      (tester) async {
        await pumpRouter(tester, size: const Size(320, 568), textScale: 2);
        await open(tester);
        final send = card(_en.telemetryChoiceSend);
        final decline = card(_en.telemetryChoiceDecline);
        await tester.ensureVisible(decline);
        await frames(tester);
        // The English labels wrap differently; the cards do not.
        expect(
          tester.getSize(find.text(_en.telemetryChoiceDecline)).height,
          greaterThan(
            tester.getSize(find.text(_en.telemetryChoiceSend)).height,
          ),
        );
        expect(tester.getSize(send), tester.getSize(decline));
        expect(tester.getSize(send).height, greaterThanOrEqualTo(44));
        final paragraph = tester.renderObject<RenderParagraph>(
          find.text(_en.telemetryChoiceDecline),
        );
        expect(paragraph.didExceedMaxLines, isFalse);

        await tester.tap(find.text(_en.telemetryChoiceDecline));
        await frames(tester);
        expect(tester.getSize(send), tester.getSize(decline));
        writer.acks.single.completeError(StateError('preference_write_failed'));
        writer.completions.single.completeError(
          StateError('preference_write_failed'),
        );
        await frames(tester);
        await tester.ensureVisible(send);
        await frames(tester);
        expect(tester.getSize(send), tester.getSize(decline));
        await tester.tap(find.text(_en.telemetryChoiceSend));
        await frames(tester);
        expect(writer.choices, [false, true]);
        writer.acks.last.complete();
        writer.completions.last.complete();
        await frames(tester);
        expect(dialog(), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  });

  testWidgets('without a Router system Back keeps the ordinary pop path', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: overrides(),
        child: const OnboardingScreen(onComplete: _noop),
      ),
    );
    await frames(tester);
    final closed = await open(tester);
    await tester.tap(find.text(_en.telemetryChoiceSend));
    await frames(tester);
    await tester.binding.handlePopRoute();
    await frames(tester);
    expect(dialog(), findsOneWidget);
    writer.acks.single.completeError(StateError('preference_write_failed'));
    writer.completions.single.completeError(
      StateError('preference_write_failed'),
    );
    await frames(tester);
    await tester.binding.handlePopRoute();
    await frames(tester);
    expect(dialog(), findsNothing);
    expect(closed(), isTrue);
    expect(answers, isEmpty);
    expect(tester.takeException(), isNull);
  });

  group('goldens', () {
    Future<void> pumpGolden(
      WidgetTester tester, {
      required Brightness brightness,
      Size size = const Size(360, 780),
      Locale locale = const Locale('en'),
      double textScale = 1,
      bool desktop = false,
    }) async {
      final rtl = locale.languageCode == 'ar';
      await initTestPreferences(values: {'app_locale': locale.languageCode});
      await pumpOpenRailGolden(
        tester,
        brightness: brightness,
        formFactor: desktop
            ? OpenRailFormFactor.desktop
            : OpenRailFormFactor.phone,
        locale: locale,
        textDirection: rtl ? TextDirection.rtl : TextDirection.ltr,
        textScale: textScale,
        overrides: overrides(),
        home: const OnboardingScreen(onComplete: _noop),
      );
      tester.view.physicalSize = size;
      await tester.pump(const Duration(milliseconds: 1));
      await open(tester);
    }

    Future<void> expectGolden(String name) => expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('goldens/telemetry_choice_$name.png'),
    );

    testWidgets('360x780 EN light', (tester) async {
      await pumpGolden(tester, brightness: Brightness.light);
      await expectGolden('360x780_en_light');
    });

    testWidgets('360x780 RU dark', (tester) async {
      await pumpGolden(
        tester,
        brightness: Brightness.dark,
        locale: const Locale('ru'),
      );
      expect(find.text(AppLocalizationsRu().telemetryChoiceSend), findsOne);
      await expectGolden('360x780_ru_dark');
    });

    testWidgets('dark busy Send', (tester) async {
      await pumpGolden(tester, brightness: Brightness.dark);
      await tester.tap(find.text(_en.telemetryChoiceSend));
      await frames(tester);
      await expectGolden('busy_send_dark');
      writer.acks.single.complete();
      writer.completions.single.complete();
      await frames(tester);
    });

    testWidgets('RU light save failed', (tester) async {
      final ru = AppLocalizationsRu();
      await pumpGolden(
        tester,
        brightness: Brightness.light,
        locale: const Locale('ru'),
      );
      await tester.tap(find.text(ru.telemetryChoiceSend));
      await frames(tester);
      writer.acks.single.completeError(StateError('preference_write_failed'));
      writer.completions.single.completeError(
        StateError('preference_write_failed'),
      );
      await frames(tester);
      expect(find.text(ru.telemetryChoiceSaveFailed), findsOneWidget);
      await expectGolden('save_failed_ru_light');
    });

    testWidgets('320x568 EN light', (tester) async {
      await pumpGolden(
        tester,
        brightness: Brightness.light,
        size: const Size(320, 568),
      );
      await expectGolden('320x568_en_light');
    });

    testWidgets('RU dark text scale 2.0', (tester) async {
      await pumpGolden(
        tester,
        brightness: Brightness.dark,
        locale: const Locale('ru'),
        textScale: 2,
      );
      await expectGolden('ru_dark_text_2x');
    });

    testWidgets('AR RTL light', (tester) async {
      await pumpGolden(
        tester,
        brightness: Brightness.light,
        locale: const Locale('ar'),
      );
      expect(
        Directionality.of(tester.element(find.byType(OptionCard).first)),
        TextDirection.rtl,
      );
      await expectGolden('ar_rtl_light');
    });

    testWidgets('desktop 1270x710 light', (tester) async {
      await pumpGolden(
        tester,
        brightness: Brightness.light,
        size: const Size(1270, 710),
        desktop: true,
      );
      await expectGolden('desktop_1270x710_light');
    });
  });
}

void _noop() {}
