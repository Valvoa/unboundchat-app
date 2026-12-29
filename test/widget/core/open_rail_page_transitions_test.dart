// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/motion.dart';
import 'package:unboundchat/core/config/page_transitions.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/shared/widgets/app_canvas.dart';

void main() {
  tearDown(() => PlatformUI.debugIsDesktopOverride = null);

  testWidgets('reduced motion retains the settled page backing', (
    tester,
  ) async {
    PlatformUI.debugIsDesktopOverride = false;
    const marker = ValueKey('settled-page');
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: true),
          child: child!,
        ),
        home: const AppCanvas(
          tone: AppCanvasTone.atmospheric,
          child: SizedBox.expand(key: marker),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(AppCanvas), findsOneWidget);
    expect(
      find.ancestor(of: find.byKey(marker), matching: find.byType(ColoredBox)),
      findsNothing,
      reason: 'Reduced motion must not replace the existing page backing',
    );
  });

  for (final desktop in [false, true]) {
    for (final reduced in [false, true]) {
      testWidgets(
        'page canvas blocks old content desktop=$desktop reduced=$reduced',
        (tester) async {
          PlatformUI.debugIsDesktopOverride = desktop;
          const marker = ValueKey('incoming-page');
          for (final progress in [.25, .5, .75]) {
            await tester.pumpWidget(
              MaterialApp(
                theme: AppTheme.dark,
                builder: (context, child) => MediaQuery(
                  data: MediaQueryData(disableAnimations: reduced),
                  child: Builder(
                    builder: (context) =>
                        const AppPageTransitionsBuilder().buildTransitions(
                          MaterialPageRoute<void>(
                            builder: (_) => const SizedBox(),
                          ),
                          context,
                          AlwaysStoppedAnimation(progress),
                          const AlwaysStoppedAnimation(0),
                          const SizedBox.expand(key: marker),
                        ),
                  ),
                ),
              ),
            );
            final cover = find.ancestor(
              of: find.byKey(marker),
              matching: find.byType(ColoredBox),
            );
            expect(cover, findsOneWidget);
            expect(
              tester.widget<ColoredBox>(cover).color,
              tester.element(find.byKey(marker)).chroma.canvas,
            );
            expect(tester.widget<ColoredBox>(cover).color.a, 1);
            expect(
              find.ancestor(
                of: cover,
                matching: find.byWidgetPredicate(
                  (widget) =>
                      widget is Opacity ||
                      widget is FadeTransition ||
                      widget is Transform,
                ),
              ),
              findsNothing,
              reason: 'The full-page canvas must stay outside content motion',
            );
          }
        },
      );
    }
  }

  testWidgets('mobile route push mirrors its horizontal slide in RTL', (
    tester,
  ) async {
    PlatformUI.debugIsDesktopOverride = false;
    Future<double> dx(TextDirection direction) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Directionality(
            textDirection: direction,
            child: Builder(
              builder: (context) =>
                  const AppPageTransitionsBuilder().buildTransitions(
                    MaterialPageRoute<void>(builder: (_) => const SizedBox()),
                    context,
                    const AlwaysStoppedAnimation(.5),
                    const AlwaysStoppedAnimation(0),
                    const SizedBox(width: 100, height: 100),
                  ),
            ),
          ),
        ),
      );
      return tester
          .widgetList<Transform>(find.byType(Transform))
          .map((widget) => widget.transform.entry(0, 3))
          .firstWhere((value) => value.abs() > 1);
    }

    final ltr = await dx(TextDirection.ltr);
    final rtl = await dx(TextDirection.rtl);
    expect(ltr, greaterThan(0));
    expect(rtl, closeTo(-ltr, .01));
  });

  test('desktop route fades over the fast motion token', () {
    final route = InstantPageRoute<void>(builder: (_) => const SizedBox());
    expect(route.transitionDuration, AppMotion.fast);
    expect(route.reverseTransitionDuration, AppMotion.fast);
  });

  testWidgets('desktop route is onstage and reachable after its fade', (
    tester,
  ) async {
    PlatformUI.debugIsDesktopOverride = true;
    final semantics = tester.ensureSemantics();
    late InstantPageRoute<void> destinationRoute;
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () {
              destinationRoute = InstantPageRoute<void>(
                builder: (_) => const Scaffold(body: Text('Destination')),
              );
              Navigator.of(context).push(destinationRoute);
            },
            child: const Text('Open'),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open'));
    await tester.pump();
    await tester.pump(AppMotion.fast);
    expect(destinationRoute.offstage, isFalse);
    expect(find.text('Destination'), findsOneWidget);
    expect(find.bySemanticsLabel('Destination'), findsOneWidget);
    semantics.dispose();
  });

  testWidgets('a settled route does not add a second canvas', (tester) async {
    PlatformUI.debugIsDesktopOverride = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) =>
              const AppPageTransitionsBuilder().buildTransitions(
                MaterialPageRoute<void>(builder: (_) => const SizedBox()),
                context,
                const AlwaysStoppedAnimation(1),
                const AlwaysStoppedAnimation(0),
                const AppCanvas(child: SizedBox()),
              ),
        ),
      ),
    );
    expect(find.byType(AppCanvas), findsOneWidget);
  });
}
