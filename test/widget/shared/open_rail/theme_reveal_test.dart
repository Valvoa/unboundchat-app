// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/shared/widgets/open_rail/theme_reveal.dart';

void main() {
  Widget scene({
    required bool reduce,
    required ValueChanged<Color> onApplied,
    VoidCallback? onUnderlayTap,
  }) => MaterialApp(
    home: MediaQuery(
      data: MediaQueryData(disableAnimations: reduce),
      child: ThemeRevealHost(
        child: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextButton(
                    onPressed: () => ThemeReveal.run(
                      context,
                      tapGlobal: testerPoint(context),
                      apply: () => onApplied(Colors.blue),
                    ),
                    child: const Text('Change'),
                  ),
                  TextButton(
                    onPressed: onUnderlayTap,
                    child: const Text('Underlay'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );

  testWidgets('reduced motion applies the theme immediately', (tester) async {
    Color? applied;
    await tester.pumpWidget(
      scene(reduce: true, onApplied: (color) => applied = color),
    );
    await tester.tap(find.text('Change'));
    await tester.pump();
    expect(applied, Colors.blue);
    expect(ThemeReveal.isCapturing, isFalse);
    expect(find.byKey(const ValueKey('themeRevealOverlay')), findsNothing);
  });

  testWidgets('old frame overlay ends after the reveal and passes taps', (
    tester,
  ) async {
    Color? applied;
    var underlayTaps = 0;
    await tester.pumpWidget(
      scene(
        reduce: false,
        onApplied: (color) => applied = color,
        onUnderlayTap: () => underlayTaps++,
      ),
    );
    await tester.tap(find.text('Change'));
    await tester.pump();
    await tester.pump();
    expect(applied, Colors.blue);
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.byKey(const ValueKey('themeRevealOverlay')), findsOneWidget);
    await tester.tap(find.text('Underlay'));
    expect(underlayTaps, 1);
    await tester.pump(const Duration(milliseconds: 800));
    expect(find.byKey(const ValueKey('themeRevealOverlay')), findsNothing);
    expect(ThemeReveal.isCapturing, isFalse);
  });

  testWidgets('system theme follows live platform brightness with a reveal', (
    tester,
  ) async {
    tester.platformDispatcher.platformBrightnessTestValue = Brightness.light;
    addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
    final seen = <Brightness>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.light(),
        darkTheme: ThemeData.dark(),
        themeMode: ThemeMode.system,
        themeAnimationDuration: Duration.zero,
        builder: (context, child) => ThemeRevealHost(
          followSystem: true,
          onPlatformBrightnessChanged: seen.add,
          child: child!,
        ),
        home: Builder(
          builder: (context) =>
              Scaffold(body: Text(Theme.of(context).brightness.name)),
        ),
      ),
    );
    expect(find.text('light'), findsOneWidget);
    tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
    await tester.pump();
    expect(find.text('dark'), findsOneWidget);
    expect(seen, [Brightness.light, Brightness.dark]);
    expect(find.byKey(const ValueKey('themeRevealOverlay')), findsOneWidget);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 800));
    expect(find.byKey(const ValueKey('themeRevealOverlay')), findsNothing);
  });

  testWidgets('system brightness change is instant with reduced motion', (
    tester,
  ) async {
    tester.platformDispatcher.platformBrightnessTestValue = Brightness.light;
    addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.light(),
        darkTheme: ThemeData.dark(),
        themeMode: ThemeMode.system,
        themeAnimationDuration: Duration.zero,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: true),
          child: ThemeRevealHost(followSystem: true, child: child!),
        ),
        home: Builder(
          builder: (context) =>
              Scaffold(body: Text(Theme.of(context).brightness.name)),
        ),
      ),
    );
    tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
    await tester.pump();
    expect(find.text('dark'), findsOneWidget);
    expect(find.byKey(const ValueKey('themeRevealOverlay')), findsNothing);
  });

  testWidgets('a missed second system capture does not strand the old frame', (
    tester,
  ) async {
    tester.platformDispatcher.platformBrightnessTestValue = Brightness.light;
    addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
    var captures = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.light(),
        darkTheme: ThemeData.dark(),
        themeMode: ThemeMode.system,
        themeAnimationDuration: Duration.zero,
        builder: (context, child) => ThemeRevealHost(
          followSystem: true,
          debugAllowSystemCapture: () => ++captures == 1,
          child: child!,
        ),
        home: Builder(
          builder: (context) =>
              Scaffold(body: Text(Theme.of(context).brightness.name)),
        ),
      ),
    );

    tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
    await tester.pump();
    expect(find.byKey(const ValueKey('themeRevealOverlay')), findsOneWidget);
    tester.platformDispatcher.platformBrightnessTestValue = Brightness.light;
    await tester.pump();
    expect(captures, 2);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 800));
    expect(find.byKey(const ValueKey('themeRevealOverlay')), findsNothing);
  });

  testWidgets('an explicit choice interrupts a system reveal', (tester) async {
    tester.platformDispatcher.platformBrightnessTestValue = Brightness.light;
    addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
    var applied = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.light(),
        darkTheme: ThemeData.dark(),
        themeMode: ThemeMode.system,
        themeAnimationDuration: Duration.zero,
        builder: (context, child) =>
            ThemeRevealHost(followSystem: true, child: child!),
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => ThemeReveal.run(
                context,
                tapGlobal: testerPoint(context),
                apply: () => applied++,
              ),
              child: const Text('Change'),
            ),
          ),
        ),
      ),
    );
    tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
    await tester.pump();
    await tester.pump();
    expect(find.byKey(const ValueKey('themeRevealOverlay')), findsOneWidget);
    await tester.tap(find.text('Change'));
    await tester.pump();
    await tester.pump();
    expect(applied, 1);
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump(const Duration(milliseconds: 800));
    expect(find.byKey(const ValueKey('themeRevealOverlay')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('unmount during a reveal releases the old frame once', (
    tester,
  ) async {
    await tester.pumpWidget(scene(reduce: false, onApplied: (_) {}));
    await tester.tap(find.text('Change'));
    await tester.pump();
    await tester.pump();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(ThemeReveal.isCapturing, isFalse);
  });
}

Offset testerPoint(BuildContext context) {
  final box = context.findRenderObject()! as RenderBox;
  return box.localToGlobal(box.size.center(Offset.zero));
}
