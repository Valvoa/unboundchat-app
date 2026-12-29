// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_animate/flutter_animate.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/locale_provider.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/onboarding/presentation/screens/onboarding_screen.dart';
import 'package:unboundchat/features/onboarding/presentation/widgets/onboarding_page_indicator.dart';
import 'package:unboundchat/features/onboarding/presentation/widgets/onboarding_pages.dart';
import 'package:unboundchat/features/onboarding/presentation/widgets/onboarding_illustrations.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/shared/widgets/app_canvas.dart';
import 'package:unboundchat/shared/widgets/open_rail/animated_ub_logo.dart';
import 'package:unboundchat/shared/widgets/open_rail/pixel_fx_host.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  group('OnboardingScreen', () {
    late List<Override> overrides;
    bool onCompleteCalled = false;

    setUp(() async {
      onCompleteCalled = false;
      await initTestPreferences(values: {'app_locale': 'en'});
      final result = createTestOverrides(onboardingCompleted: false);
      overrides = result.overrides;
    });

    Widget buildSubject() {
      return createTestApp(
        overrides: overrides,
        child: OnboardingScreen(onComplete: () => onCompleteCalled = true),
      );
    }

    Future<void> pumpFrames(WidgetTester tester) async {
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
    }

    Future<void> drainTimers(WidgetTester tester) async {
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
    }

    testWidgets('renders welcome page when locale is supported', (
      tester,
    ) async {
      await tester.pumpWidget(buildSubject());
      await pumpFrames(tester);

      // The hero is split into animated glyphs but read as one phrase.
      // Locale 'en' is supported, so the language step is skipped and we
      // land on welcome.
      expect(
        find.byWidgetPredicate(
          (widget) =>
              widget is Semantics &&
              widget.properties.label == 'Your AI.\nYour boundaries.',
        ),
        findsOneWidget,
      );
      expect(find.textContaining('A private app'), findsOneWidget);
      expect(find.text('Your agent, in your pocket'), findsOneWidget);
      expect(find.text('End-to-end encrypted, on your server'), findsOneWidget);
      expect(find.text('Or chat with your own API key'), findsOneWidget);
      expect(find.text('No account required to begin.'), findsOneWidget);
      expect(find.byType(AnimatedUbLogo), findsOneWidget);
      await drainTimers(tester);
    });

    testWidgets('skips language page when system locale is supported', (
      tester,
    ) async {
      await tester.pumpWidget(buildSubject());
      await pumpFrames(tester);

      // Language step body is "Pick a language to continue..."; with 'en'
      // already supported, that body should NOT appear.
      expect(find.textContaining('Pick a language'), findsNothing);
      // Welcome step body is shown instead.
      expect(find.textContaining('A private app'), findsOneWidget);
      await drainTimers(tester);
    });

    testWidgets('navigates through pages with Continue button', (tester) async {
      await tester.pumpWidget(buildSubject());
      await pumpFrames(tester);

      // Tap Continue on the welcome step → advances straight to the
      // start step, independent of the server free tier.
      final continueButton = find.text('Continue');
      expect(continueButton, findsOneWidget);
      await tester.tap(continueButton);
      await pumpFrames(tester);

      expect(
        find.textContaining('OpenRouter is the easiest way'),
        findsNothing,
      );
      expect(find.text('Skip'), findsOneWidget);
      await drainTimers(tester);
    });

    testWidgets(
      'both Russian legal links fit on a 412-pixel iOS screen',
      (tester) async {
        tester.view.physicalSize = const Size(412, 915);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          createTestApp(
            overrides: overrides,
            locale: const Locale('ru'),
            child: OnboardingScreen(
              initialPage: 1,
              debugServerFreeTierEnabled: false,
              onComplete: () {},
            ),
          ),
        );
        await drainTimers(tester);

        for (final label in [
          'Условия использования',
          'Политика конфиденциальности',
        ]) {
          final button = find.widgetWithText(TextButton, label);
          expect(button, findsOneWidget);
          final rect = tester.getRect(button);
          expect(rect.left, greaterThanOrEqualTo(0), reason: label);
          expect(rect.right, lessThanOrEqualTo(412), reason: label);
          final data = tester.getSemantics(find.text(label)).getSemanticsData();
          expect(data.label, contains(label));
          expect(data.hasAction(SemanticsAction.tap), isTrue);
        }
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );

    testWidgets('reduced motion settles the welcome artwork without tickers', (
      tester,
    ) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: overrides,
          child: Builder(
            builder: (context) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: true),
              child: OnboardingScreen(
                onComplete: () => onCompleteCalled = true,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(AnimatedUbLogo), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('welcome content scrolls on short screens at 2x text', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(320, 480);
      tester.view.devicePixelRatio = 1;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        createTestApp(
          overrides: overrides,
          child: Builder(
            builder: (context) => MediaQuery(
              data: MediaQuery.of(context).copyWith(
                textScaler: const TextScaler.linear(2),
                disableAnimations: true,
              ),
              child: OnboardingScreen(
                onComplete: () => onCompleteCalled = true,
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.byType(SingleChildScrollView), findsWidgets);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    testWidgets('skip jumps to final page', (tester) async {
      await tester.pumpWidget(buildSubject());
      await pumpFrames(tester);

      // Skip is rendered as a top-right action; hit-test by text.
      final skipButton = find.text('Skip');
      expect(skipButton, findsOneWidget);
      await tester.tap(skipButton);
      await pumpFrames(tester);
      expect(find.text('Skip'), findsOneWidget);
      expect(onCompleteCalled, isFalse);
      await drainTimers(tester);
    });

    testWidgets('final page Skip completes onboarding', (tester) async {
      await tester.pumpWidget(buildSubject());
      await pumpFrames(tester);
      await tester.tap(find.text('Skip'));
      await pumpFrames(tester);
      expect(onCompleteCalled, isFalse);
      await tester.tap(find.text('Skip'));
      await pumpFrames(tester);
      expect(onCompleteCalled, isTrue);
      await drainTimers(tester);
    });

    testWidgets('reduced motion finishes without a burst', (tester) async {
      final hostKey = GlobalKey<PixelFxHostState>();
      await tester.pumpWidget(
        ProviderScope(
          overrides: overrides,
          child: MaterialApp(
            theme: AppTheme.light,
            locale: const Locale('en'),
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            builder: (_, child) => PixelFxHost(key: hostKey, child: child!),
            home: Builder(
              builder: (context) => MediaQuery(
                data: MediaQuery.of(context).copyWith(disableAnimations: true),
                child: OnboardingScreen(
                  onComplete: () => onCompleteCalled = true,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Skip'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Skip'));
      await tester.pump();

      expect(onCompleteCalled, isTrue);
      expect(hostKey.currentState!.debugParticleCount, 0);
      expect(hostKey.currentState!.debugTickerActive, isFalse);
    });

    testWidgets('progress segments match visible step count', (tester) async {
      await tester.pumpWidget(buildSubject());
      await pumpFrames(tester);

      // System locale is 'en' (supported) → 2 visible steps, so the
      // progress bar renders 2 segments. Each segment carries a stable Key.
      expect(
        find.byKey(const ValueKey('onboarding_progress_segment_0')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('onboarding_progress_segment_1')),
        findsOneWidget,
      );
      // No third segment: a supported locale needs only welcome and start.
      expect(
        find.byKey(const ValueKey('onboarding_progress_segment_2')),
        findsNothing,
      );
      await drainTimers(tester);
    });

    testWidgets('unsupported system locale adds the language step', (
      tester,
    ) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...overrides,
            localeProvider.overrideWith(_UnsupportedLocaleNotifier.new),
          ],
          child: OnboardingScreen(onComplete: () => onCompleteCalled = true),
        ),
      );
      await pumpFrames(tester);

      expect(find.textContaining('Pick a language'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('onboarding_progress_segment_2')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('onboarding_progress_segment_3')),
        findsNothing,
      );
      await drainTimers(tester);
    });

    testWidgets('screen reader can open a page from its progress dot', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...overrides,
            localeProvider.overrideWith(_UnsupportedLocaleNotifier.new),
          ],
          child: OnboardingScreen(onComplete: () => onCompleteCalled = true),
        ),
      );
      await pumpFrames(tester);

      tester.semantics.performAction(
        find.semantics.byValue('Page 01 of 03'),
        SemanticsAction.increase,
      );
      await pumpFrames(tester);

      expect(find.text('Continue'), findsOneWidget);
      expect(
        tester.widget<OnboardingPage>(find.byType(OnboardingPage).first).kind,
        OnboardingPageKind.welcome,
      );
      await drainTimers(tester);
      semantics.dispose();
    });

    testWidgets('choosing Arabic switches the live page to RTL', (
      tester,
    ) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            ...overrides,
            localeProvider.overrideWith(_UnsupportedLocaleNotifier.new),
          ],
          child: Consumer(
            builder: (context, ref, _) => MaterialApp(
              theme: AppTheme.light,
              locale: ref.watch(localeProvider) ?? const Locale('en'),
              supportedLocales: AppLocalizations.supportedLocales,
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              home: OnboardingScreen(onComplete: () => onCompleteCalled = true),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 10));
      expect(
        Directionality.of(tester.element(find.byType(OnboardingScreen))),
        TextDirection.ltr,
      );
      await tester.ensureVisible(find.text('العربية').first);
      await tester.tap(find.text('العربية').first);
      await tester.pumpAndSettle();
      expect(
        Directionality.of(tester.element(find.byType(OnboardingScreen))),
        TextDirection.rtl,
      );
      await drainTimers(tester);
    });

    test('all locale and free-tier combinations retain their step counts', () {
      expect(
        OnboardingScreen.debugVisibleStepCount(
          systemLocaleSupported: true,
          serverFreeTierEnabled: true,
        ),
        2,
      );
      expect(
        OnboardingScreen.debugVisibleStepCount(
          systemLocaleSupported: false,
          serverFreeTierEnabled: true,
        ),
        3,
      );
      expect(
        OnboardingScreen.debugVisibleStepCount(
          systemLocaleSupported: true,
          serverFreeTierEnabled: false,
        ),
        2,
      );
      expect(
        OnboardingScreen.debugVisibleStepCount(
          systemLocaleSupported: false,
          serverFreeTierEnabled: false,
        ),
        3,
      );
    });

    testWidgets('art column starts at 760 logical pixels', (tester) async {
      tester.view.physicalSize = const Size(1000, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      Widget subject(double width) => createTestApp(
        overrides: overrides,
        child: Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context).copyWith(disableAnimations: true),
            child: Center(
              child: SizedBox(
                width: width,
                height: 600,
                child: OnboardingScreen(onComplete: () {}),
              ),
            ),
          ),
        ),
      );

      await tester.pumpWidget(subject(759));
      await tester.pump(const Duration(milliseconds: 1));
      expect(
        find.byWidgetPredicate(
          (w) => w is AnimatedUbLogo && w.dimension == 300,
        ),
        findsNothing,
      );
      await tester.pumpWidget(subject(760));
      await tester.pump(const Duration(milliseconds: 1));
      expect(
        find.byWidgetPredicate(
          (w) => w is AnimatedUbLogo && w.dimension == 300,
        ),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 2));
    });

    testWidgets('wide copy is 440 wide and the art stays mounted', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(buildSubject());
      await pumpFrames(tester);
      final copy = find.byType(OnboardingPage).first;
      expect(tester.getSize(copy).width, 440);
      final art = find.byWidgetPredicate(
        (widget) => widget is AnimatedUbLogo && widget.dimension == 300,
      );
      final originalElement = art.evaluate().single;
      await tester.tap(find.text('Continue'));
      await pumpFrames(tester);
      expect(art.evaluate().single, same(originalElement));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 2));
    });

    testWidgets('page dots keep the six pixel visual gap and compact width', (
      tester,
    ) async {
      await tester.pumpWidget(buildSubject());
      await pumpFrames(tester);
      expect(tester.getSize(find.byType(OnboardingPageIndicator)).width, 44);
      final visualRow = find
          .descendant(
            of: find.byType(OnboardingPageIndicator),
            matching: find.byType(Row),
          )
          .first;
      expect(tester.getSize(visualRow).width, 40);
      expect(
        tester
            .getSize(
              find.byKey(const ValueKey('onboarding_progress_segment_0')),
            )
            .width,
        22,
      );
      expect(
        tester
            .getSize(
              find.byKey(const ValueKey('onboarding_progress_segment_1')),
            )
            .width,
        6,
      );
      final first = tester.getTopRight(
        find.byKey(const ValueKey('onboarding_progress_segment_0')),
      );
      final second = tester.getTopLeft(
        find.byKey(const ValueKey('onboarding_progress_segment_1')),
      );
      expect(second.dx - first.dx, 6);
      await tester.tap(
        find.byKey(const ValueKey('onboarding_progress_segment_1')),
      );
      await pumpFrames(tester);
      expect(
        tester.widget<OnboardingPage>(find.byType(OnboardingPage).first).kind,
        OnboardingPageKind.start,
      );
      await drainTimers(tester);
    });

    for (final total in [2, 3, 4]) {
      for (final direction in TextDirection.values) {
        testWidgets('visible page dots select their page: $total $direction', (
          tester,
        ) async {
          var selected = -1;
          await tester.pumpWidget(
            createTestApp(
              overrides: overrides,
              child: Directionality(
                textDirection: direction,
                child: Center(
                  child: OnboardingPageIndicator(
                    totalSteps: total,
                    currentStep: 1,
                    onStepTap: (index) => selected = index,
                  ),
                ),
              ),
            ),
          );
          for (var index = 0; index < total; index++) {
            await tester.tap(
              find.byKey(ValueKey('onboarding_progress_segment_$index')),
            );
            expect(selected, index);
          }
        });
      }
    }

    testWidgets('language cards stop staging after the first eight', (
      tester,
    ) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: overrides,
          child: Scaffold(
            body: SizedBox(
              height: 300,
              child: LanguageGrid(
                activeLocale: const Locale('en'),
                onSelect: (_) {},
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(seconds: 1));
      await tester.drag(find.byType(LanguageGrid), const Offset(0, -900));
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byType(LanguageGrid),
          matching: find.byType(Animate),
        ),
        findsNothing,
      );
    });

    testWidgets('outgoing page keeps its element during a button slide', (
      tester,
    ) async {
      await tester.pumpWidget(buildSubject());
      await pumpFrames(tester);
      final outgoing = find.byType(OnboardingPage).first.evaluate().single;
      await tester.tap(find.text('Continue'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(outgoing.mounted, isTrue);
      expect(find.byType(OnboardingPage).evaluate(), contains(outgoing));
      await drainTimers(tester);
    });

    for (final width in [412.0, 1200.0]) {
      for (final reduced in [false, true]) {
        testWidgets(
          'page 2 stays visible through Continue at $width, reduced=$reduced',
          (tester) async {
            tester.view.physicalSize = Size(width, 892);
            tester.view.devicePixelRatio = 1;
            addTearDown(tester.view.reset);
            await tester.pumpWidget(
              createTestApp(
                overrides: overrides,
                child: MediaQuery(
                  data: MediaQueryData(disableAnimations: reduced),
                  child: OnboardingScreen(onComplete: () {}),
                ),
              ),
            );
            await drainTimers(tester);
            await tester.tap(find.text('Continue'));
            await tester.pump();
            var seen = false;
            for (var frame = 0; frame < 180; frame++) {
              await tester.pump(const Duration(microseconds: 8333));
              final page = find.byWidgetPredicate(
                (widget) =>
                    widget is OnboardingPage &&
                    widget.kind == OnboardingPageKind.start,
              );
              if (page.evaluate().isEmpty) continue;
              final hero = find.descendant(
                of: page,
                matching: find.byKey(const ValueKey('onboarding_hero_text')),
              );
              final viewport = tester.getRect(find.byType(PageView));
              if (!tester.getRect(hero).overlaps(viewport)) continue;
              final opacity = _minimumHeroOpacity(tester, hero);
              if (seen) {
                expect(
                  opacity,
                  greaterThan(0),
                  reason:
                      'already visible page-2 title vanished at frame $frame',
                );
              }
              seen |= opacity > 0;
              if (reduced) expect(opacity, 1);
            }
            expect(seen, isTrue);
            expect(
              _minimumHeroOpacity(
                tester,
                find.byKey(const ValueKey('onboarding_hero_text')),
              ),
              1,
            );
            await tester.pumpWidget(const SizedBox.shrink());
            await drainTimers(tester);
          },
        );
      }
    }

    testWidgets('language scroll place survives the outgoing slide', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(412, 892);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...overrides,
            localeProvider.overrideWith(_UnsupportedLocaleNotifier.new),
          ],
          child: OnboardingScreen(onComplete: () {}),
        ),
      );
      await pumpFrames(tester);
      final grid = find.byType(LanguageGrid);
      await tester.drag(grid, const Offset(0, -220));
      await tester.pump();
      final originalState = tester.state(grid);
      final scroll = tester.state<ScrollableState>(
        find.descendant(of: grid, matching: find.byType(Scrollable)).first,
      );
      final offset = scroll.position.pixels;
      expect(offset, greaterThan(0));
      await tester.tap(find.text('Continue'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(tester.state(grid), same(originalState));
      expect(scroll.position.pixels, offset);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 2));
    });

    testWidgets('desktop art hop does not repaint the page canvas', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1200, 892);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        createTestApp(
          overrides: overrides,
          child: OnboardingScreen(onComplete: () {}),
        ),
      );
      await drainTimers(tester);
      // Use the progress control so the CTA's independent shimmer is idle.
      tester
          .widget<OnboardingPageIndicator>(find.byType(OnboardingPageIndicator))
          .onStepTap!(1);
      await tester.pump();
      final logo = find.byWidgetPredicate(
        (widget) => widget is AnimatedUbLogo && widget.dimension == 300,
      );
      late Offset movingCenter;
      // Advance real frame steps: a single large pump would start the progress
      // indicator late, mixing its paints with the tail of the art hop.
      for (var frame = 0; frame < 75; frame++) {
        await tester.pump(const Duration(microseconds: 8333));
        if (frame == 24) movingCenter = tester.getCenter(logo);
      }
      final canvas = tester.renderObject<RenderCustomPaint>(
        find
            .descendant(
              of: find.byType(AppCanvas),
              matching: find.byType(CustomPaint),
            )
            .first,
      );
      final counter = _PaintCounter(canvas.painter!);
      canvas.painter = counter;
      await tester.pump();
      counter.paints = 0;
      for (var frame = 0; frame < 24; frame++) {
        await tester.pump(const Duration(microseconds: 8333));
      }
      expect(canvas.painter, same(counter));
      expect(counter.paints, 0);
      expect(movingCenter.dy, lessThan(tester.getCenter(logo).dy));
      await tester.pumpWidget(const SizedBox.shrink());
      await drainTimers(tester);
    });

    testWidgets('a swipe keeps the plain page slide', (tester) async {
      tester.view.physicalSize = const Size(412, 892);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(buildSubject());
      await pumpFrames(tester);
      await tester.drag(find.byType(PageView), const Offset(-320, 0));
      await tester.pumpAndSettle();
      expect(
        tester.widget<OnboardingPage>(find.byType(OnboardingPage)).replay,
        -1,
      );
      expect(find.text('Skip'), findsOneWidget);
    });

    testWidgets('phone swipe follows the finger and holds visible copy', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(412, 892);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(buildSubject());
      await drainTimers(tester);
      final pager = find.byType(PageView);
      final controller = tester.widget<PageView>(pager).controller!;
      final gesture = await tester.startGesture(tester.getCenter(pager));
      await gesture.moveBy(const Offset(-100, 0));
      await tester.pump(const Duration(milliseconds: 16));
      final before = controller.offset;
      await gesture.moveBy(const Offset(-160, 0));
      await tester.pump(const Duration(milliseconds: 16));
      expect(controller.offset, closeTo(before + 160, .01));
      final held = controller.offset;
      await tester.pump(const Duration(milliseconds: 400));
      expect(controller.offset, held);
      final page = find.byWidgetPredicate(
        (widget) =>
            widget is OnboardingPage && widget.kind == OnboardingPageKind.start,
      );
      expect(
        _minimumHeroOpacity(
          tester,
          find.descendant(
            of: page,
            matching: find.byKey(const ValueKey('onboarding_hero_text')),
          ),
        ),
        1,
      );
      await gesture.up();
      await tester.pumpAndSettle();
      expect(controller.page, 1);
    });

    testWidgets('Arabic hero keeps its height during the rise', (tester) async {
      tester.view.physicalSize = const Size(412, 892);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        createTestApp(
          overrides: overrides,
          locale: const Locale('ar'),
          child: OnboardingScreen(onComplete: () {}),
        ),
      );
      await tester.pump();
      final hero = find.byKey(const ValueKey('onboarding_hero_text'));
      final initialHeight = tester.getSize(hero).height;
      final animated = tester.widget<Text>(hero).textSpan! as TextSpan;
      final words = animated.children!.whereType<WidgetSpan>().toList();
      expect(words, isNotEmpty);
      expect(
        tester
            .widgetList<Text>(
              find.descendant(of: hero, matching: find.byType(Text)),
            )
            .any(
              (text) =>
                  (text.data?.contains('ذكاؤك') ?? false) &&
                  (text.data?.characters.length ?? 0) > 1,
            ),
        isTrue,
      );
      await tester.pump(const Duration(seconds: 2));
      expect(tester.getSize(hero).height, initialHeight);
      expect(tester.takeException(), isNull);
    });

    testWidgets('start hero keeps its line breaks during the rise', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(412, 892);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        createTestApp(
          overrides: overrides,
          child: OnboardingScreen(
            initialPage: 1,
            debugServerFreeTierEnabled: false,
            onComplete: () {},
          ),
        ),
      );
      await tester.pump();
      final hero = find.byKey(const ValueKey('onboarding_hero_text'));
      final initialHeight = tester.getSize(hero).height;
      await tester.pump(const Duration(seconds: 2));
      expect(tester.getSize(hero).height, initialHeight);
      expect(tester.takeException(), isNull);
    });

    testWidgets('backward page change marks the copy direction', (
      tester,
    ) async {
      await tester.pumpWidget(buildSubject());
      await pumpFrames(tester);
      await tester.tap(find.text('Continue'));
      await pumpFrames(tester);
      await tester.tap(find.text('Back'));
      await pumpFrames(tester);
      expect(
        tester
            .widget<OnboardingPage>(find.byType(OnboardingPage).first)
            .forward,
        isFalse,
      );
      await drainTimers(tester);
    });

    testWidgets('Arabic welcome remains healthy at 1.5x text', (tester) async {
      tester.view.physicalSize = const Size(412, 892);
      tester.view.devicePixelRatio = 1;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        createTestApp(
          overrides: overrides,
          locale: const Locale('ar'),
          theme: AppTheme.fromSeed(
            AccentPresets.all[4].color,
            Brightness.light,
          ),
          child: Builder(
            builder: (context) => MediaQuery(
              data: MediaQuery.of(context).copyWith(
                textScaler: const TextScaler.linear(1.5),
                disableAnimations: true,
              ),
              child: OnboardingScreen(
                onComplete: () => onCompleteCalled = true,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        Directionality.of(tester.element(find.byType(AnimatedUbLogo))),
        TextDirection.rtl,
      );
      expect(find.text('وكيلك في جيبك'), findsOneWidget);
      expect(find.byType(SingleChildScrollView), findsWidgets);
      expect(tester.takeException(), isNull);
    });

    testWidgets('accent extremes remain healthy at 1.3x text', (tester) async {
      for (final seed in [
        AccentPresets.all[2].color,
        AccentPresets.all[7].color,
      ]) {
        await tester.pumpWidget(
          createTestApp(
            overrides: overrides,
            theme: AppTheme.fromSeed(seed, Brightness.dark),
            child: Builder(
              builder: (context) => MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  textScaler: const TextScaler.linear(1.3),
                  disableAnimations: true,
                ),
                child: OnboardingScreen(
                  onComplete: () => onCompleteCalled = true,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byType(AnimatedUbLogo), findsOneWidget);
        expect(find.text('Continue'), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
    });

    testWidgets('finish is saved before the home gate reads it', (
      tester,
    ) async {
      bool? flagAtCallback;
      final prefs = await SharedPreferences.getInstance();
      await tester.pumpWidget(
        createTestApp(
          overrides: overrides,
          child: OnboardingScreen(
            initialPage: 1,
            onComplete: () =>
                flagAtCallback = prefs.getBool('onboarding_completed'),
          ),
        ),
      );
      await pumpFrames(tester);
      await tester.tap(find.text('Skip'));
      await pumpFrames(tester);
      expect(
        flagAtCallback,
        isTrue,
        reason: 'home must not cache false before the finish write',
      );
      await drainTimers(tester);
    });

    testWidgets('completion persists to SharedPreferences', (tester) async {
      await tester.pumpWidget(buildSubject());
      await pumpFrames(tester);

      final skipButton = find.text('Skip');
      expect(skipButton, findsOneWidget);
      await tester.tap(skipButton);
      await pumpFrames(tester);
      await tester.tap(find.text('Skip'));
      await pumpFrames(tester);

      expect(onCompleteCalled, isTrue);
      await drainTimers(tester);
    });
  });
}

class _UnsupportedLocaleNotifier extends LocaleNotifier {
  @override
  bool isSystemLocaleSupported() => false;
}

double _minimumHeroOpacity(WidgetTester tester, Finder hero) {
  final widgets = [
    ...find.ancestor(of: hero, matching: find.byType(Opacity)).evaluate(),
    ...find.descendant(of: hero, matching: find.byType(Opacity)).evaluate(),
  ];
  return widgets.fold(1.0, (minimum, element) {
    final opacity = (element.widget as Opacity).opacity;
    return opacity < minimum ? opacity : minimum;
  });
}

class _PaintCounter extends CustomPainter {
  _PaintCounter(this.delegate);

  final CustomPainter delegate;
  int paints = 0;

  @override
  void paint(Canvas canvas, Size size) {
    paints++;
    delegate.paint(canvas, size);
  }

  @override
  bool shouldRepaint(_PaintCounter oldDelegate) => true;
}
