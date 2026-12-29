// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/subscription/premium_features.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';

void main() {
  test(
    'authenticated Supabase trial remains Pro when RevenueCat is free',
    () async {
      final now = DateTime.utc(2026, 7, 19, 12);
      final serverTrial = SubscriptionStatus.fromJsonAt({
        'user_id': 'user-1',
        'is_pro': false,
        'plan_id': 'trial',
        'status': 'active',
        'trial_started_at': now
            .subtract(const Duration(days: 1))
            .toIso8601String(),
        'trial_expires_at': null,
        'trial_platform': 'supabase',
      }, now);
      final reconciled = SubscriptionEntitlementReconciler.reconcileAt(
        serverStatus: serverTrial,
        storeStatus: SubscriptionStatus.free(
          userId: 'user-1',
          verification: EntitlementVerification.store,
        ),
        expectedUserId: 'user-1',
        now: now,
      );
      final container = ProviderContainer(
        overrides: [
          entitlementNowProvider.overrideWithValue(() => now),
          subscriptionStatusProvider.overrideWith(
            (_) => Stream.value(reconciled),
          ),
          debugProHonoredProvider.overrideWithValue(false),
        ],
      );
      addTearDown(container.dispose);

      final ready = Completer<void>();
      final subscription = container.listen(subscriptionStatusProvider, (
        previous,
        current,
      ) {
        if (current.hasValue && !ready.isCompleted) ready.complete();
      }, fireImmediately: true);
      addTearDown(subscription.close);
      await ready.future;

      expect(container.read(effectiveProProvider), isTrue);
      expect(container.read(syncAccessProvider), isTrue);
      expect(
        container.read(featureUnlockedProvider(PremiumFeature.localBackup)),
        isTrue,
      );
      expect(
        container.read(featureUnlockedProvider(PremiumFeature.cloudSync)),
        isTrue,
      );
    },
  );
}
