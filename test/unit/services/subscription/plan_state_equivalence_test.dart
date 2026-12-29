// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';

import '../../../helpers/deployment_fixtures.dart';

// After the launch promotion AND its grace periods. Account trial/grant dates
// below are independent of that promotion.
final _now = DateTime.utc(2026, 11, 15, 12);

Map<String, dynamic> _row(Map<String, dynamic> fields) => {
  'user_id': 'plan-equivalence-account',
  'plan_id': 'free',
  'status': 'none',
  'is_pro': false,
  // Fresh production billing evidence makes free a confirmed denial rather
  // than unknown. Account trials and manual grants coexist with store-free.
  'billing_source': 'revenuecat',
  'revenuecat_environment': 'production',
  'billing_verified_at': _now.toIso8601String(),
  'revenuecat_observed_at_ms': _now.millisecondsSinceEpoch,
  ...fields,
};

final _fixtures = <String, Map<String, dynamic>>{
  'free': _row({}),
  'trial inside window': _row({
    'trial_started_at': '2026-11-10T12:00:00Z',
    'trial_expires_at': '2026-11-20T12:00:00Z',
    'trial_platform': 'supabase',
  }),
  'trial after window': _row({
    'trial_started_at': '2026-10-20T12:00:00Z',
    'trial_expires_at': '2026-11-01T12:00:00Z',
    'trial_platform': 'supabase',
  }),
  'RevenueCat Pro active': _row({
    'plan_id': 'pro_monthly',
    'status': 'active',
    'is_pro': true,
    'subscription_started_at': '2026-11-01T12:00:00Z',
    'subscription_expires_at': '2026-12-01T12:00:00Z',
    'auto_renew_enabled': true,
    'original_purchase_platform': 'play_store',
    'revenuecat_app_user_id': 'plan-equivalence-account',
    'revenuecat_product_id': 'pro_subscription:monthly-plan',
    'revenuecat_entitlement_id': 'UnboundChat Pro',
  }),
  'RevenueCat Pro renewal off': _row({
    'plan_id': 'pro_monthly',
    'status': 'cancelled',
    'is_pro': true,
    'subscription_started_at': '2026-11-01T12:00:00Z',
    'subscription_expires_at': '2026-12-01T12:00:00Z',
    'auto_renew_enabled': false,
    'original_purchase_platform': 'play_store',
    'revenuecat_app_user_id': 'plan-equivalence-account',
    'revenuecat_product_id': 'pro_subscription:monthly-plan',
    'revenuecat_entitlement_id': 'UnboundChat Pro',
  }),
  'manual grant active': _row({
    'has_promo_access': true,
    'promo_access_reason': 'friend',
    'promo_access_expires_at': '2026-11-20T12:00:00Z',
  }),
  'manual grant expired': _row({
    'has_promo_access': true,
    'promo_access_reason': 'friend',
    'promo_access_expires_at': '2026-11-01T12:00:00Z',
  }),
};

// Captured by running these fixtures on pre-removal base b50ce9aef6 in an
// isolated /tmp worktree, then rerun there with these exact assertions.
// Fields: plan, status, isPro, autoRenew, promo, verification, Pro decision,
// sync decision, effectiveProProvider, syncAccessProvider.
const _expected = {
  'free': (
    'free',
    'none',
    false,
    false,
    false,
    'serverBilling',
    'denied',
    'denied',
    false,
    false,
  ),
  'trial inside window': (
    'trial',
    'active',
    true,
    false,
    false,
    'serverBilling',
    'granted',
    'granted',
    true,
    true,
  ),
  'trial after window': (
    'free',
    'none',
    false,
    false,
    false,
    'serverBilling',
    'denied',
    'denied',
    false,
    false,
  ),
  'RevenueCat Pro active': (
    'pro_monthly',
    'active',
    true,
    true,
    false,
    'serverBilling',
    'granted',
    'granted',
    true,
    true,
  ),
  'RevenueCat Pro renewal off': (
    'pro_monthly',
    'cancelled',
    true,
    false,
    false,
    'serverBilling',
    'granted',
    'granted',
    true,
    true,
  ),
  'manual grant active': (
    'promo',
    'active',
    true,
    false,
    true,
    'serverBilling',
    'granted',
    'granted',
    true,
    true,
  ),
  'manual grant expired': (
    'free',
    'none',
    false,
    false,
    false,
    'serverBilling',
    'denied',
    'denied',
    false,
    false,
  ),
};

void main() {
  setUp(() {
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
    AppConfig.debugFossOverride = false;
    AppConfig.debugApplePureByokOverride = false;
  });
  tearDown(() {
    BackendBuildProfile.debugSelectedOverride = null;
    AppConfig.debugFossOverride = null;
    AppConfig.debugApplePureByokOverride = null;
  });

  for (final fixture in _fixtures.entries) {
    test(fixture.key, () {
      // Exercise the public server-row -> domain status -> app access seam.
      // Override only the reconciled input and clock, never access decisions.
      final status = SubscriptionStatus.fromJsonAt(fixture.value, _now);
      final container = ProviderContainer(
        overrides: [
          subscriptionStatusProvider.overrideWithValue(AsyncData(status)),
          entitlementNowProvider.overrideWithValue(() => _now),
          entitlementClockProvider.overrideWithValue(_now),
          debugProHonoredProvider.overrideWithValue(false),
        ],
      );
      addTearDown(container.dispose);
      final access = container.read(entitlementAccessProvider);
      final actual = (
        status.planId,
        status.status.name,
        status.isPro,
        status.autoRenewEnabled,
        status.hasPromoAccess,
        status.verification.name,
        access.pro.name,
        access.sync.name,
        container.read(effectiveProProvider),
        container.read(syncAccessProvider),
      );
      expect(actual, _expected[fixture.key], reason: 'base b50ce9aef6');
    });
  }
}
