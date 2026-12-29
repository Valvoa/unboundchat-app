// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/services/subscription/downgrade_handler.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';

class _FakeDowngradeHandler extends DowngradeHandler {
  _FakeDowngradeHandler(super.ref);

  int calls = 0;

  @override
  Future<void> handleDowngrade() async {
    calls++;
  }
}

User _user(String id) {
  return User(
    id: id,
    appMetadata: const {},
    userMetadata: const {},
    aud: 'authenticated',
    createdAt: DateTime.utc(2026, 7, 19).toIso8601String(),
  );
}

void main() {
  const granted = EntitlementAccessState(
    pro: EntitlementDecision.granted,
    sync: EntitlementDecision.granted,
  );
  const denied = EntitlementAccessState(
    pro: EntitlementDecision.denied,
    sync: EntitlementDecision.denied,
  );
  const unknown = EntitlementAccessState(
    pro: EntitlementDecision.unknown,
    sync: EntitlementDecision.unknown,
  );

  test(
    'account switch does not look like the previous user lost Pro',
    () async {
      final userState = StateProvider<User?>((_) => _user('user-a'));
      final accessState = StateProvider<EntitlementAccessState>((_) => granted);
      late _FakeDowngradeHandler handler;
      final container = ProviderContainer(
        overrides: [
          currentUserProvider.overrideWith((ref) => ref.watch(userState)),
          entitlementAccessProvider.overrideWith(
            (ref) => ref.watch(accessState),
          ),
          downgradeHandlerProvider.overrideWith((ref) {
            handler = _FakeDowngradeHandler(ref);
            return handler;
          }),
        ],
      );
      addTearDown(container.dispose);
      container.read(proDowngradeListenerProvider);
      container.read(downgradeHandlerProvider);
      await Future<void>.delayed(Duration.zero);

      container.read(userState.notifier).state = null;
      await Future<void>.delayed(Duration.zero);
      container.read(accessState.notifier).state = unknown;
      await Future<void>.delayed(Duration.zero);
      container.read(userState.notifier).state = _user('user-b');
      await Future<void>.delayed(Duration.zero);
      container.read(accessState.notifier).state = denied;
      await Future<void>.delayed(Duration.zero);

      expect(handler.calls, 0);
    },
  );

  test('verified loss within one account triggers exactly once', () async {
    final userState = StateProvider<User?>((_) => _user('user-a'));
    final accessState = StateProvider<EntitlementAccessState>((_) => granted);
    late _FakeDowngradeHandler handler;
    final container = ProviderContainer(
      overrides: [
        currentUserProvider.overrideWith((ref) => ref.watch(userState)),
        entitlementAccessProvider.overrideWith((ref) => ref.watch(accessState)),
        downgradeHandlerProvider.overrideWith((ref) {
          handler = _FakeDowngradeHandler(ref);
          return handler;
        }),
      ],
    );
    addTearDown(container.dispose);
    final listener = container.listen<void>(
      proDowngradeListenerProvider,
      (previous, current) {},
      fireImmediately: true,
    );
    addTearDown(listener.close);
    container.read(downgradeHandlerProvider);
    await Future<void>.delayed(Duration.zero);

    container.read(accessState.notifier).state = unknown;
    await Future<void>.delayed(Duration.zero);
    container.read(accessState.notifier).state = granted;
    await Future<void>.delayed(Duration.zero);
    container.read(accessState.notifier).state = denied;
    await Future<void>.delayed(Duration.zero);
    container.read(accessState.notifier).state = denied;
    await Future<void>.delayed(Duration.zero);

    expect(handler.calls, 1);
  });

  test(
    'exact trial expiry triggers one same-account destructive transition',
    () async {
      final expiry = DateTime.utc(2030, 8, 1, 12);
      final nowState = StateProvider<DateTime>(
        (_) => expiry.subtract(const Duration(days: 1)),
      );
      final status = SubscriptionStatus(
        userId: 'user-a',
        isPro: true,
        planId: 'trial',
        status: SubscriptionPlanStatus.active,
        trialStartedAt: expiry.subtract(const Duration(days: 1)),
        trialExpiresAt: expiry,
        verification: EntitlementVerification.reconciled,
      );
      late _FakeDowngradeHandler handler;
      final container = ProviderContainer(
        overrides: [
          currentUserProvider.overrideWithValue(_user('user-a')),
          entitlementNowProvider.overrideWith((ref) {
            final current = ref.watch(nowState);
            return () => current;
          }),
          subscriptionStatusProvider.overrideWith((_) => Stream.value(status)),
          debugProHonoredProvider.overrideWithValue(false),
          downgradeHandlerProvider.overrideWith((ref) {
            handler = _FakeDowngradeHandler(ref);
            return handler;
          }),
        ],
      );
      addTearDown(container.dispose);
      final statusReady = Completer<void>();
      final statusListener = container.listen(subscriptionStatusProvider, (
        previous,
        current,
      ) {
        if (current.hasValue && !statusReady.isCompleted) {
          statusReady.complete();
        }
      }, fireImmediately: true);
      addTearDown(statusListener.close);
      await statusReady.future;
      expect(
        container.read(entitlementAccessProvider).pro,
        EntitlementDecision.granted,
      );
      final listener = container.listen<void>(
        proDowngradeListenerProvider,
        (previous, current) {},
        fireImmediately: true,
      );
      addTearDown(listener.close);
      container.read(downgradeHandlerProvider);

      container.read(nowState.notifier).state = expiry;
      await pumpEventQueue();

      expect(
        container.read(entitlementAccessProvider).pro,
        EntitlementDecision.denied,
      );
      expect(handler.calls, 1);

      container.read(nowState.notifier).state = expiry.add(
        const Duration(microseconds: 1),
      );
      await pumpEventQueue();

      expect(handler.calls, 1);
    },
  );

  test('stale auto-renewing paid expiry never triggers downgrade', () async {
    final expiry = DateTime.utc(2030, 8, 1, 12);
    final nowState = StateProvider<DateTime>(
      (_) => expiry.subtract(const Duration(days: 1)),
    );
    final status = SubscriptionStatus(
      userId: 'user-a',
      isPro: true,
      planId: 'pro_monthly',
      status: SubscriptionPlanStatus.active,
      expiresAt: expiry,
      autoRenewEnabled: true,
      verification: EntitlementVerification.reconciled,
    );
    late _FakeDowngradeHandler handler;
    final container = ProviderContainer(
      overrides: [
        currentUserProvider.overrideWithValue(_user('user-a')),
        entitlementNowProvider.overrideWith((ref) {
          final current = ref.watch(nowState);
          return () => current;
        }),
        subscriptionStatusProvider.overrideWith((_) => Stream.value(status)),
        debugProHonoredProvider.overrideWithValue(false),
        downgradeHandlerProvider.overrideWith((ref) {
          handler = _FakeDowngradeHandler(ref);
          return handler;
        }),
      ],
    );
    addTearDown(container.dispose);
    final statusReady = Completer<void>();
    final statusListener = container.listen(subscriptionStatusProvider, (
      previous,
      current,
    ) {
      if (current.hasValue && !statusReady.isCompleted) {
        statusReady.complete();
      }
    }, fireImmediately: true);
    addTearDown(statusListener.close);
    await statusReady.future;
    final listener = container.listen<void>(
      proDowngradeListenerProvider,
      (previous, current) {},
      fireImmediately: true,
    );
    addTearDown(listener.close);
    container.read(downgradeHandlerProvider);

    container.read(nowState.notifier).state = expiry.add(
      const Duration(days: 4),
    );
    await pumpEventQueue();

    expect(
      container.read(entitlementAccessProvider).pro,
      EntitlementDecision.unknown,
    );
    expect(handler.calls, 0);
  });
}
