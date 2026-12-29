// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';

void main() {
  const paid = SubscriptionStatus(
    isPro: true,
    planId: 'pro_yearly',
    status: SubscriptionPlanStatus.active,
  );

  for (final entry in {
    'play_store': SubscriptionActionSource.googlePlay,
    'playStore': SubscriptionActionSource.googlePlay,
    'app_store': SubscriptionActionSource.appStore,
    'appStore': SubscriptionActionSource.appStore,
    'mac_app_store': SubscriptionActionSource.appStore,
    'macAppStore': SubscriptionActionSource.appStore,
    'rc_billing': SubscriptionActionSource.web,
    'rcBilling': SubscriptionActionSource.web,
    'stripe': SubscriptionActionSource.web,
    'paddle': SubscriptionActionSource.web,
    'web': SubscriptionActionSource.web,
    'promotional': SubscriptionActionSource.grant,
    'unknownStore': SubscriptionActionSource.unknown,
  }.entries) {
    test('billing origin recognizes ${entry.key}', () {
      expect(
        SubscriptionActionSource.fromStatus(
          paid.copyWith(originalPlatform: entry.key),
        ),
        entry.value,
      );
    });
  }

  for (final reason in ['manual_grant', 'lifetime', 'beta_tester', 'friend']) {
    test('$reason grant ignores old billing metadata', () {
      final grant = paid.copyWith(
        planId: 'promo',
        hasPromoAccess: true,
        promoAccessReason: reason,
        originalPlatform: 'play_store',
      );
      expect(
        SubscriptionActionSource.fromStatus(grant),
        SubscriptionActionSource.grant,
      );
    });
  }

  test('paid subscription with grant history keeps its store origin', () {
    expect(
      SubscriptionActionSource.fromStatus(
        paid.copyWith(
          originalPlatform: 'play_store',
          hasPromoAccess: true,
          promoAccessReason: 'manual_grant',
        ),
      ),
      SubscriptionActionSource.googlePlay,
    );
  });

  test('account trial does not inherit an old store purchase', () {
    expect(
      SubscriptionActionSource.fromStatus(
        paid.copyWith(
          planId: 'trial',
          trialPlatform: 'supabase',
          originalPlatform: 'play_store',
        ),
      ),
      SubscriptionActionSource.accountTrial,
    );
  });

  test('store-managed trial retains its store actions', () {
    expect(
      SubscriptionActionSource.fromStatus(
        paid.copyWith(
          originalPlatform: 'play_store',
          trialPlatform: 'play_store',
          trialStartedAt: DateTime.utc(2030, 1, 1),
        ),
      ),
      SubscriptionActionSource.googlePlay,
    );
  });

  for (final platform in ['play_store', 'android', 'ios', 'supabase']) {
    test('server trial started on $platform is not a store purchase', () {
      expect(
        SubscriptionActionSource.fromStatus(
          paid.copyWith(planId: 'trial', trialPlatform: platform),
        ),
        SubscriptionActionSource.accountTrial,
      );
    });
  }

  test('missing paid metadata is not guessed from the RevenueCat plan ID', () {
    expect(
      SubscriptionActionSource.fromStatus(paid),
      SubscriptionActionSource.unknown,
    );
  });
}
