// SPDX-License-Identifier: MIT
import 'result.dart';

/// Store plan cadence used by the purchase UI.
enum BillingPeriod { monthly, annual, other }

/// A localized product quote. It carries no native store object.
class BillingProduct {
  /// Keeps the store's display strings and numeric price together.
  const BillingProduct(
    this.identifier,
    this.description,
    this.title,
    this.price,
    this.priceString,
    this.currencyCode, {
    this.subscriptionPeriod,
    this.hasIntroductoryPrice = false,
  });

  /// Opaque selection handle; return it unchanged to the same adapter.
  final String identifier;

  /// Store description.
  final String description;

  /// Store title.
  final String title;

  /// Price in major currency units.
  final double price;

  /// Store-localized price.
  final String priceString;

  /// ISO currency code.
  final String currencyCode;

  /// ISO subscription period, when offered.
  final String? subscriptionPeriod;

  /// Whether introductory pricing is available for this product.
  final bool hasIntroductoryPrice;
}

/// An offering selection. Native offering context stays inside the adapter.
class BillingPackage {
  /// Wraps the app-facing quote and an opaque selection handle.
  const BillingPackage(this.identifier, this.packageType, this.storeProduct);

  /// Opaque selection handle, scoped to this adapter's catalog.
  final String identifier;

  /// Plan cadence.
  final BillingPeriod packageType;

  /// Localized quote.
  final BillingProduct storeProduct;
}

/// Store namespace used to verify a paid product's provenance.
enum BillingStore { playStore, rcBilling, other }

/// The evidence needed by the host's entitlement reconciler.
class BillingEntitlement {
  /// Copies store evidence without granting hosted access.
  const BillingEntitlement({
    required this.productIdentifier,
    required this.store,
    required this.storeName,
    required this.isActive,
    required this.willRenew,
    required this.isSandbox,
    required this.originalPurchaseDate,
    this.productPlanIdentifier,
    this.storeTransactionId,
    this.expirationDate,
    this.billingIssueDetectedAt,
  });

  /// Product identifier.
  final String productIdentifier;

  /// Store transaction evidence. Never log or persist outside billing.
  final String? storeTransactionId;

  /// Base-plan identifier, when separate from the product.
  final String? productPlanIdentifier;

  /// Verified store namespace.
  final BillingStore store;

  /// Original store label for existing subscription metadata.
  final String storeName;

  /// Whether the store reports the entitlement active.
  final bool isActive;

  /// Whether renewal is enabled.
  final bool willRenew;

  /// Sandbox evidence never grants production access.
  final bool isSandbox;

  /// ISO original purchase date.
  final String originalPurchaseDate;

  /// ISO expiry date; absence does not prove paid access.
  final String? expirationDate;

  /// ISO billing issue date, if any.
  final String? billingIssueDetectedAt;
}

/// Customer evidence scoped by the host's account generation and request date.
class BillingCustomer {
  /// Copies active entitlements so callers cannot change store evidence.
  BillingCustomer({
    required Map<String, BillingEntitlement> activeEntitlements,
    required this.originalAppUserId,
    required this.requestDate,
    this.managementURL,
  }) : activeEntitlements = Map.unmodifiable(activeEntitlements);

  /// Active store evidence; never a local capability grant.
  final Map<String, BillingEntitlement> activeEntitlements;

  /// Original store identity. Never log it.
  final String originalAppUserId;

  /// ISO store request date, used to reject stale callbacks.
  final String requestDate;

  /// Private account management URL. Never log it.
  final String? managementURL;
}

/// App-owned billing outcome; no vendor exception crosses the boundary.
class BillingException implements Exception {
  /// Retains the store's stable error code and display message.
  const BillingException(this.status, {required this.code, this.message});

  /// Cancellation and unknown completion stay distinct from failure.
  final PlatformStatus status;

  /// Stable store error name, retained for existing structured logs.
  final String code;

  /// Optional store display message; never a telemetry field.
  final String? message;
  @override
  String toString() => 'BillingException($code)';
}

/// Anonymous-first billing operations. The host owns account serialization.
///
/// This complements the account-bound purchases port: the existing host must
/// inspect a persisted identity before login/logout, and fence stale callbacks.
abstract interface class BillingPort {
  /// Whether native billing exists in this distribution and platform.
  bool get supported;

  /// Enables the existing store debug logging before configuration.
  Future<void> setDebugLogLevel();

  /// Configures anonymously, preserving the store's persisted identity.
  Future<void> configure(String apiKey);

  /// Observes customer changes without changing account identity.
  void addCustomerListener(void Function(BillingCustomer) listener);

  /// Removes the exact callback installed by the host.
  void removeCustomerListener(void Function(BillingCustomer) listener);

  /// Reads the actual configured identity before account reconciliation.
  Future<String> appUserId();

  /// Links an anonymous customer or switches the configured account.
  Future<BillingCustomer> logIn(String userId);

  /// Departs the configured account and creates a fresh anonymous identity.
  Future<void> logOut();

  /// Reads detailed evidence for the configured identity.
  ///
  /// The store may answer from its own cache. [forceRefresh] discards that
  /// cache first, so the answer comes from the store's servers or fails.
  Future<BillingCustomer> customer({bool forceRefresh = false});

  /// Reads the current offering; opaque native selections stay in the adapter.
  Future<List<BillingPackage>> packages();

  /// Purchases a previously returned offering selection.
  Future<BillingCustomer> purchasePackage(BillingPackage package);

  /// Restores transactions for the current store account.
  Future<BillingCustomer> restore();

  /// Reads consumable products; tips confer no entitlement.
  Future<List<BillingProduct>> tipProducts(List<String> identifiers);

  /// Purchases a previously returned consumable selection.
  Future<void> purchaseTip(BillingProduct product);
}
