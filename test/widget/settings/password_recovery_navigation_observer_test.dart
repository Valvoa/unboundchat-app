// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/presentation/navigation/password_recovery_navigation_observer.dart';

import '../../helpers/password_recovery_form_fixture.dart';

class _ObservedRoute extends MaterialPageRoute<void> {
  _ObservedRoute() : super(builder: (_) => const SizedBox.shrink());

  final registered = <PopEntry<Object?>>[];
  final unregistered = <PopEntry<Object?>>[];

  @override
  Duration get transitionDuration => Duration.zero;

  @override
  Duration get reverseTransitionDuration => Duration.zero;

  @override
  void registerPopEntry(PopEntry<Object?> entry) {
    registered.add(entry);
    super.registerPopEntry(entry);
  }

  @override
  void unregisterPopEntry(PopEntry<Object?> entry) {
    unregistered.add(entry);
    super.unregisterPopEntry(entry);
  }
}

Future<NavigatorState> _mount(
  WidgetTester tester,
  PasswordRecoveryNavigationObserver observer,
  _ObservedRoute route, {
  bool retainRoot = false,
}) async {
  final key = GlobalKey<NavigatorState>();
  await tester.pumpWidget(
    MaterialApp(
      navigatorKey: key,
      navigatorObservers: [observer],
      onGenerateRoute: (_) => retainRoot
          ? MaterialPageRoute<void>(builder: (_) => const SizedBox.shrink())
          : route,
    ),
  );
  if (retainRoot) {
    unawaited(key.currentState!.push<void>(route));
    await tester.pump();
  }
  addTearDown(() async {
    observer.dispose();
    await tester.pumpWidget(const SizedBox.shrink());
  });
  return key.currentState!;
}

void main() {
  testWidgets('no recovery unregisters and retires every route notifier', (
    tester,
  ) async {
    final observer = PasswordRecoveryNavigationObserver();
    final route = _ObservedRoute();
    final form = RecoveryFormFixture();
    await _mount(tester, observer, route);
    expect(route.registered, isEmpty);
    observer.update(
      visible: true,
      owner: form,
      busy: false,
      dismiss: form.dismiss,
    );
    expect(route.registered, hasLength(1));
    expect(route.popDisposition, RoutePopDisposition.doNotPop);
    final old = route.registered.single;
    observer.update(
      visible: false,
      owner: null,
      busy: false,
      dismiss: form.dismiss,
    );
    expect(route.unregistered, [old]);
    expect(route.popDisposition, RoutePopDisposition.bubble);
    old.onPopInvokedWithResult(false, null);
    expect(form.dismissals, 0);
    expect(() => old.canPopNotifier.addListener(() {}), throwsFlutterError);
  });

  testWidgets('new opaque owner fences old entry and repeated Back', (
    tester,
  ) async {
    final observer = PasswordRecoveryNavigationObserver();
    final route = _ObservedRoute();
    final first = RecoveryFormFixture(), second = RecoveryFormFixture();
    final navigator = await _mount(tester, observer, route);
    observer.update(
      visible: true,
      owner: first,
      busy: false,
      dismiss: first.dismiss,
    );
    final old = route.registered.single;
    observer.update(
      visible: true,
      owner: second,
      busy: false,
      dismiss: second.dismiss,
    );
    old.onPopInvokedWithResult(false, null);
    expect(first.dismissals, 0);
    expect(second.dismissals, 0);
    expect(await navigator.maybePop(), isTrue);
    expect(second.dismissals, 1);
    expect(await navigator.maybePop(), isTrue);
    expect(second.dismissals, 1);
    expect(route.isCurrent, isTrue);
  });

  testWidgets(
    'actual replacement unregisters old route and fences its callback',
    (tester) async {
      final observer = PasswordRecoveryNavigationObserver();
      final route = _ObservedRoute(), replacement = _ObservedRoute();
      final form = RecoveryFormFixture();
      final navigator = await _mount(tester, observer, route, retainRoot: true);
      observer.update(
        visible: true,
        owner: form,
        busy: false,
        dismiss: form.dismiss,
      );
      final old = route.registered.single;
      final replacementSettled = navigator.pushReplacement<void, void>(
        replacement,
      );
      await tester.pump();
      await tester.pump();
      expect(route.unregistered, [old]);
      expect(replacement.registered, hasLength(1));
      old.onPopInvokedWithResult(false, null);
      expect(form.dismissals, 0);
      expect(await navigator.maybePop(), isTrue);
      expect(form.dismissals, 1);
      navigator.removeRoute(replacement);
      await tester.pump();
      await replacementSettled;
      expect(replacement.unregistered, replacement.registered);
    },
  );

  testWidgets(
    'actual removal and observer retirement restore native route ownership',
    (tester) async {
      final observer = PasswordRecoveryNavigationObserver();
      final route = _ObservedRoute(), top = _ObservedRoute();
      final form = RecoveryFormFixture();
      final navigator = await _mount(tester, observer, route);
      observer.update(
        visible: true,
        owner: form,
        busy: false,
        dismiss: form.dismiss,
      );
      final settled = navigator.push<void>(top);
      await tester.pump();
      final removed = top.registered.single;
      navigator.removeRoute(top);
      await tester.pump();
      await settled;
      expect(top.unregistered, [removed]);
      removed.onPopInvokedWithResult(false, null);
      expect(form.dismissals, 0);
      final remaining = route.registered.single;
      observer.dispose();
      expect(route.unregistered, [remaining]);
      expect(route.popDisposition, RoutePopDisposition.bubble);
      remaining.onPopInvokedWithResult(false, null);
      observer.update(
        visible: true,
        owner: form,
        busy: false,
        dismiss: form.dismiss,
      );
      expect(form.dismissals, 0);
      expect(route.registered, hasLength(1));
    },
  );
}
