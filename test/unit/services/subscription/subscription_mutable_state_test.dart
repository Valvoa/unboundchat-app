// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/services/subscription/entitlement_clock.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';

void main() {
  testWidgets(
    'entitlement timer advances the observed clock past trial expiry',
    (tester) async {
      final start = DateTime.utc(2026, 1, 1);
      var now = start;
      final expiry = start.add(const Duration(seconds: 1));
      final status = SubscriptionStatus(
        isPro: true,
        planId: 'trial',
        status: SubscriptionPlanStatus.active,
        trialExpiresAt: expiry,
      );
      final container = ProviderContainer(
        overrides: [
          subscriptionStatusProvider.overrideWith(
            (ref) => Stream.value(status),
          ),
          debugProHonoredProvider.overrideWithValue(false),
          monotonicEntitlementClockProvider.overrideWithValue(
            MonotonicEntitlementClock(
              wallNow: () => now,
              monotonicNow: () => now.difference(start),
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      final changes = <DateTime>[];
      container.listen(
        entitlementClockProvider,
        (_, next) => changes.add(next),
      );
      await tester.pump();
      expect(
        status.effectivelyProAt(container.read(entitlementClockProvider)),
        isTrue,
      );
      now = expiry.add(const Duration(milliseconds: 20));
      await tester.pump(const Duration(milliseconds: 1020));
      expect(container.read(entitlementClockProvider), now);
      expect(changes, contains(now));
      expect(
        status.effectivelyProAt(container.read(entitlementClockProvider)),
        isFalse,
      );
    },
  );

  test('downgrade delivery remains pending until acknowledged', () {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final changes = <bool>[];
    final subscription = container.listen(
      downgradeNotificationProvider,
      (_, next) => changes.add(next),
    );
    expect(container.read(downgradeNotificationProvider), isFalse);
    final notifier = container.read(downgradeNotificationProvider.notifier);
    notifier.state = true;
    notifier.state = true;
    expect(changes, [true]);
    subscription.close();
    expect(container.read(downgradeNotificationProvider), isTrue);
    notifier.state = false;
    expect(container.read(downgradeNotificationProvider), isFalse);
  });

  test('test entitlement override distinguishes no override from denied', () {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    expect(container.read(agentTestProOverrideProvider), isNull);
    final notifier = container.read(agentTestProOverrideProvider.notifier);
    notifier.state = false;
    expect(container.read(agentTestProOverrideProvider), isFalse);
    notifier.state = true;
    expect(container.read(agentTestProOverrideProvider), isTrue);
    notifier.state = null;
    expect(container.read(agentTestProOverrideProvider), isNull);
  });
}
