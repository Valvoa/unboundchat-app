// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/subscription/revenuecat_product_catalog.dart';

void main() {
  test('maps the exact live RevenueCat catalog to Pro plans', () {
    expect(
      RevenueCatProductCatalog.canonicalProductId(
        RevenueCatProductCatalog.androidSubscriptionId,
        productPlanId: RevenueCatProductCatalog.androidMonthlyPlanId,
      ),
      RevenueCatProductCatalog.androidMonthlyProductId,
    );
    expect(
      RevenueCatProductCatalog.canonicalProductId(
        RevenueCatProductCatalog.androidSubscriptionId,
        productPlanId: RevenueCatProductCatalog.androidYearlyPlanId,
      ),
      RevenueCatProductCatalog.androidYearlyProductId,
    );
    expect(
      RevenueCatProductCatalog.planIdForCanonical(
        RevenueCatProductCatalog.androidMonthlyProductId,
      ),
      'pro_monthly',
    );
    expect(
      RevenueCatProductCatalog.planIdForCanonical(
        RevenueCatProductCatalog.androidYearlyProductId,
      ),
      'pro_yearly',
    );
    expect(
      RevenueCatProductCatalog.planIdForCanonical(
        RevenueCatProductCatalog.webYearlyProductId,
      ),
      'pro_yearly',
    );
    expect(
      RevenueCatProductCatalog.isProductForStore(
        RevenueCatProductCatalog.androidSubscriptionId,
        'play_store',
        productPlanId: RevenueCatProductCatalog.androidMonthlyPlanId,
      ),
      isTrue,
    );
    expect(
      RevenueCatProductCatalog.isProductForStore(
        RevenueCatProductCatalog.webYearlyProductId,
        'rc_billing',
      ),
      isTrue,
    );
  });

  test('rejects missing plans and every non-Pro catalog product', () {
    for (final product in [
      null,
      'unboundchat_pro_monthly',
      'unboundchat_pro_yearly',
      'monthly',
      'yearly',
      'unboundchat_tip_small',
    ]) {
      expect(
        RevenueCatProductCatalog.isProProduct(product),
        isFalse,
        reason: '$product must not grant Pro',
      );
    }
    expect(
      RevenueCatProductCatalog.isProProduct(
        RevenueCatProductCatalog.androidSubscriptionId,
      ),
      isFalse,
    );
    expect(
      RevenueCatProductCatalog.isProProduct(
        RevenueCatProductCatalog.androidSubscriptionId,
        productPlanId: 'unknown-plan',
      ),
      isFalse,
    );
    expect(
      RevenueCatProductCatalog.isProProduct(
        RevenueCatProductCatalog.webYearlyProductId,
        productPlanId: RevenueCatProductCatalog.androidYearlyPlanId,
      ),
      isFalse,
    );
    expect(
      RevenueCatProductCatalog.isProductForStore(
        RevenueCatProductCatalog.androidSubscriptionId,
        'test_store',
        productPlanId: RevenueCatProductCatalog.androidMonthlyPlanId,
      ),
      isFalse,
    );
  });
}
