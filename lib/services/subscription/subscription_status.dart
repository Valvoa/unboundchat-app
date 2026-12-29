// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../../core/database/database.dart';
import '../../core/database/tables.dart';
import 'revenuecat_product_catalog.dart';

/// Billing origin for actions only; this never grants or removes Pro access.
enum SubscriptionActionSource {
  /// An account grant, including lifetime and manual promotional access.
  grant,

  /// A server-owned trial with no store subscription.
  accountTrial,

  /// A Google Play purchase, including a store-managed trial.
  googlePlay,

  /// An App Store purchase, including the Mac App Store.
  appStore,

  /// Web billing, managed through the existing desktop billing flow.
  web,

  /// Missing billing metadata, such as an offline cached paid plan.
  unknown;

  /// Reads server store names and RevenueCat SDK enum names equivalently.
  static SubscriptionActionSource fromStatus(SubscriptionStatus status) {
    // A paid plan may carry promo history too. Do not hide its store actions.
    if (status.planId == 'promo') return grant;
    // `trial_platform` records where an account trial started, not a billing
    // store. RevenueCat store trials keep their monthly/yearly paid plan ID.
    if (status.planId == 'trial') return accountTrial;
    return switch (status.originalPlatform?.toLowerCase()) {
      'play_store' || 'playstore' => googlePlay,
      'app_store' || 'appstore' || 'mac_app_store' || 'macappstore' => appStore,
      'rc_billing' || 'rcbilling' || 'stripe' || 'paddle' || 'web' => web,
      'promotional' => grant,
      _ => unknown,
    };
  }
}

/// How completely a subscription status has been verified.
enum EntitlementVerification {
  /// No usable entitlement source is currently available.
  unknown,

  /// Loaded from the local offline cache.
  cached,

  /// Refreshed from the authenticated Supabase subscription row.
  server,

  /// Refreshed by the server directly from verified RevenueCat Customer Info.
  serverBilling,

  /// Refreshed from RevenueCat or the desktop entitlement endpoint.
  store,

  /// Reconciled from fresh server and store results.
  reconciled;

  bool get hasFreshServer =>
      this == EntitlementVerification.server ||
      this == EntitlementVerification.serverBilling ||
      this == EntitlementVerification.reconciled;

  bool get hasFreshStore =>
      this == EntitlementVerification.serverBilling ||
      this == EntitlementVerification.store ||
      this == EntitlementVerification.reconciled;

  bool get canConfirmDenial =>
      this == EntitlementVerification.serverBilling ||
      this == EntitlementVerification.reconciled;
}

/// Represents the current subscription status of the user.
/// This is a domain model that can be created from various sources:
/// - RevenueCat CustomerInfo
/// - Supabase user_subscriptions table
/// - Local SubscriptionCache table
class SubscriptionStatus {
  // Grace period constants
  /// Days of grace period after expiration for general Pro features
  static const int generalGracePeriodDays = 3;

  /// Days of grace period after expiration for cloud sync specifically
  static const int syncGracePeriodDays = 7;

  static const Duration _serverNegativeFreshness = Duration(hours: 24);
  static const Duration _serverClockSkew = Duration(minutes: 5);

  /// Supabase user ID
  final String? userId;

  /// Whether user has active Pro subscription
  final bool isPro;

  /// Plan identifier: 'free', 'pro_monthly', 'pro_yearly'
  final String planId;

  /// Current status of the subscription
  final SubscriptionPlanStatus status;

  /// When the subscription expires (null for free)
  final DateTime? expiresAt;

  /// When the subscription started
  final DateTime? startedAt;

  /// Whether auto-renewal is enabled
  final bool autoRenewEnabled;

  /// Platform where subscription was originally purchased
  final String? originalPlatform;

  /// RevenueCat customer ID
  final String? revenueCatId;

  /// Promotional/override access (grants Pro without payment)
  final bool hasPromoAccess;

  /// Reason for promo access (e.g., 'beta_tester', 'lifetime', 'friend')
  final String? promoAccessReason;

  /// When promo access expires (null = never)
  final DateTime? promoAccessExpiresAt;

  /// When the free trial was started (null if never used)
  final DateTime? trialStartedAt;

  /// When the free trial expires
  final DateTime? trialExpiresAt;

  /// Platform where trial was started: 'play_store' or 'supabase'
  final String? trialPlatform;

  /// Whether the raw server row has an open-ended `free/none` trial.
  ///
  /// The server accepts a null trial expiry only when the raw plan is
  /// `trial`. This flag preserves that diagnostic classification after the
  /// entitlement fields have been canonicalized to an active trial.
  final bool hasLegacyTrialDegradation;

  /// Whether the raw server row is a RevenueCat-verified paid term that ended.
  ///
  /// Unlike [EntitlementVerification.serverBilling], this ignores how long ago
  /// the row was verified: the server gate keeps the grace period anchored on
  /// such a row's end, so reconciliation must keep that end too.
  final bool hasVerifiedExpiredPaidTerm;

  /// Whether a negative entitlement result is fresh enough to act on.
  final EntitlementVerification verification;

  /// When the underlying billing source produced this verified snapshot.
  ///
  /// This is intentionally separate from local cache/write timestamps. It is
  /// used only to order contradictory, same-account billing observations.
  final DateTime? verifiedAt;

  /// Ephemeral device Pro retained during an unconfirmed account transfer.
  /// Never imported from server JSON or disk, and grants no account sync rights.
  final bool deviceStoreOnly;

  const SubscriptionStatus({
    this.userId,
    required this.isPro,
    required this.planId,
    required this.status,
    this.expiresAt,
    this.startedAt,
    this.autoRenewEnabled = false,
    this.originalPlatform,
    this.revenueCatId,
    this.hasPromoAccess = false,
    this.promoAccessReason,
    this.promoAccessExpiresAt,
    this.trialStartedAt,
    this.trialExpiresAt,
    this.trialPlatform,
    this.hasLegacyTrialDegradation = false,
    this.hasVerifiedExpiredPaidTerm = false,
    this.verification = EntitlementVerification.unknown,
    this.verifiedAt,
    this.deviceStoreOnly = false,
  });

  /// Creates a free subscription status
  factory SubscriptionStatus.free({
    String? userId,
    EntitlementVerification verification = EntitlementVerification.unknown,
    DateTime? verifiedAt,
  }) {
    return SubscriptionStatus(
      userId: userId,
      isPro: false,
      planId: 'free',
      status: SubscriptionPlanStatus.none,
      verification: verification,
      verifiedAt: verifiedAt,
    );
  }

  /// Creates status from local cache.
  factory SubscriptionStatus.fromCache(SubscriptionCacheData cache) {
    return SubscriptionStatus.fromCacheAt(cache, DateTime.now());
  }

  /// Creates status from local cache using an injected clock.
  factory SubscriptionStatus.fromCacheAt(
    SubscriptionCacheData cache,
    DateTime now,
  ) {
    final hasPromoHistory = cache.planId == 'promo';
    final promoActive =
        hasPromoHistory &&
        cache.isPro &&
        (cache.expiresAt == null || cache.expiresAt!.isAfter(now));
    return SubscriptionStatus(
      userId: cache.userId,
      isPro: hasPromoHistory ? promoActive : cache.isPro,
      planId: cache.planId,
      status: hasPromoHistory && !promoActive
          ? SubscriptionPlanStatus.expired
          : cache.status,
      expiresAt: hasPromoHistory ? null : cache.expiresAt,
      revenueCatId: cache.revenueCatId,
      hasPromoAccess: promoActive,
      promoAccessExpiresAt: hasPromoHistory ? cache.expiresAt : null,
      trialStartedAt: cache.trialStartedAt,
      trialExpiresAt: cache.trialExpiresAt,
      verification: EntitlementVerification.cached,
    ).canonicalizedAt(now);
  }

  /// Creates status from Supabase JSON response
  factory SubscriptionStatus.fromJson(Map<String, dynamic> json) {
    return SubscriptionStatus.fromJsonAt(json, DateTime.now());
  }

  /// Creates status from Supabase JSON response using an injected clock.
  factory SubscriptionStatus.fromJsonAt(
    Map<String, dynamic> json,
    DateTime now,
  ) {
    DateTime? promoExpiresAt;
    if (json['promo_access_expires_at'] != null) {
      promoExpiresAt = DateTime.parse(
        json['promo_access_expires_at'] as String,
      );
    }

    final hasPromo = json['has_promo_access'] as bool? ?? false;
    final promoValid =
        hasPromo && (promoExpiresAt == null || promoExpiresAt.isAfter(now));
    final isPaidPro = json['is_pro'] as bool? ?? false;
    final subscriptionExpiresAt = json['subscription_expires_at'] != null
        ? DateTime.parse(json['subscription_expires_at'] as String)
        : null;

    DateTime? trialStartedAt;
    if (json['trial_started_at'] != null) {
      trialStartedAt = DateTime.parse(json['trial_started_at'] as String);
    }
    DateTime? trialExpiresAt;
    if (json['trial_expires_at'] != null) {
      trialExpiresAt = DateTime.parse(json['trial_expires_at'] as String);
    }

    final rawPlanId = json['plan_id'] as String? ?? 'free';
    final rawStatus = _parseStatus(json['status'] as String?);
    final legacyTrialShape =
        !isPaidPro &&
        !promoValid &&
        trialStartedAt != null &&
        (trialExpiresAt == null || trialExpiresAt.isAfter(now)) &&
        (rawPlanId == 'trial' || rawPlanId == 'free') &&
        rawStatus == SubscriptionPlanStatus.none;
    final canonicalPlanId = legacyTrialShape ? 'trial' : rawPlanId;
    final canonicalStatus = legacyTrialShape
        ? SubscriptionPlanStatus.active
        : rawStatus;
    // `can_user_sync()` accepts a finite future expiry regardless of plan,
    // but keeps an open-ended trial restricted to raw plan `trial`. See
    // 20260726120000_sync_gate_trust_trial_timestamps.sql.
    final hasLegacyTrialDegradation =
        legacyTrialShape && rawPlanId == 'free' && trialExpiresAt == null;
    final isTrialActive =
        canonicalPlanId == 'trial' &&
        canonicalStatus == SubscriptionPlanStatus.active &&
        (trialExpiresAt == null || trialExpiresAt.isAfter(now));
    final hasVerifiedExpiredPaidTerm = _isVerifiedExpiredPaidRow(
      json: json,
      rawPlanId: rawPlanId,
      rawStatus: rawStatus,
      isPaidPro: isPaidPro,
      expiresAt: subscriptionExpiresAt,
      now: now,
    );
    final verification = _serverVerification(
      json: json,
      rawPlanId: rawPlanId,
      rawStatus: rawStatus,
      isPaidPro: isPaidPro,
      expiresAt: subscriptionExpiresAt,
      hasVerifiedExpiredPaidTerm: hasVerifiedExpiredPaidTerm,
      now: now,
    );
    final verifiedAt = _serverBillingObservedAt(json);

    return SubscriptionStatus(
      userId: json['user_id'] as String?,
      isPro: isPaidPro || promoValid || isTrialActive,
      planId: isTrialActive && !isPaidPro && !promoValid
          ? 'trial'
          : promoValid && !isPaidPro
          ? 'promo'
          : canonicalPlanId,
      status: isTrialActive && !isPaidPro && !promoValid
          ? SubscriptionPlanStatus.active
          : promoValid && !isPaidPro
          ? SubscriptionPlanStatus.active
          : canonicalStatus,
      expiresAt: subscriptionExpiresAt,
      startedAt: json['subscription_started_at'] != null
          ? DateTime.parse(json['subscription_started_at'] as String)
          : null,
      autoRenewEnabled: json['auto_renew_enabled'] as bool? ?? false,
      originalPlatform: json['original_purchase_platform'] as String?,
      revenueCatId: json['revenuecat_app_user_id'] as String?,
      hasPromoAccess: promoValid,
      promoAccessReason: json['promo_access_reason'] as String?,
      promoAccessExpiresAt: promoExpiresAt,
      trialStartedAt: trialStartedAt,
      trialExpiresAt: trialExpiresAt,
      trialPlatform: json['trial_platform'] as String?,
      hasLegacyTrialDegradation: hasLegacyTrialDegradation,
      hasVerifiedExpiredPaidTerm: hasVerifiedExpiredPaidTerm,
      verification: verification,
      verifiedAt: verifiedAt,
    );
  }

  static DateTime? _serverBillingObservedAt(Map<String, dynamic> json) {
    final observedAtMs = json['revenuecat_observed_at_ms'];
    if (observedAtMs is int && observedAtMs > 0) {
      return DateTime.fromMillisecondsSinceEpoch(observedAtMs, isUtc: true);
    }
    return DateTime.tryParse(json['billing_verified_at'] as String? ?? '');
  }

  /// Parse status string to enum
  static SubscriptionPlanStatus _parseStatus(String? status) {
    switch (status) {
      case 'active':
        return SubscriptionPlanStatus.active;
      case 'cancelled':
        return SubscriptionPlanStatus.cancelled;
      case 'expired':
        return SubscriptionPlanStatus.expired;
      case 'grace_period':
        return SubscriptionPlanStatus.gracePeriod;
      default:
        return SubscriptionPlanStatus.none;
    }
  }

  /// When RevenueCat production billing verified the row, or null when the row
  /// has no trustworthy billing provenance.
  static DateTime? _productionBillingVerifiedAt(
    Map<String, dynamic> json,
    DateTime now,
  ) {
    final billingVerifiedAt = DateTime.tryParse(
      json['billing_verified_at'] as String? ?? '',
    );
    final observedAtMs = json['revenuecat_observed_at_ms'] as int?;
    if (json['billing_source'] != 'revenuecat' ||
        json['revenuecat_environment'] != 'production' ||
        billingVerifiedAt == null ||
        billingVerifiedAt.isAfter(now.add(_serverClockSkew)) ||
        observedAtMs == null ||
        observedAtMs <= 0) {
      return null;
    }
    return billingVerifiedAt;
  }

  /// Whether the row is a RevenueCat-verified paid term that has ended,
  /// however long ago it was verified.
  static bool _isVerifiedExpiredPaidRow({
    required Map<String, dynamic> json,
    required String rawPlanId,
    required SubscriptionPlanStatus rawStatus,
    required bool isPaidPro,
    required DateTime? expiresAt,
    required DateTime now,
  }) {
    if (isPaidPro || _productionBillingVerifiedAt(json, now) == null) {
      return false;
    }
    final productId = json['revenuecat_product_id'] as String?;
    return rawPlanId == 'free' &&
        rawStatus == SubscriptionPlanStatus.expired &&
        RevenueCatProductCatalog.planIdForCanonical(productId) != null &&
        json['revenuecat_entitlement_id'] ==
            RevenueCatProductCatalog.entitlementId &&
        expiresAt != null &&
        !expiresAt.isAfter(now);
  }

  static EntitlementVerification _serverVerification({
    required Map<String, dynamic> json,
    required String rawPlanId,
    required SubscriptionPlanStatus rawStatus,
    required bool isPaidPro,
    required DateTime? expiresAt,
    required bool hasVerifiedExpiredPaidTerm,
    required DateTime now,
  }) {
    final billingVerifiedAt = _productionBillingVerifiedAt(json, now);
    if (billingVerifiedAt == null) return EntitlementVerification.server;

    final productId = json['revenuecat_product_id'] as String?;
    final entitlementId = json['revenuecat_entitlement_id'] as String?;
    final productMatchesPlan =
        RevenueCatProductCatalog.planIdForCanonical(productId) == rawPlanId;
    final exactEntitlement =
        entitlementId == RevenueCatProductCatalog.entitlementId;

    if (isPaidPro) {
      final activeStatus =
          rawStatus == SubscriptionPlanStatus.active ||
          rawStatus == SubscriptionPlanStatus.cancelled ||
          rawStatus == SubscriptionPlanStatus.gracePeriod;
      if (productMatchesPlan &&
          exactEntitlement &&
          activeStatus &&
          expiresAt != null &&
          expiresAt.isAfter(now)) {
        return EntitlementVerification.serverBilling;
      }
      return EntitlementVerification.server;
    }

    final hasNoPaidProduct = productId == null && entitlementId == null;
    final validFreeShape =
        (rawPlanId == 'free' &&
            rawStatus == SubscriptionPlanStatus.none &&
            hasNoPaidProduct &&
            expiresAt == null) ||
        hasVerifiedExpiredPaidTerm;
    final freshNegative = !billingVerifiedAt.isBefore(
      now.subtract(_serverNegativeFreshness),
    );
    return validFreeShape && freshNegative
        ? EntitlementVerification.serverBilling
        : EntitlementVerification.server;
  }

  /// Convert status to JSON for Supabase
  Map<String, dynamic> toJson() {
    return {
      'user_id': userId,
      'is_pro': isPro,
      'plan_id': planId,
      'status': status.name,
      'subscription_expires_at': expiresAt?.toIso8601String(),
      'subscription_started_at': startedAt?.toIso8601String(),
      'auto_renew_enabled': autoRenewEnabled,
      'original_purchase_platform': originalPlatform,
      'revenuecat_app_user_id': revenueCatId,
      'trial_started_at': trialStartedAt?.toIso8601String(),
      'trial_expires_at': trialExpiresAt?.toIso8601String(),
      'trial_platform': trialPlatform,
    };
  }

  /// Convert to cache companion for database storage.
  SubscriptionCacheCompanion toCacheCompanion() {
    // A canonical promo is cached with its own end (null = open-ended), never
    // with a stale billing expiry. Paid plans and trials keep their own term,
    // so a longer paid term is never cached as a shorter promo.
    final cacheAsPromo =
        (planId == 'promo' || promoAccessExpiresAt != null) &&
        !_isPaidPlan &&
        planId != 'trial';
    return SubscriptionCacheCompanion.insert(
      userId: userId ?? '',
      isPro: Value(cacheAsPromo ? hasPromoAccess : isPro),
      planId: Value(cacheAsPromo ? 'promo' : planId),
      status: cacheAsPromo && !hasPromoAccess
          ? SubscriptionPlanStatus.expired
          : status,
      expiresAt: Value(cacheAsPromo ? promoAccessExpiresAt : expiresAt),
      lastVerifiedAt: Value(DateTime.now()),
      revenueCatId: Value(revenueCatId),
      trialStartedAt: Value(trialStartedAt),
      trialExpiresAt: Value(trialExpiresAt),
    );
  }

  /// Check if subscription is in a valid paid state
  bool get isActivePaid => isActivePaidAt(DateTime.now());

  bool get _isPaidPlan =>
      planId != 'free' && planId != 'promo' && planId != 'trial';

  /// Check if subscription is in a valid paid state at [now].
  bool isActivePaidAt(DateTime now) {
    if (!_isPaidPlan) return false;
    if (status != SubscriptionPlanStatus.active &&
        status != SubscriptionPlanStatus.cancelled &&
        status != SubscriptionPlanStatus.gracePeriod) {
      return false;
    }
    if (!isPro && status != SubscriptionPlanStatus.gracePeriod) return false;
    return expiresAt == null || expiresAt!.isAfter(now);
  }

  /// Whether an auto-renewing paid snapshot has passed its last known expiry.
  bool isLapsedAutoRenewingPaidAt(DateTime now) {
    return _isPaidPlan &&
        autoRenewEnabled &&
        expiresAt != null &&
        !expiresAt!.isAfter(now);
  }

  /// Check if subscription is expired
  bool get isExpired => status == SubscriptionPlanStatus.expired;

  /// Check if subscription is cancelled but still active
  bool get isCancelled =>
      status == SubscriptionPlanStatus.cancelled &&
      isActivePaidAt(DateTime.now());

  /// Check if in grace period (payment failed but still has access)
  bool get isInGracePeriod => status == SubscriptionPlanStatus.gracePeriod;

  /// Get days until expiration (negative if expired)
  int? get daysUntilExpiration => daysUntilExpirationAt(DateTime.now());

  /// Get days until expiration at [now] (negative if expired).
  int? daysUntilExpirationAt(DateTime now) {
    if (expiresAt == null) return null;
    return expiresAt!.difference(now).inDays;
  }

  /// Check if expiring soon (within 7 days)
  bool get isExpiringSoon {
    final days = daysUntilExpiration;
    return days != null && days >= 0 && days <= 7;
  }

  /// Normalizes legacy trial and promo cache rows into the current domain shape.
  SubscriptionStatus canonicalizedAt(DateTime now) {
    final legacyTrialShape =
        trialStartedAt != null &&
        trialExpiresAt != null &&
        trialExpiresAt!.isAfter(now) &&
        (planId == 'trial' || planId == 'free') &&
        status == SubscriptionPlanStatus.none;
    final activeTrial =
        (planId == 'trial' || legacyTrialShape) &&
        (status == SubscriptionPlanStatus.active || legacyTrialShape) &&
        (trialExpiresAt == null || trialExpiresAt!.isAfter(now));
    if (activeTrial) {
      return copyWith(
        isPro: true,
        planId: 'trial',
        status: SubscriptionPlanStatus.active,
      );
    }

    // Promo is an independent grant; rewriting a paid plan loses its term and
    // billing authority when the promotion expires or is cached.
    if (!_isPaidPlan && hasValidPromoAccessAt(now)) {
      return copyWith(
        isPro: true,
        planId: 'promo',
        status: SubscriptionPlanStatus.active,
      );
    }

    return this;
  }

  // ============ Trial Properties ============

  /// Whether the user is currently in an active free trial
  bool get isInTrial => isInTrialAt(DateTime.now());

  /// Whether the user is in an active free trial at [now].
  ///
  /// Access-control callers must pass the trusted entitlement clock rather
  /// than reading the device wall clock directly.
  bool isInTrialAt(DateTime now) {
    return planId == 'trial' &&
        status == SubscriptionPlanStatus.active &&
        (trialExpiresAt == null || trialExpiresAt!.isAfter(now));
  }

  /// Whether the user has ever used a free trial
  bool get hasUsedTrial => trialStartedAt != null;

  /// Days remaining in the free trial (null if not in trial)
  int? get trialDaysRemaining => trialDaysRemainingAt(DateTime.now());

  /// Days remaining in the free trial at [now] (null if not in trial).
  int? trialDaysRemainingAt(DateTime now) {
    if (!isInTrialAt(now) || trialExpiresAt == null) return null;
    return trialExpiresAt!.difference(now).inDays;
  }

  // ============ Grace Period Properties ============

  /// Whether promo access is valid at [now].
  bool hasValidPromoAccessAt(DateTime now) {
    return hasPromoAccess &&
        (promoAccessExpiresAt == null || promoAccessExpiresAt!.isAfter(now));
  }

  /// The end of the last grant, once every grant has ended.
  ///
  /// Access is the union of the paid term, a promo and a trial. Grace starts
  /// only when all of them have ended; an old billing expiry must not warn a
  /// user whose promo or trial still grants Pro.
  DateTime? _expirationAnchorAt(DateTime now) {
    if (isActivePaidAt(now) || hasValidPromoAccessAt(now) || isInTrialAt(now)) {
      return null;
    }
    DateTime? anchor;
    if (expiresAt != null &&
        !now.isBefore(expiresAt!) &&
        (_isPaidPlan ||
            isPro ||
            status == SubscriptionPlanStatus.expired ||
            status == SubscriptionPlanStatus.cancelled ||
            status == SubscriptionPlanStatus.gracePeriod)) {
      anchor = expiresAt;
    }

    if (promoAccessExpiresAt != null &&
        !now.isBefore(promoAccessExpiresAt!) &&
        (anchor == null || promoAccessExpiresAt!.isAfter(anchor))) {
      anchor = promoAccessExpiresAt;
    }

    return anchor;
  }

  /// Days since the user lost Pro access from ANY source.
  /// Returns null while any grant is active or without an expiration date.
  /// Returns 0 on expiration day, positive for days after.
  int? get daysSinceExpiration => daysSinceExpirationAt(DateTime.now());

  /// Days since the user lost Pro access at [now].
  int? daysSinceExpirationAt(DateTime now) {
    final anchor = _expirationAnchorAt(now);
    if (anchor == null) return null;
    return now.difference(anchor).inDays;
  }

  /// Whether the user is within the 3-day general grace period after
  /// expiration.
  /// This allows continued access to most Pro features briefly after
  /// subscription expires.
  bool get isInGeneralGracePeriod => isInGeneralGracePeriodAt(DateTime.now());

  /// Whether the user is in the 3-day general grace window at [now].
  bool isInGeneralGracePeriodAt(DateTime now) {
    final anchor = _expirationAnchorAt(now);
    if (anchor == null) return false;
    return now.isBefore(
      anchor.add(const Duration(days: generalGracePeriodDays)),
    );
  }

  /// Days remaining in the general grace period.
  /// Returns null if not in grace period.
  int? get generalGracePeriodRemaining {
    return generalGracePeriodRemainingAt(DateTime.now());
  }

  /// Days remaining in the general grace period at [now].
  int? generalGracePeriodRemainingAt(DateTime now) {
    if (!isInGeneralGracePeriodAt(now)) return null;
    final days = daysSinceExpirationAt(now);
    if (days == null) return null;
    return generalGracePeriodDays - days;
  }

  /// Whether the user is within the 7-day sync grace period after expiration.
  /// Cloud sync gets a longer grace period to avoid abrupt data sync cutoff.
  bool get isInSyncGracePeriod => isInSyncGracePeriodAt(DateTime.now());

  /// Whether the user is in the 7-day sync grace window at [now].
  bool isInSyncGracePeriodAt(DateTime now) {
    final anchor = _expirationAnchorAt(now);
    if (anchor == null) return false;
    return now.isBefore(anchor.add(const Duration(days: syncGracePeriodDays)));
  }

  /// Days remaining in the sync grace period.
  /// Returns null if not in sync grace period.
  int? get syncGracePeriodRemaining {
    return syncGracePeriodRemainingAt(DateTime.now());
  }

  /// Days remaining in the sync grace period at [now].
  int? syncGracePeriodRemainingAt(DateTime now) {
    if (!isInSyncGracePeriodAt(now)) return null;
    final days = daysSinceExpirationAt(now);
    if (days == null) return null;
    return syncGracePeriodDays - days;
  }

  /// Exact time remaining in the sync grace period.
  /// Returns null if not in sync grace period.
  /// Use this for hour-level precision on the last day.
  Duration? get syncGracePeriodTimeRemaining {
    return syncGracePeriodTimeRemainingAt(DateTime.now());
  }

  /// Exact time remaining in the sync grace period at [now].
  Duration? syncGracePeriodTimeRemainingAt(DateTime now) {
    final anchor = _expirationAnchorAt(now);
    if (anchor == null) return null;
    final gracePeriodEnd = anchor.add(
      const Duration(days: syncGracePeriodDays),
    );
    final remaining = gracePeriodEnd.difference(now);
    if (remaining.isNegative) return null;
    return remaining;
  }

  /// Whether a negative result is fresh enough for destructive downgrade work.
  bool get canConfirmEntitlementDenial =>
      canConfirmEntitlementDenialAt(DateTime.now());

  /// Whether a negative result is fresh enough at [now].
  ///
  /// A lapsed auto-renewing paid snapshot may have renewed while this client was
  /// offline, so its old expiry cannot become a destructive denial on clock
  /// progression alone. Fixed trial/promo ends, non-renewing purchases, a
  /// freshly verified server-free row, and reconciled free remain authoritative.
  bool canConfirmEntitlementDenialAt(DateTime now) {
    if (deviceStoreOnly) return false;
    if (!verification.canConfirmDenial) return false;
    if (isLapsedAutoRenewingPaidAt(now)) return false;
    return true;
  }

  /// Whether the user effectively has Pro access.
  /// True if:
  /// - Has active paid subscription (isPro && not expired)
  /// - Has valid promo access
  /// - Is in an active free trial
  /// - Is within the 3-day general grace period after expiration
  bool get effectivelyPro => effectivelyProAt(DateTime.now());

  /// Whether the user effectively has Pro access at [now].
  ///
  /// Access-control callers must pass the trusted entitlement clock rather
  /// than reading the device wall clock directly.
  bool effectivelyProAt(DateTime now) {
    if (deviceStoreOnly) return isActivePaidAt(now);
    // Active paid subscription
    if (isActivePaidAt(now)) {
      return true;
    }
    // Valid promo access
    if (hasValidPromoAccessAt(now)) return true;
    // Active free trial
    if (isInTrialAt(now)) return true;
    // Within general grace period
    if (isInGeneralGracePeriodAt(now)) return true;
    return false;
  }

  /// Whether cloud sync should be enabled.
  /// True if:
  /// - Has active paid subscription
  /// - Has valid promo access
  /// - Is in an active free trial
  /// - Is within the 7-day sync grace period after expiration
  bool get canUseSync => canUseSyncAt(DateTime.now());

  /// Whether cloud sync should be enabled at [now].
  bool canUseSyncAt(DateTime now) {
    if (deviceStoreOnly) return false;
    // Active paid subscription
    if (isActivePaidAt(now)) {
      return true;
    }
    // Valid promo access
    if (hasValidPromoAccessAt(now)) return true;
    // Active free trial
    if (isInTrialAt(now)) return true;
    // Within sync grace period (longer than general)
    if (isInSyncGracePeriodAt(now)) return true;
    return false;
  }

  /// Get display name for the plan
  String get planDisplayName {
    switch (planId) {
      case 'pro_monthly':
        return 'Pro Monthly';
      case 'pro_yearly':
        return 'Pro Yearly';
      case 'promo':
        return promoAccessReason != null
            ? 'Pro (${_formatPromoReason(promoAccessReason!)})'
            : 'Pro (Promo)';
      case 'trial':
        return 'Pro (Free Trial)';
      default:
        return 'Free';
    }
  }

  /// Format promo reason for display
  static String _formatPromoReason(String reason) {
    switch (reason) {
      case 'beta_tester':
        return 'Beta Tester';
      case 'lifetime':
        return 'Lifetime';
      case 'friend':
        return 'Friend & Family';
      case 'developer':
        return 'Developer';
      case 'reviewer':
        return 'Reviewer';
      default:
        return reason
            .replaceAll('_', ' ')
            .split(' ')
            .map(
              (word) => word.isNotEmpty
                  ? '${word[0].toUpperCase()}${word.substring(1)}'
                  : '',
            )
            .join(' ');
    }
  }

  /// Get display name for the status
  String get statusDisplayName {
    switch (status) {
      case SubscriptionPlanStatus.active:
        return 'Active';
      case SubscriptionPlanStatus.cancelled:
        return 'Cancelled';
      case SubscriptionPlanStatus.expired:
        return 'Expired';
      case SubscriptionPlanStatus.gracePeriod:
        return 'Grace Period';
      case SubscriptionPlanStatus.none:
        return 'Free';
    }
  }

  @override
  String toString() {
    return 'SubscriptionStatus(isPro: $isPro, planId: $planId, status: $status, expiresAt: $expiresAt, verification: $verification)';
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is SubscriptionStatus &&
        other.userId == userId &&
        other.isPro == isPro &&
        other.planId == planId &&
        other.status == status &&
        other.expiresAt == expiresAt &&
        other.startedAt == startedAt &&
        other.autoRenewEnabled == autoRenewEnabled &&
        other.originalPlatform == originalPlatform &&
        other.revenueCatId == revenueCatId &&
        other.hasPromoAccess == hasPromoAccess &&
        other.promoAccessReason == promoAccessReason &&
        other.promoAccessExpiresAt == promoAccessExpiresAt &&
        other.trialStartedAt == trialStartedAt &&
        other.trialExpiresAt == trialExpiresAt &&
        other.trialPlatform == trialPlatform &&
        other.hasLegacyTrialDegradation == hasLegacyTrialDegradation &&
        other.hasVerifiedExpiredPaidTerm == hasVerifiedExpiredPaidTerm &&
        other.verification == verification &&
        other.verifiedAt == verifiedAt &&
        other.deviceStoreOnly == deviceStoreOnly;
  }

  @override
  int get hashCode {
    return Object.hashAll([
      userId,
      isPro,
      planId,
      status,
      expiresAt,
      startedAt,
      autoRenewEnabled,
      originalPlatform,
      revenueCatId,
      hasPromoAccess,
      promoAccessReason,
      promoAccessExpiresAt,
      trialStartedAt,
      trialExpiresAt,
      trialPlatform,
      hasLegacyTrialDegradation,
      hasVerifiedExpiredPaidTerm,
      verification,
      verifiedAt,
      deviceStoreOnly,
    ]);
  }

  /// Create a copy with updated fields
  SubscriptionStatus copyWith({
    String? userId,
    bool? isPro,
    String? planId,
    SubscriptionPlanStatus? status,
    DateTime? expiresAt,
    DateTime? startedAt,
    bool? autoRenewEnabled,
    String? originalPlatform,
    String? revenueCatId,
    bool? hasPromoAccess,
    String? promoAccessReason,
    DateTime? promoAccessExpiresAt,
    DateTime? trialStartedAt,
    DateTime? trialExpiresAt,
    String? trialPlatform,
    bool? hasLegacyTrialDegradation,
    bool? hasVerifiedExpiredPaidTerm,
    EntitlementVerification? verification,
    DateTime? verifiedAt,
    bool? deviceStoreOnly,
  }) {
    return SubscriptionStatus(
      userId: userId ?? this.userId,
      isPro: isPro ?? this.isPro,
      planId: planId ?? this.planId,
      status: status ?? this.status,
      expiresAt: expiresAt ?? this.expiresAt,
      startedAt: startedAt ?? this.startedAt,
      autoRenewEnabled: autoRenewEnabled ?? this.autoRenewEnabled,
      originalPlatform: originalPlatform ?? this.originalPlatform,
      revenueCatId: revenueCatId ?? this.revenueCatId,
      hasPromoAccess: hasPromoAccess ?? this.hasPromoAccess,
      promoAccessReason: promoAccessReason ?? this.promoAccessReason,
      promoAccessExpiresAt: promoAccessExpiresAt ?? this.promoAccessExpiresAt,
      trialStartedAt: trialStartedAt ?? this.trialStartedAt,
      trialExpiresAt: trialExpiresAt ?? this.trialExpiresAt,
      trialPlatform: trialPlatform ?? this.trialPlatform,
      hasLegacyTrialDegradation:
          hasLegacyTrialDegradation ?? this.hasLegacyTrialDegradation,
      hasVerifiedExpiredPaidTerm:
          hasVerifiedExpiredPaidTerm ?? this.hasVerifiedExpiredPaidTerm,
      verification: verification ?? this.verification,
      verifiedAt: verifiedAt ?? this.verifiedAt,
      deviceStoreOnly: deviceStoreOnly ?? this.deviceStoreOnly,
    );
  }
}

/// Reconciles verified RevenueCat billing, server-owned grants, store state,
/// and offline cache without promoting legacy server rows into authority.
///
/// A provenance-verified server billing row can grant or deny independently
/// because it was derived from RevenueCat Customer Info by the hardened server
/// writer. Trials and promos remain server-owned. Legacy server paid/free rows
/// still require a same-account store result, and cached/source-error negatives
/// never become destructive denials.
class SubscriptionEntitlementReconciler {
  const SubscriptionEntitlementReconciler._();

  static SubscriptionStatus reconcileAt({
    SubscriptionStatus? serverStatus,
    SubscriptionStatus? storeStatus,
    SubscriptionStatus? cachedStatus,
    required String? expectedUserId,
    required DateTime now,
  }) {
    final server = serverStatus?.canonicalizedAt(now);
    final store = storeStatus?.canonicalizedAt(now);
    final cached = cachedStatus?.canonicalizedAt(now);
    final freshServer =
        server?.verification == EntitlementVerification.server ||
        server?.verification == EntitlementVerification.serverBilling;
    final freshStore = store?.verification == EntitlementVerification.store;
    final serverMatchesExpected =
        freshServer &&
        expectedUserId != null &&
        server!.userId == expectedUserId;
    final storeMatchesExpected =
        freshStore &&
        (expectedUserId == null
            ? store!.userId == null
            : store!.userId == expectedUserId);
    final freshSameAccount =
        serverMatchesExpected &&
        storeMatchesExpected &&
        server.userId != null &&
        server.userId == store.userId;
    // Account absence cannot revoke a different, still-active store purchase
    // on this device. Keep its local term without attributing it to the account
    // or enabling sync; an independently paid account still uses server rights.
    if (storeMatchesExpected &&
        store.deviceStoreOnly &&
        store.isActivePaidAt(now) &&
        !(serverMatchesExpected && server.effectivelyProAt(now))) {
      return store;
    }
    final contradictoryPaidBilling =
        freshSameAccount &&
        server.verification == EntitlementVerification.serverBilling &&
        server.isActivePaidAt(now) != store.isActivePaidAt(now);
    final serverVerifiedAt = server?.verifiedAt;
    final storeVerifiedAt = store?.verifiedAt;

    if (contradictoryPaidBilling &&
        serverVerifiedAt != null &&
        storeVerifiedAt != null &&
        serverVerifiedAt != storeVerifiedAt) {
      if (storeVerifiedAt.isAfter(serverVerifiedAt)) {
        if (store.isActivePaidAt(now)) {
          return store.copyWith(
            hasPromoAccess: server.hasPromoAccess,
            promoAccessReason: server.promoAccessReason,
            promoAccessExpiresAt: server.promoAccessExpiresAt,
            trialStartedAt: server.trialStartedAt,
            trialExpiresAt: server.trialExpiresAt,
            trialPlatform: server.trialPlatform,
            verification: EntitlementVerification.reconciled,
          );
        }
        return _unknownOrFreeFrom(
          userId: expectedUserId,
          history: server,
          verification: EntitlementVerification.reconciled,
          verifiedAt: storeVerifiedAt,
        );
      }
      return server;
    }

    if (serverMatchesExpected &&
        server.verification == EntitlementVerification.serverBilling &&
        server.isActivePaidAt(now)) {
      return server;
    }

    if (freshSameAccount &&
        server.verification != EntitlementVerification.serverBilling &&
        store.isActivePaidAt(now)) {
      return store.copyWith(
        hasPromoAccess: server.hasPromoAccess,
        promoAccessReason: server.promoAccessReason,
        promoAccessExpiresAt: server.promoAccessExpiresAt,
        trialStartedAt: server.trialStartedAt,
        trialExpiresAt: server.trialExpiresAt,
        trialPlatform: server.trialPlatform,
        verification: EntitlementVerification.reconciled,
      );
    }

    if (serverMatchesExpected && server.isInTrialAt(now)) {
      return _activeTrialFrom(
        server,
        verification: freshSameAccount
            ? EntitlementVerification.reconciled
            : server.verification,
      );
    }

    final cachedMatchesExpected =
        cached?.verification == EntitlementVerification.cached &&
        cached!.userId == expectedUserId;

    if (serverMatchesExpected && server.hasValidPromoAccessAt(now)) {
      return _activePromoFrom(
        server,
        verification: freshSameAccount
            ? EntitlementVerification.reconciled
            : server.verification,
        now: now,
        // Without a fresh store, the cache fallback below would honor this
        // paid term; a promotion must not take it away.
        cachedPaid:
            !freshSameAccount &&
                cachedMatchesExpected &&
                cached.isActivePaidAt(now)
            ? cached
            : null,
      );
    }

    if (serverMatchesExpected &&
        server.verification == EntitlementVerification.serverBilling) {
      return server;
    }

    if (freshSameAccount && store.isLapsedAutoRenewingPaidAt(now)) {
      return store.copyWith(
        hasPromoAccess: server.hasPromoAccess,
        promoAccessReason: server.promoAccessReason,
        promoAccessExpiresAt: server.promoAccessExpiresAt,
        trialStartedAt: server.trialStartedAt,
        trialExpiresAt: server.trialExpiresAt,
        trialPlatform: server.trialPlatform,
        verification: EntitlementVerification.unknown,
      );
    }

    if (freshSameAccount) {
      final free = _unknownOrFreeFrom(
        userId: expectedUserId,
        history: server,
        verification: EntitlementVerification.reconciled,
      );
      // The store cannot date an ended term, so keep the verified row's end:
      // the grace period is anchored on it, as in the server sync gate.
      if (server.hasVerifiedExpiredPaidTerm) {
        return free.copyWith(
          status: SubscriptionPlanStatus.expired,
          expiresAt: server.expiresAt,
        );
      }
      return free;
    }

    if (storeMatchesExpected && store.isActivePaidAt(now)) {
      return store.copyWith(verification: EntitlementVerification.store);
    }

    if (cachedMatchesExpected &&
        (cached.effectivelyProAt(now) || cached.canUseSyncAt(now))) {
      return cached.copyWith(verification: EntitlementVerification.cached);
    }

    final history = serverMatchesExpected
        ? server
        : cachedMatchesExpected
        ? cached
        : null;
    return _unknownOrFreeFrom(
      userId: expectedUserId,
      history: history,
      verification: EntitlementVerification.unknown,
    );
  }

  static SubscriptionStatus _activeTrialFrom(
    SubscriptionStatus server, {
    required EntitlementVerification verification,
  }) {
    return server.copyWith(
      isPro: true,
      planId: 'trial',
      status: SubscriptionPlanStatus.active,
      verification: verification,
    );
  }

  /// The union of a valid server promotion and a trusted cached paid term.
  ///
  /// Access is the union of the valid grants, so a paid term that outlasts
  /// the promotion keeps its own facts, end and cached authority, and the
  /// server adds its promotion and trial fields. Returns null when there is
  /// no active paid term of the same account, or when it does not outlast
  /// the promotion; an open-ended promotion is never outlasted.
  ///
  /// The reconciler and the cache writer share this rule, so the device
  /// cache keeps the same paid end the current session shows.
  static SubscriptionStatus? promoWithLongerCachedPaidTermAt({
    required SubscriptionStatus server,
    required SubscriptionStatus? cachedPaid,
    required DateTime now,
  }) {
    final promoEnd = server.promoAccessExpiresAt;
    if (cachedPaid == null ||
        promoEnd == null ||
        server.userId == null ||
        cachedPaid.userId != server.userId ||
        cachedPaid.verification != EntitlementVerification.cached ||
        !server.hasValidPromoAccessAt(now) ||
        !cachedPaid.isActivePaidAt(now)) {
      return null;
    }
    final paidEnd = cachedPaid.expiresAt;
    if (paidEnd != null && !paidEnd.isAfter(promoEnd)) return null;
    return cachedPaid.copyWith(
      hasPromoAccess: true,
      promoAccessReason: server.promoAccessReason,
      promoAccessExpiresAt: promoEnd,
      trialStartedAt: server.trialStartedAt,
      trialExpiresAt: server.trialExpiresAt,
      trialPlatform: server.trialPlatform,
      verification: EntitlementVerification.cached,
    );
  }

  static SubscriptionStatus _activePromoFrom(
    SubscriptionStatus server, {
    required EntitlementVerification verification,
    required DateTime now,
    SubscriptionStatus? cachedPaid,
  }) {
    // Verified billing metadata remains authoritative even when only the
    // independent promotion is currently active. Legacy paid rows still need
    // store verification and must not acquire paid authority via a promotion.
    if (server.verification == EntitlementVerification.serverBilling) {
      return server.copyWith(verification: verification);
    }
    final union = promoWithLongerCachedPaidTermAt(
      server: server,
      cachedPaid: cachedPaid,
      now: now,
    );
    if (union != null) return union;
    return SubscriptionStatus(
      userId: server.userId,
      isPro: true,
      planId: 'promo',
      status: SubscriptionPlanStatus.active,
      hasPromoAccess: true,
      promoAccessReason: server.promoAccessReason,
      promoAccessExpiresAt: server.promoAccessExpiresAt,
      verification: verification,
    );
  }

  static SubscriptionStatus _unknownOrFreeFrom({
    required String? userId,
    required SubscriptionStatus? history,
    required EntitlementVerification verification,
    DateTime? verifiedAt,
  }) {
    return SubscriptionStatus(
      userId: userId,
      isPro: false,
      planId: 'free',
      status: SubscriptionPlanStatus.none,
      revenueCatId: history?.revenueCatId,
      hasPromoAccess: history?.hasPromoAccess ?? false,
      promoAccessReason: history?.promoAccessReason,
      promoAccessExpiresAt: history?.promoAccessExpiresAt,
      trialStartedAt: history?.trialStartedAt,
      trialExpiresAt: history?.trialExpiresAt,
      trialPlatform: history?.trialPlatform,
      verification: verification,
      verifiedAt: verifiedAt,
    );
  }
}

/// Sealed union returned by [RevenueCatService.purchase].
///
/// Exactly one of [PurchaseSuccess], [PurchaseFailure], or
/// [PurchaseCancelled] — callers should `switch` on the result to
/// branch (the analyzer enforces exhaustiveness because the type is
/// sealed). The "App" prefix exists to avoid colliding with the
/// `PurchaseResult` symbol from the `purchases_flutter` package.
sealed class AppPurchaseResult {
  const AppPurchaseResult();
}

/// Purchase was successful
class PurchaseSuccess extends AppPurchaseResult {
  final SubscriptionStatus status;
  const PurchaseSuccess(this.status);
}

/// Purchase failed
class PurchaseFailure extends AppPurchaseResult {
  static const String identityChangedErrorCode =
      'subscription_identity_changed';
  static const String nothingToRestoreErrorCode =
      'subscription_nothing_to_restore';

  final String message;
  final String? errorCode;
  const PurchaseFailure(this.message, {this.errorCode});

  const PurchaseFailure.identityChanged()
    : message = '',
      errorCode = identityChangedErrorCode;

  const PurchaseFailure.nothingToRestore()
    : message = 'No purchases found to restore',
      errorCode = nothingToRestoreErrorCode;
}

/// Purchase was cancelled by user
class PurchaseCancelled extends AppPurchaseResult {
  const PurchaseCancelled();
}
