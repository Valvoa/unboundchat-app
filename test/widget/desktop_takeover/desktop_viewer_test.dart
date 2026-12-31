// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/desktop_takeover/domain/desktop_viewer.dart';
import 'viewer_fixture.dart';
import 'package:unboundchat/features/desktop_takeover/presentation/desktop_viewer_screen.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/shared/widgets/open_rail/open_corner.dart';

Future<void> pumpFrames(WidgetTester tester) async {
  // The approval surface has a deliberate ambient loop. Advance through the
  // bounded transition while leaving the real animation policy intact.
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 500));
}

Future<void> host(
  WidgetTester tester,
  Viewer viewer, {
  bool dark = false,
  Size size = const Size(390, 844),
  double scale = 1,
  bool reduce = false,
  bool amber = false,
  Locale locale = const Locale('en'),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      locale: locale,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      theme: AppTheme.fromSeed(
        amber
            ? AccentPresets.all.firstWhere((a) => a.name == 'Amber').color
            : AccentPresets.defaultSeed,
        dark ? Brightness.dark : Brightness.light,
      ),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          textScaler: TextScaler.linear(scale),
          disableAnimations: reduce,
        ),
        child: child!,
      ),
      home: DesktopViewerPane(
        viewer: viewer,
        surfaceBuilder: (_, _) =>
            const ColoredBox(key: Key('pixels'), color: Colors.black),
      ),
    ),
  );
  await pumpFrames(tester);
}

void main() {
  for (final dark in [false, true]) {
    for (final size in [
      const Size(390, 844),
      const Size(1180, 820),
      const Size(844, 390),
    ]) {
      for (final large in [false, true]) {
        testWidgets('layout dark=$dark size=$size large=$large', (
          tester,
        ) async {
          final viewer = Viewer();
          final semantics = tester.ensureSemantics();
          try {
            await host(
              tester,
              viewer,
              dark: dark,
              size: size,
              scale: large ? 2.2 : 1,
              reduce: large,
              amber: large,
            );
            expect(find.text('Watch · input off'), findsOneWidget);
            expect(find.byKey(const Key('pixels')), findsOneWidget);
            expect(find.bySemanticsLabel('Take over'), findsOneWidget);
            expect(tester.takeException(), isNull);
            await tester.sendKeyEvent(LogicalKeyboardKey.tab);
            await tester.pump();
            expect(tester.takeException(), isNull);
            viewer.suspend(locked: true);
            await tester.pump();
            expect(find.byKey(const Key('pixels')), findsNothing);
            expect(find.text('Locked · view cleared'), findsOneWidget);
            expect(tester.takeException(), isNull);
          } finally {
            semantics.dispose();
          }
        });
      }
    }
  }
  testWidgets('unlock recovery keeps pixels cleared until Retry', (
    tester,
  ) async {
    final viewer = Viewer();
    await host(tester, viewer);
    viewer.suspend(locked: true);
    await pumpFrames(tester);
    expect(find.text('Retry'), findsNothing);
    expect(find.byKey(const Key('pixels')), findsNothing);
    viewer.suspend(locked: false);
    await pumpFrames(tester);
    expect(find.text('Retry'), findsOneWidget);
    expect(find.byKey(const Key('pixels')), findsNothing);
    await tester.tap(find.text('Retry'));
    await pumpFrames(tester);
    expect(viewer.state, DesktopViewerState.watch);
    expect(viewer.approvals, 0);
    expect(find.byKey(const Key('pixels')), findsOneWidget);
  });
  testWidgets('Take over requires confirmation; cancel keeps Watch', (
    tester,
  ) async {
    final viewer = Viewer();
    await host(tester, viewer);
    await tester.tap(find.text('Take over'));
    await pumpFrames(tester);
    expect(viewer.approvals, 0);
    expect(find.textContaining('verify with biometrics'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await pumpFrames(tester);
    expect(viewer.approvals, 0);
    await tester.tap(find.text('Take over'));
    await pumpFrames(tester);
    await tester.tap(find.text('Take over').last);
    await pumpFrames(tester);
    expect(viewer.approvals, 1);
    expect(find.text('You are in control'), findsOneWidget);
    await tester.tap(find.text('Hand back'));
    await pumpFrames(tester);
    expect(viewer.releases, 1);
  });
  testWidgets('confirmation buttons are reachable with large text on a phone', (
    tester,
  ) async {
    final viewer = Viewer()..set(DesktopViewerState.watch);
    addTearDown(viewer.dispose);
    await host(tester, viewer, size: const Size(360, 640), scale: 2);
    await tester.ensureVisible(find.text('Take over'));
    await tester.tap(find.text('Take over'));
    await pumpFrames(tester);
    await tester.drag(find.byType(OpenCornerBox).last, const Offset(0, -900));
    await pumpFrames(tester);
    final confirm = find.text('Take over').last;
    expect(tester.getRect(confirm).bottom, lessThan(616));
    await tester.tap(confirm.hitTestable());
    await pumpFrames(tester);
    expect(viewer.approvals, 1);
  });

  testWidgets('Tab and Enter open confirmation; Escape keeps Watch', (
    tester,
  ) async {
    final viewer = Viewer();
    await host(tester, viewer);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await pumpFrames(tester);
    expect(find.textContaining('verify with biometrics'), findsOneWidget);
    expect(viewer.approvals, 0);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await pumpFrames(tester);
    expect(viewer.state, DesktopViewerState.watch);
    expect(viewer.approvals, 0);
  });
  testWidgets('lock during confirmation fences a stale Yes', (tester) async {
    final viewer = Viewer();
    await host(tester, viewer);
    await tester.tap(find.text('Take over'));
    await pumpFrames(tester);
    viewer.suspend(locked: true);
    await tester.pump();
    await tester.tap(find.text('Take over').last);
    await pumpFrames(tester);
    expect(viewer.approvals, 0);
    expect(find.byKey(const Key('pixels')), findsNothing);
  });
  testWidgets('background clears pixels and does not hand back', (
    tester,
  ) async {
    final viewer = Viewer();
    await host(tester, viewer);
    viewer.set(DesktopViewerState.control);
    await pumpFrames(tester);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    expect(viewer.state, DesktopViewerState.paused);
    expect(viewer.releases, 0);
    // Paused Flutter does not build frames; the first resumed frame must clear.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(find.byKey(const Key('pixels')), findsNothing);
  });
  testWidgets('RTL large copy fits with reduced motion', (tester) async {
    final viewer = Viewer();
    await host(
      tester,
      viewer,
      locale: const Locale('ar'),
      scale: 2.2,
      reduce: true,
    );
    expect(find.byKey(const Key('pixels')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
