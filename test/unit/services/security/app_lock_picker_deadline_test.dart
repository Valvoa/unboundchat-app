// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    SharedPreferences.setMockInitialValues({});
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (_) async => null,
    );
  });
  tearDown(() {
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      null,
    );
  });

  Future<_Fixture> ready(WidgetTester tester) async {
    final clock = _Clock();
    late ProviderContainer container;
    late AppLockService service;
    await tester.runAsync(() async {
      container = ProviderContainer(
        overrides: [
          appLockServiceProvider.overrideWith(
            () => AppLockService(clock: () => clock.now),
          ),
        ],
      );
      service = container.read(appLockServiceProvider.notifier);
      await (() async {
        while (!container.read(appLockServiceProvider).isResolved) {
          await Future<void>.delayed(Duration.zero);
        }
      })().timeout(const Duration(seconds: 2));
      await service.setMode(AppLockMode.biometric);
      expect(await service.unlock(biometricAuthenticated: true), isTrue);
    });
    addTearDown(container.dispose);
    return _Fixture(clock, container, service);
  }

  Future<void> advance(WidgetTester tester, _Clock clock, Duration by) async {
    clock.now = clock.now.add(by);
    await tester.pump(by);
  }

  testWidgets('one ignored picker pause cannot survive its five minute bound', (
    tester,
  ) async {
    final fixture = await ready(tester);
    final picker = Completer<void>();
    final active = fixture.service.runTrustedPlatformInteraction(
      () => picker.future,
    );
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await advance(
      tester,
      fixture.clock,
      const Duration(minutes: 5, seconds: 1),
    );
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    picker.complete();
    await active;
    expect(fixture.service.isLocked, isTrue);
  });

  testWidgets(
    'short picker completion before resume preserves only that pause',
    (tester) async {
      final fixture = await ready(tester);
      final picker = Completer<void>();
      final active = fixture.service.runTrustedPlatformInteraction(
        () => picker.future,
      );
      binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await advance(tester, fixture.clock, const Duration(seconds: 10));
      picker.complete();
      await active;
      expect(fixture.service.trustedInteractionActiveForTest, isFalse);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      expect(fixture.service.isLocked, isFalse);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      expect(fixture.service.isLocked, isTrue);
    },
  );

  testWidgets('completed picker while still away retains original deadline', (
    tester,
  ) async {
    final fixture = await ready(tester);
    final picker = Completer<void>();
    final active = fixture.service.runTrustedPlatformInteraction(
      () => picker.future,
    );
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await advance(tester, fixture.clock, const Duration(seconds: 10));
    picker.complete();
    await active;
    await advance(tester, fixture.clock, const Duration(minutes: 5));
    expect(
      fixture.service.isLocked,
      isTrue,
      reason: 'Completion cannot cancel the away-pause bound.',
    );
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    expect(fixture.service.isLocked, isTrue);
  });

  testWidgets('nested guard cannot extend an existing ignored pause deadline', (
    tester,
  ) async {
    final fixture = await ready(tester);
    final first = Completer<void>();
    final second = Completer<void>();
    final one = fixture.service.runTrustedPlatformInteraction(
      () => first.future,
    );
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await advance(tester, fixture.clock, const Duration(minutes: 2));
    final two = fixture.service.runTrustedPlatformInteraction(
      () => second.future,
    );
    first.complete();
    await one;
    await advance(
      tester,
      fixture.clock,
      const Duration(minutes: 3, seconds: 1),
    );
    expect(fixture.service.trustedInteractionActiveForTest, isTrue);
    expect(fixture.service.isLocked, isTrue);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    second.complete();
    await two;
  });

  testWidgets('expired permit measures larger lock delay from original pause', (
    tester,
  ) async {
    final fixture = await ready(tester);
    await tester.runAsync(
      () => fixture.service.setLockDelay(const Duration(minutes: 10)),
    );
    final picker = Completer<void>();
    final active = fixture.service.runTrustedPlatformInteraction(
      () => picker.future,
    );
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await advance(
      tester,
      fixture.clock,
      const Duration(minutes: 5, seconds: 1),
    );
    expect(fixture.service.isLocked, isFalse);
    await advance(tester, fixture.clock, const Duration(minutes: 5));
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    expect(fixture.service.isLocked, isTrue);
    picker.complete();
    await active;
  });

  testWidgets('dispose cancels away deadline and late picker settles safely', (
    tester,
  ) async {
    final fixture = await ready(tester);
    final picker = Completer<void>();
    final active = fixture.service.runTrustedPlatformInteraction(
      () => picker.future,
    );
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    fixture.container.dispose();
    await advance(tester, fixture.clock, const Duration(minutes: 6));
    picker.complete();
    await active;
    expect(tester.takeException(), isNull);
  });
}

class _Clock {
  DateTime now = DateTime.utc(2026, 10, 1);
}

class _Fixture {
  const _Fixture(this.clock, this.container, this.service);
  final _Clock clock;
  final ProviderContainer container;
  final AppLockService service;
}
