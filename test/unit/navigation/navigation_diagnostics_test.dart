// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/navigation/navigation_diagnostics.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/shared/utils/app_overlays.dart';

void main() {
  final lines = <String>[];

  setUp(() {
    lines.clear();
    AppLogger.instance.installSessionSink(lines.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);

  testWidgets('search, chat, popup and Back retain a nonempty stack', (
    tester,
  ) async {
    final diagnostics = NavigationDiagnostics();
    addTearDown(diagnostics.dispose);
    final observer = diagnostics.observers[2];
    final key = GlobalKey<NavigatorState>();
    late Route<dynamic> homeRoute;
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: key,
        navigatorObservers: [observer],
        home: Builder(
          builder: (context) {
            homeRoute = ModalRoute.of(context)!;
            return const SizedBox();
          },
        ),
      ),
    );
    expect(observer.topKind, 'home');

    Route<void> page(String name) => MaterialPageRoute<void>(
      settings: RouteSettings(name: name),
      builder: (_) => const SizedBox(),
    );
    unawaited(key.currentState!.push(page('/search')));
    await tester.pumpAndSettle();
    unawaited(key.currentState!.push(page('/chat/42')));
    await tester.pumpAndSettle();
    expect(observer.depth, 3);
    expect(observer.topKind, 'chat');

    unawaited(
      showAppMenu<String>(
        context: key.currentContext!,
        position: RelativeRect.fill,
        items: const [PopupMenuItem(value: 'menu', child: Text('menu'))],
      ),
    );
    await tester.pumpAndSettle();
    expect(observer.topKind, 'popup');
    diagnostics.didChangeAppLifecycleState(AppLifecycleState.paused);
    expect(lines.last, contains('workspaceDepth=4 workspaceKind=popup'));
    key.currentState!.pop();
    await tester.pumpAndSettle();
    expect(observer.topKind, 'chat');
    expect(observer.depth, 3);

    final privateRoute = page('/private-title?token=secret#query');
    unawaited(key.currentState!.pushReplacement(privateRoute));
    await tester.pumpAndSettle();
    expect(observer.topKind, 'other_page');
    expect(observer.depth, 3);
    key.currentState!.removeRoute(privateRoute);
    await tester.pumpAndSettle();
    expect(observer.topKind, 'search');
    expect(observer.depth, 2);
    key.currentState!.pop();
    await tester.pumpAndSettle();
    expect(observer.topKind, 'home');
    expect(observer.depth, 1);
    expect(lines.join(), isNot(contains('private-title')));
    expect(lines.join(), isNot(contains('secret')));
    expect(lines.join(), isNot(contains('/chat/42')));

    // Exercise the diagnostic's last-pop signal without emptying Navigator
    // itself (Flutter correctly rejects removing its final page).
    observer.didPop(homeRoute, null);
    expect(lines.last, contains('action=pop depth=0 topKind=empty empty=true'));
  });

  testWidgets('remounting a shell does not retain its old route count', (
    tester,
  ) async {
    final observer = DiagnosticNavigationObserver('workspace');
    final key = GlobalKey<NavigatorState>();
    Widget app() => MaterialApp(
      navigatorKey: key,
      navigatorObservers: [observer],
      home: const SizedBox(),
    );
    await tester.pumpWidget(app());
    unawaited(
      key.currentState!.push(
        MaterialPageRoute<void>(builder: (_) => const SizedBox()),
      ),
    );
    await tester.pumpAndSettle();
    expect(observer.depth, 2);
    await tester.pumpWidget(const SizedBox());
    expect(observer.depth, 0);
    expect(observer.topKind, 'empty');
    await tester.pumpWidget(app());
    expect(observer.depth, 1);
    expect(observer.topKind, 'home');
  });

  testWidgets('resume probe never requests a frame and reports timeout', (
    tester,
  ) async {
    final diagnostics = NavigationDiagnostics();
    addTearDown(diagnostics.dispose);
    final scheduled = tester.binding.hasScheduledFrame;
    diagnostics.didChangeAppLifecycleState(AppLifecycleState.paused);
    diagnostics.didChangeAppLifecycleState(AppLifecycleState.resumed);
    expect(tester.binding.hasScheduledFrame, scheduled);
    await tester.pump(NavigationDiagnostics.frameWindow);
    expect(lines.join(), contains('event=ui.resume_frame.timed_out'));
    expect(lines.join(), contains('frameworkFrame=false windowMs=2000'));
    expect(lines.join(), isNot(contains('event=ui.resume_frame.observed')));
    tester.binding.scheduleFrame();
    await tester.pump();
    expect(lines.join(), contains('event=ui.resume_frame.observed'));
  });

  testWidgets('first draw logs once; later frames log nothing', (tester) async {
    final diagnostics = NavigationDiagnostics();
    addTearDown(diagnostics.dispose);
    diagnostics.didChangeAppLifecycleState(AppLifecycleState.paused);
    diagnostics.didChangeAppLifecycleState(AppLifecycleState.resumed);
    tester.binding.scheduleFrame();
    await tester.pump();
    expect(lines.join(), contains('frameworkFrame=true'));
    final count = lines.length;
    await tester.pump(NavigationDiagnostics.frameWindow);
    expect(lines, hasLength(count));
    expect(lines.join(), isNot(contains('timed_out')));
  });

  testWidgets('pause and dispose cancel the old resume probe', (tester) async {
    final diagnostics = NavigationDiagnostics();
    addTearDown(diagnostics.dispose);
    diagnostics.didChangeAppLifecycleState(AppLifecycleState.paused);
    diagnostics.didChangeAppLifecycleState(AppLifecycleState.resumed);
    diagnostics.didChangeAppLifecycleState(AppLifecycleState.paused);
    await tester.pump(NavigationDiagnostics.frameWindow);
    expect(lines.join(), isNot(contains('event=ui.resume_frame.')));
    diagnostics.didChangeAppLifecycleState(AppLifecycleState.resumed);
    diagnostics.dispose();
    await tester.pump(NavigationDiagnostics.frameWindow);
    expect(lines.join(), isNot(contains('event=ui.resume_frame.')));
  });

  testWidgets('focus-only resume needs no redraw; background resume does', (
    tester,
  ) async {
    final diagnostics = NavigationDiagnostics();
    addTearDown(diagnostics.dispose);
    diagnostics.didChangeAppLifecycleState(AppLifecycleState.paused);
    diagnostics.didChangeAppLifecycleState(AppLifecycleState.resumed);
    tester.binding.scheduleFrame();
    await tester.pump();
    lines.clear();
    diagnostics.didChangeAppLifecycleState(AppLifecycleState.inactive);
    diagnostics.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await tester.pump(NavigationDiagnostics.frameWindow);
    expect(lines.join(), isNot(contains('event=ui.resume_frame.')));

    diagnostics.didChangeAppLifecycleState(AppLifecycleState.inactive);
    diagnostics.didChangeAppLifecycleState(AppLifecycleState.hidden);
    diagnostics.didChangeAppLifecycleState(AppLifecycleState.paused);
    diagnostics.didChangeAppLifecycleState(AppLifecycleState.hidden);
    diagnostics.didChangeAppLifecycleState(AppLifecycleState.inactive);
    diagnostics.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await tester.pump(NavigationDiagnostics.frameWindow);
    expect(lines.join(), contains('event=ui.resume_frame.timed_out'));
  });

  testWidgets('first focus-only resume does not start a frame deadline', (
    tester,
  ) async {
    final diagnostics = NavigationDiagnostics();
    addTearDown(diagnostics.dispose);
    diagnostics.didChangeAppLifecycleState(AppLifecycleState.inactive);
    diagnostics.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await tester.pump(NavigationDiagnostics.frameWindow);
    expect(lines.join(), isNot(contains('event=ui.resume_frame.')));
  });
}
