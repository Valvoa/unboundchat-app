// SPDX-License-Identifier: MIT
import 'package:unbound_platform/unbound_platform.dart';

/// Exact RevenueCat products that may grant UnboundChat Pro.
///
/// Google Play CustomerInfo exposes the subscription ID and base-plan ID as
/// separate fields, while webhooks and persisted billing provenance use the
/// canonical `<subscription_id>:<base_plan_id>` catalog identifier.
abstract final class RevenueCatProductCatalog {
  static const String entitlementId = 'UnboundChat Pro';

  static const String androidSubscriptionId = 'pro_subscription';
  static const String androidMonthlyPlanId = 'monthly-plan';
  static const String androidYearlyPlanId = 'yearly-plan';

  static const String androidMonthlyProductId =
      '$androidSubscriptionId:$androidMonthlyPlanId';
  static const String androidYearlyProductId =
      '$androidSubscriptionId:$androidYearlyPlanId';
  static const String webYearlyProductId = 'pro_yearly_web';

  static String? canonicalProductId(
    String? productId, {
    String? productPlanId,
  }) {
    if (productId == androidSubscriptionId) {
      return switch (productPlanId) {
        androidMonthlyPlanId => androidMonthlyProductId,
        androidYearlyPlanId => androidYearlyProductId,
        _ => null,
      };
    }
    if (productId == androidMonthlyProductId) {
      return productPlanId == null || productPlanId == androidMonthlyPlanId
          ? productId
          : null;
    }
    if (productId == androidYearlyProductId) {
      return productPlanId == null || productPlanId == androidYearlyPlanId
          ? productId
          : null;
    }
    if (productId == webYearlyProductId) {
      return productPlanId == null ? productId : null;
    }
    return null;
  }

  static String? planIdFor(String? productId, {String? productPlanId}) {
    return planIdForCanonical(
      canonicalProductId(productId, productPlanId: productPlanId),
    );
  }

  static String? planIdForCanonical(String? productId) {
    return switch (productId) {
      androidMonthlyProductId => 'pro_monthly',
      androidYearlyProductId || webYearlyProductId => 'pro_yearly',
      _ => null,
    };
  }

  static String? expectedStoreForCanonical(String? productId) {
    return switch (productId) {
      androidMonthlyProductId || androidYearlyProductId => 'play_store',
      webYearlyProductId => 'rc_billing',
      _ => null,
    };
  }

  static bool isProductForStore(
    String? productId,
    String? store, {
    String? productPlanId,
  }) {
    final canonical = canonicalProductId(
      productId,
      productPlanId: productPlanId,
    );
    return canonical != null &&
        expectedStoreForCanonical(canonical) == store?.toLowerCase();
  }

  static bool isProProduct(String? productId, {String? productPlanId}) {
    return canonicalProductId(productId, productPlanId: productPlanId) != null;
  }
}

/// Accepts only a production catalog product in its expected store and term.
({DateTime expiresAt, String planId})? verifiedProEntitlement(
  BillingEntitlement? entitlement,
  DateTime now,
) {
  final canonicalProductId = RevenueCatProductCatalog.canonicalProductId(
    entitlement?.productIdentifier,
    productPlanId: entitlement?.productPlanIdentifier,
  );
  final planId = RevenueCatProductCatalog.planIdForCanonical(
    canonicalProductId,
  );
  final store = switch (entitlement?.store) {
    BillingStore.playStore => 'play_store',
    BillingStore.rcBilling => 'rc_billing',
    _ => null,
  };
  if (entitlement == null ||
      entitlement.isSandbox ||
      planId == null ||
      RevenueCatProductCatalog.expectedStoreForCanonical(canonicalProductId) !=
          store) {
    return null;
  }
  final expiresAt = DateTime.tryParse(entitlement.expirationDate ?? '');
  if (expiresAt == null || !expiresAt.isAfter(now)) return null;
  return (expiresAt: expiresAt, planId: planId);
}
