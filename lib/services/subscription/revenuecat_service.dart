// SPDX-License-Identifier: MIT
import '../../core/config/backend_build_profile.dart';

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/async/bounded.dart';
import '../../core/config/interaction_budgets.dart';
import '../../core/config/app_config.dart';
import '../../core/database/tables.dart';
import '../../core/errors/exceptions.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'revenuecat_product_catalog.dart';
import 'revenuecat_types.dart';
import 'subscription_status.dart';
import 'subscription_diagnostics.dart';

export 'revenuecat_types.dart';

enum _RevenueCatIdentityLookupPhase { publicQuery, initialReconcile, preLogout }

enum _RevenueCatExpectedIdentityState { authenticated, anonymous }

enum _RevenueCatSdkState { configured }

/// Service for RevenueCat integration.
/// Handles subscription purchases, status checks, and customer management.
///
/// New purchases require an account and its settled Supabase UUID identity.
/// Legacy anonymous customers remain readable/restorable while account linking
/// is pending; existing entitlements never depend on starting another purchase.
class RevenueCatService {
  /// RevenueCat API key for Android (Play Store)
  static String get _apiKeyAndroid =>
      BackendBuildProfile.selected.revenueCatAndroidApiKey;

  /// RevenueCat API key for Apple platforms (App Store).
  /// iOS and macOS share the profile's bundle ID and one App Store record.
  /// One RevenueCat key covers both, including Tip Jar consumable IAPs.
  static String get _apiKeyApple =>
      BackendBuildProfile.selected.revenueCatAppleApiKey;

  /// Canonical RevenueCat catalog identifiers persisted by the server.
  static const String proAndroidSubscriptionId =
      RevenueCatProductCatalog.androidSubscriptionId;
  static const String proAndroidMonthlyPlanId =
      RevenueCatProductCatalog.androidMonthlyPlanId;
  static const String proAndroidYearlyPlanId =
      RevenueCatProductCatalog.androidYearlyPlanId;
  static const String proMonthlyProductId =
      RevenueCatProductCatalog.androidMonthlyProductId;
  static const String proYearlyProductId =
      RevenueCatProductCatalog.androidYearlyProductId;
  static const String proWebYearlyProductId =
      RevenueCatProductCatalog.webYearlyProductId;

  /// Whether the exact RevenueCat product/base-plan pair grants Pro.
  static bool isProProductId(String? productId, {String? productPlanId}) {
    return RevenueCatProductCatalog.isProProduct(
      productId,
      productPlanId: productPlanId,
    );
  }

  static String? planIdForProProduct(
    String? productId, {
    String? productPlanId,
  }) {
    return RevenueCatProductCatalog.planIdFor(
      productId,
      productPlanId: productPlanId,
    );
  }

  static bool isProProductForStore(
    String? productId,
    String? store, {
    String? productPlanId,
  }) {
    return RevenueCatProductCatalog.isProductForStore(
      productId,
      store,
      productPlanId: productPlanId,
    );
  }

  /// Product identifiers for the Apple Tip Jar (consumable IAPs).
  /// The app is free; tips unlock no features.
  static const String tipSmallProductId = 'unboundchat_tip_small';
  static const String tipMediumProductId = 'unboundchat_tip_medium';
  static const String tipLargeProductId = 'unboundchat_tip_large';

  static const List<String> tipJarProductIds = [
    tipSmallProductId,
    tipMediumProductId,
    tipLargeProductId,
  ];

  /// Entitlement identifier for Pro access
  static const String proEntitlementId = RevenueCatProductCatalog.entitlementId;

  final SupabaseClient _supabase;

  /// Stream controller for subscription status updates
  final _statusController = StreamController<SubscriptionStatus>.broadcast();

  /// Stream of subscription status changes
  Stream<SubscriptionStatus> get statusStream => _statusController.stream;

  /// Current customer info cached from RevenueCat
  BillingCustomer? _customerInfo;

  /// Whether the service has been initialized
  bool _isInitialized = false;
  Future<void>? _initializeFuture;
  bool _disposed = false;
  int _setupGeneration = 0;
  RevenueCatIdentityLookup? _initialIdentityLookup;

  /// Whether `Purchases.configure(...)` was actually called. False when this
  /// platform has no store SDK or its API key is missing. Calling any
  /// `Purchases.*` method without configuration raises a fatal Swift error,
  /// so call sites must check this before talking to the SDK.
  bool _isSdkConfigured = false;

  /// Whether RevenueCat's StoreKit/Play SDK is actually configured for use.
  /// Returns false when the platform has no store SDK or its key is missing;
  /// downstream features should degrade gracefully.
  bool get isSdkConfigured => _isSdkConfigured;

  /// Returns the `purchases_flutter` key for a supported store platform.
  ///
  /// Windows and other desktop platforms return null because that SDK has no
  /// Windows store implementation. Windows purchases use
  /// `DesktopSubscriptionService` and RevenueCat Web Billing instead.
  @protected
  String? get storeApiKey => storeApiKeyForPlatform(defaultTargetPlatform);

  /// Pure platform mapping used by [storeApiKey] and platform unit tests.
  @visibleForTesting
  static String? storeApiKeyForPlatform(TargetPlatform platform) {
    return switch (platform) {
      TargetPlatform.android => _apiKeyAndroid,
      TargetPlatform.iOS || TargetPlatform.macOS => _apiKeyApple,
      _ => null,
    };
  }

  /// Whether subscription is linked to a Supabase account
  bool _isLinkedToAccount = false;
  String? _linkedUserId;
  String? _expectedUserId;
  bool _allowAnonymousCustomerInfo = true;
  int _authGeneration = 0;
  ({
    AuthChangeEvent event,
    String? userId,
    int generation,
    _RevenueCatExpectedIdentityState previousExpectedState,
  })?
  _preparedAuthTransition;
  Future<void> _authTransition = Future<void>.value();
  DateTime? _minimumCustomerInfoRequestDate;
  late final void Function(BillingCustomer) _customerInfoUpdateListener;

  /// Native billing boundary; injectable without a store SDK in tests.
  final BillingPort billing;
  bool _customerInfoListenerRegistered = false;

  RevenueCatService(
    this._supabase, {
    BillingPort? billing,
    this.onPurchaseOrRestore,
  }) : billing = billing ?? platformBilling {
    _expectedUserId = _supabase.auth.currentUser?.id;
    _allowAnonymousCustomerInfo = _expectedUserId == null;
    _customerInfoUpdateListener = handleCustomerInfoUpdate;
  }

  final Future<void> Function()? onPurchaseOrRestore;

  Future<void> _refreshCloudAfterStoreChange() async {
    try {
      await onPurchaseOrRestore?.call();
    } on Object catch (error) {
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.subscriptionCloudRefreshTimedOut
            : LogEvents.subscriptionCloudRefreshDegraded,
        fields: {
          'reason': LogValue.token('store_refresh'),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
        },
      );
    }
  }

  /// Whether subscription is currently linked to a user account.
  /// When linked, subscriptions sync across devices.
  bool _purchaseOwnershipConfirmed = false;
  DeviceProPurchase? _deviceProPurchase;
  BillingCustomer? _retainedDeviceCustomer;
  bool _deviceRetentionObserved = false;
  Object? _identitySettleError;
  bool get isLinkedToAccount => _purchaseOwnershipConfirmed;

  /// Settles identity for checkout, without claiming purchase ownership.
  bool get isAccountIdentitySettled => _isLinkedToAccount;

  @protected
  Duration get purchaseLinkBudget => InteractionBudgets.network;
  @protected
  Duration get purchaseLinkPollDelay => const Duration(seconds: 2);

  Future<void> captureDeviceProPurchase() async {
    if (!await ensureSdkReadyForOperation('capture purchase')) return;
    final customer = await getCustomerInfoFromSdk();
    if (verifiedProEntitlement(
          customer.activeEntitlements[proEntitlementId],
          DateTime.now(),
        ) !=
        null) {
      _retainedDeviceCustomer = customer;
      _deviceRetentionObserved = false;
    }
    _rememberDevicePurchase(customer, sourceId: await getAppUserIdFromSdk());
  }

  void _rememberDevicePurchase(BillingCustomer customer, {String? sourceId}) {
    final entitlement = customer.activeEntitlements[proEntitlementId];
    final product = RevenueCatProductCatalog.canonicalProductId(
      entitlement?.productIdentifier,
      productPlanId: entitlement?.productPlanIdentifier,
    );
    final transaction = entitlement?.storeTransactionId;
    if (product != null &&
        transaction != null &&
        transaction.isNotEmpty &&
        entitlement!.isActive &&
        !entitlement.isSandbox &&
        entitlement.store == BillingStore.playStore) {
      _deviceProPurchase = DeviceProPurchase(
        product,
        transaction,
        sourceId ?? customer.originalAppUserId,
      );
    }
  }

  Future<bool> linkToAccount([String? requestedUserId]) async =>
      await linkPurchaseToAccount(requestedUserId) == PurchaseLinkResult.done;

  Future<PurchaseLinkResult> linkPurchaseToAccount([
    String? requestedUserId,
  ]) async {
    final userId = requestedUserId ?? _supabase.auth.currentUser?.id;
    final watch = Stopwatch()..start();
    _purchaseOwnershipConfirmed = false;
    AppLogger.instance.event(LogEvents.subscriptionLinkStarted);
    var retired = false;
    try {
      return await bounded(
        () async {
          if (userId == null) {
            throw StateError('account_required');
          }
          final purchase = _deviceProPurchase;
          if (!await settleAccountIdentity(userId)) {
            final error = _identitySettleError;
            if (error is TimeoutException ||
                error is BillingException &&
                    error.status == PlatformStatus.timedOut) {
              throw TimeoutException('identity_unknown');
            }
            throw StateError('identity_unsettled');
          }
          final generation = _authGeneration;
          // Never substitute the destination account's purchase for the one
          // captured on this device before the identity transition.
          if (purchase == null) {
            throw TimeoutException('purchase_evidence_unknown');
          }
          for (var attempt = 0; attempt < 3; attempt++) {
            final result = await confirmPurchaseOwnership(userId, purchase);
            if (retired || !_isCurrentAuthGeneration(generation, userId)) {
              throw TimeoutException('identity_changed');
            }
            if (result == PurchaseLinkResult.done) {
              _purchaseOwnershipConfirmed = true;
              AppLogger.instance.event(
                LogEvents.subscriptionLinkOk,
                fields: {'elapsedMs': LogValue.elapsed(watch.elapsed)},
              );
              return result;
            }
            if (result == PurchaseLinkResult.otherAccount) {
              AppLogger.instance.event(
                LogEvents.subscriptionLinkBlocked,
                fields: {
                  'errorCode': LogValue.errorCode(
                    AppErrorCode.subscriptionPurchaseOtherAccount,
                  ),
                  'errorRuntimeType': LogValue.errorType(null),
                  'elapsedMs': LogValue.elapsed(watch.elapsed),
                },
              );
              return result;
            }
            if (attempt < 2) await Future<void>.delayed(purchaseLinkPollDelay);
          }
          throw TimeoutException('ownership_pending');
        }(),
        within: purchaseLinkBudget,
        onTimeout: LogEvents.subscriptionLinkTimedOut,
        // The domain boundary below owns every terminal diagnostic.
        reportError: (error, elapsed) => retired = true,
      );
    } catch (error) {
      final unknown =
          error is TimeoutException ||
          error is FunctionException &&
              (error.status == 429 || error.status >= 500);
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.subscriptionLinkTimedOut
            : unknown
            ? LogEvents.subscriptionServerRefreshDegraded
            : LogEvents.subscriptionLinkFailed,
        fields: {
          'phase': LogValue.token('purchase_ownership'),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(
            unknown
                ? AppErrorCode.subscriptionPurchaseOwnershipUnknown
                : AppErrorCode.subscriptionPurchaseLinkFailed,
          ),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
      );
      return unknown ? PurchaseLinkResult.unknown : PurchaseLinkResult.failed;
    } finally {
      retired = true;
    }
  }

  @protected
  Future<PurchaseLinkResult> confirmPurchaseOwnership(
    String userId,
    DeviceProPurchase purchase,
  ) async {
    final response = await _supabase.functions.invoke(
      'sync-subscription',
      body: {
        'product_id': purchase.productId,
        'store_transaction_id': purchase.transactionId,
        'source_app_user_id': purchase.sourceId,
      },
    );
    final data = response.data;
    if (data is! Map) return PurchaseLinkResult.unknown;
    final ownership = data['ownership'];
    if (ownership is! Map ||
        ownership['account_id'] != userId ||
        ownership['store_transaction_id'] != purchase.transactionId) {
      return PurchaseLinkResult.unknown;
    }
    return switch (ownership['state']) {
      'confirmed' => PurchaseLinkResult.done,
      'other_account' => PurchaseLinkResult.otherAccount,
      _ => PurchaseLinkResult.unknown,
    };
  }

  /// Get the current RevenueCat identity without conflating lookup failure
  /// with a genuine anonymous customer.
  Future<RevenueCatIdentityLookup> getAppUserId() async {
    final initialization = _initializeFuture;
    final initializationWasNeeded = !_isInitialized || initialization != null;
    if (initialization != null) await initialization;
    if (!await ensureSdkReadyForOperation('get app user id')) {
      return RevenueCatIdentityLookup.unknown;
    }
    if (initializationWasNeeded &&
        _initialIdentityLookup?.state == RevenueCatIdentityState.unknown) {
      return _initialIdentityLookup!;
    }
    return _lookupAppUserIdFromConfiguredSdk(
      phase: _RevenueCatIdentityLookupPhase.publicQuery,
      expectedState: _expectedIdentityState,
    );
  }

  /// Whether the current RevenueCat identity is anonymous.
  ///
  /// Null means the identity could not be determined.
  Future<bool?> get isAnonymous async {
    final identity = await getAppUserId();
    return identity.isAnonymous;
  }

  /// Initialize RevenueCat SDK.
  /// Auth lifecycle wiring links an authenticated Supabase user automatically.
  Future<void> initialize() async {
    if (_disposed) return;
    final existing = _initializeFuture;
    if (existing != null) return existing;
    if (_isInitialized) {
      AppLogger.instance.event(
        LogEvents.subscriptionRevenueCatInitializeTrace,
        fields: {'phase': LogValue.token('already_initialized')},
      );
      return;
    }
    _initializeFuture = _initializeSdk(++_setupGeneration);
    try {
      await _initializeFuture;
    } finally {
      _initializeFuture = null;
    }
  }

  bool _isCurrentSetup(int generation) {
    if (!_disposed && generation == _setupGeneration) return true;
    AppLogger.instance.event(
      LogEvents.subscriptionRevenueCatInitializeBlocked,
      fields: {
        'reason': LogValue.token('setup_superseded'),
        'errorCode': LogValue.errorCode(AppErrorCode.subscriptionReadCancelled),
      },
    );
    return false;
  }

  Future<void> _initializeSdk(int generation) async {
    _initialIdentityLookup = null;
    try {
      if (!AppConfig.kRevenueCatEnabled) {
        AppLogger.instance.event(
          LogEvents.subscriptionRevenueCatInitializeBlocked,
          fields: {'reason': LogValue.token('profile_disabled')},
        );
        _isInitialized = true;
        return;
      }
      final apiKey = storeApiKey;
      if (apiKey == null) {
        AppLogger.instance.event(
          LogEvents.subscriptionRevenueCatInitializeBlocked,
          fields: {'reason': LogValue.token('store_sdk_unavailable')},
        );
        _isInitialized = true;
        return;
      }

      if (apiKey.isEmpty || apiKey.startsWith('YOUR_')) {
        AppLogger.instance.event(
          LogEvents.subscriptionRevenueCatInitializeBlocked,
          fields: {'reason': LogValue.token('api_key_missing')},
        );
        _isInitialized = true;
        return;
      }

      // Configure RevenueCat (starts with anonymous user)
      // Enable debug logs in debug mode
      if (!_isSdkConfigured) {
        await setSdkLogLevel();
        if (!_isCurrentSetup(generation)) return;
        await configureSdk(apiKey);
        if (!_isCurrentSetup(generation)) return;
        _isSdkConfigured = true;
      }
      AppLogger.instance.event(
        LogEvents.subscriptionRevenueCatInitializeOk,
        fields: {'identity': LogValue.token('anonymous')},
      );

      // Check if we're already linked (e.g., from a previous session).
      final currentUserId = _supabase.auth.currentUser?.id;
      await reconcileInitialSdkIdentityFromSdk(currentUserId);
      if (!_isCurrentSetup(generation)) return;

      addCustomerInfoUpdateListener(_customerInfoUpdateListener);
      _customerInfoListenerRegistered = true;
      if (!_isCurrentSetup(generation)) {
        billing.removeCustomerListener(_customerInfoUpdateListener);
        _customerInfoListenerRegistered = false;
        return;
      }
      _isInitialized = true;

      // Get initial customer info only after the exact SDK identity is known.
      // This setup already owns readiness; awaiting its own single-flight
      // future here would deadlock the first customer read.
      if (_customerInfo == null) {
        await _refreshCustomerInfoForGeneration(
          _authGeneration,
          _expectedUserId,
          sdkReady: true,
        );
      }
    } catch (e, stackTrace) {
      final diagnostic = subscriptionStoreDiagnostic(e);
      AppLogger.instance.event(
        LogEvents.subscriptionRevenueCatInitializeFailed,
        fields: diagnostic.fields,
        stackTrace: stackTrace,
      );
      // An explicit operation may make one further single-flight attempt.
      // There is no timer or background retry loop for setup failures.
      _isInitialized = false;
    }
  }

  Future<bool> _ensureSdkReady(String operation) async {
    if (!_disposed && (!_isInitialized || _initializeFuture != null)) {
      await initialize();
    }
    if (!_disposed && _isSdkConfigured && _isInitialized) return true;

    AppLogger.instance.event(
      LogEvents.subscriptionRevenueCatOperationTrace,
      fields: {
        'operation': LogValue.token(operation),
        'reason': LogValue.token('sdk_not_configured'),
      },
    );
    return false;
  }

  @protected
  Future<void> setSdkLogLevel() => billing.setDebugLogLevel();

  @protected
  Future<void> configureSdk(String apiKey) => billing.configure(apiKey);

  @protected
  void addCustomerInfoUpdateListener(void Function(BillingCustomer) listener) {
    billing.addCustomerListener(listener);
  }

  /// Test seams for serialized RevenueCat identity operations.
  @protected
  Future<bool> ensureSdkReadyForOperation(String operation) {
    return _ensureSdkReady(operation);
  }

  @protected
  Future<BillingCustomer> logInCustomer(String userId) async {
    return billing.logIn(userId);
  }

  @protected
  Future<void> logOutCustomer() => billing.logOut();

  @protected
  Future<BillingCustomer> getCustomerInfoFromSdk([bool forceRefresh = false]) =>
      billing.customer(forceRefresh: forceRefresh);

  @protected
  Future<BillingCustomer> purchasePackageFromSdk(BillingPackage package) async {
    return billing.purchasePackage(package);
  }

  @protected
  Future<BillingCustomer> restorePurchasesFromSdk() => billing.restore();

  @protected
  Future<String> getAppUserIdFromSdk() => billing.appUserId();

  @protected
  Future<void> reconcileInitialSdkIdentityFromSdk(String? currentUserId) async {
    final generation = _authGeneration;
    final identity = await _lookupAppUserIdFromConfiguredSdk(
      phase: _RevenueCatIdentityLookupPhase.initialReconcile,
      expectedState: _expectedStateForUserId(currentUserId),
    );
    if (_disposed || generation != _authGeneration) return;
    _initialIdentityLookup = identity;
    await reconcileInitialSdkIdentity(identity, currentUserId);
  }

  @protected
  Future<void> reconcileInitialSdkIdentity(
    RevenueCatIdentityLookup identity,
    String? currentUserId,
  ) async {
    if (_disposed) return;
    if (identity.state == RevenueCatIdentityState.unknown) return;
    final appUserId = identity.appUserId!;
    if (currentUserId != null && appUserId == currentUserId) {
      _isLinkedToAccount = true;
      _linkedUserId = currentUserId;
      AppLogger.instance.event(
        LogEvents.subscriptionIdentityReconcileTrace,
        fields: {'phase': LogValue.token('already_linked')},
      );
      return;
    }
    if (currentUserId != null ||
        identity.state == RevenueCatIdentityState.anonymous) {
      return;
    }

    final generation = _authGeneration;
    _allowAnonymousCustomerInfo = false;
    try {
      await logOutCustomer();
      await _establishAnonymousCustomerForGeneration(generation);
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.subscriptionIdentityReconcileFailed,
        fields: {'phase': LogValue.token('reset_stale')},
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      if (_isCurrentAuthGeneration(generation, null)) {
        _publishUnknownForExpectedIdentity();
      }
    }
  }

  /// Settle the SDK account identity; this proves no store ownership.
  Future<bool> settleAccountIdentity([String? requestedUserId]) async {
    _identitySettleError = null;
    final userId = requestedUserId ?? _supabase.auth.currentUser?.id;
    if (userId == null) {
      AppLogger.instance.event(
        LogEvents.subscriptionLinkBlocked,
        fields: {'reason': LogValue.token('unauthenticated')},
      );
      return false;
    }
    if (_expectedUserId != userId) {
      _invalidateForExpectedIdentity(
        userId: userId,
        allowAnonymousCustomerInfo: false,
      );
    }
    final generation = _authGeneration;
    var linked = false;
    await _queueAuthOperation(() async {
      linked = await _linkToAccountForGeneration(userId, generation);
    });
    return linked;
  }

  Future<bool> _linkToAccountForGeneration(
    String userId,
    int generation,
  ) async {
    if (!_isCurrentAuthGeneration(generation, userId)) return false;
    if (!await ensureSdkReadyForOperation('link account')) return false;
    if (!_isCurrentAuthGeneration(generation, userId)) return false;
    if (_isLinkedToAccount && _linkedUserId == userId) {
      if (_customerInfo == null) {
        final status = await _refreshCustomerInfoForGeneration(
          generation,
          userId,
        );
        return status.verification == EntitlementVerification.store;
      }
      return true;
    }

    try {
      AppLogger.instance.event(LogEvents.subscriptionIdentityReconcileTrace);

      // RevenueCat safely aliases anonymous purchases into this stable app user ID.
      final customerInfo = await logInCustomer(userId);
      if (!_isCurrentAuthGeneration(generation, userId)) {
        AppLogger.instance.event(
          LogEvents.subscriptionLinkTrace,
          fields: {'phase': LogValue.token('superseded')},
        );
        return false;
      }

      _isLinkedToAccount = true;
      _linkedUserId = userId;
      _acceptCustomerInfo(customerInfo);

      final status = _mapToSubscriptionStatus(customerInfo);
      _publishStatus(status);

      AppLogger.instance.event(LogEvents.subscriptionIdentityReconcileTrace);
      return true;
    } catch (e) {
      _identitySettleError = e;
      AppLogger.instance.event(
        LogEvents.subscriptionIdentityReconcileFailed,
        fields: {
          'errorRuntimeType': LogValue.errorType(e),
          'errorCode': LogValue.errorCode(
            AppErrorCode.accountCheckoutIdentityFailed,
          ),
        },
      );
      return false;
    }
  }

  /// Unlink subscription from user account.
  /// Reverts to anonymous mode - purchases stay with the account but
  /// this device will use a new anonymous ID.
  Future<bool> unlinkFromAccount() async {
    final lookupExpectedState = _expectedIdentityState;
    final authenticatedUserId =
        _expectedUserId ?? _supabase.auth.currentUser?.id;
    _invalidateForExpectedIdentity(
      userId: authenticatedUserId,
      allowAnonymousCustomerInfo: authenticatedUserId == null,
    );
    final generation = _authGeneration;
    var unlinked = false;
    await _queueAuthOperation(() async {
      unlinked = await _unlinkForGeneration(
        generation,
        expectedUserId: authenticatedUserId,
        allowAnonymousCustomerInfo: authenticatedUserId == null,
        lookupExpectedState: lookupExpectedState,
      );
    });
    return unlinked;
  }

  Future<bool> _unlinkForGeneration(
    int generation, {
    required String? expectedUserId,
    required bool allowAnonymousCustomerInfo,
    required _RevenueCatExpectedIdentityState lookupExpectedState,
  }) async {
    if (!_isCurrentAuthGeneration(generation, expectedUserId)) return false;
    if (!await ensureSdkReadyForOperation('unlink account')) return false;
    if (!_isCurrentAuthGeneration(generation, expectedUserId)) return false;
    try {
      AppLogger.instance.event(LogEvents.subscriptionUnlinkStarted);

      final identity = await _lookupAppUserIdFromConfiguredSdk(
        phase: _RevenueCatIdentityLookupPhase.preLogout,
        expectedState: lookupExpectedState,
      );
      final alreadyAnonymous =
          identity.state == RevenueCatIdentityState.anonymous;
      if (!alreadyAnonymous) await logOutCustomer();
      if (!_isCurrentAuthGeneration(generation, expectedUserId)) return false;

      if (allowAnonymousCustomerInfo &&
          !await _establishAnonymousCustomerForGeneration(generation)) {
        return false;
      }

      AppLogger.instance.event(
        LogEvents.subscriptionUnlinkOk,
        fields: {'identity': LogValue.token('anonymous')},
      );
      return true;
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.subscriptionUnlinkFailed,
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      if (_isCurrentAuthGeneration(generation, expectedUserId)) {
        _publishUnknownForExpectedIdentity();
      }
      return false;
    }
  }

  Future<bool> _establishAnonymousCustomerForGeneration(int generation) async {
    if (!_isCurrentAuthGeneration(generation, null)) return false;
    try {
      final customerInfo = await getCustomerInfoFromSdk();
      if (!_isCurrentAuthGeneration(generation, null)) return false;
      _acceptCustomerInfo(customerInfo);
      _allowAnonymousCustomerInfo = true;
      final status = _mapToSubscriptionStatus(customerInfo);
      _publishStatus(status);
      return true;
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.subscriptionAnonymousIdentityFailed,
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      if (_isCurrentAuthGeneration(generation, null)) {
        _publishUnknownForExpectedIdentity();
      }
      return false;
    }
  }

  void _resetLinkedCustomerState() {
    _customerInfo = null;
    _isLinkedToAccount = false;
    _purchaseOwnershipConfirmed = false;
    _linkedUserId = null;
    _minimumCustomerInfoRequestDate = null;
  }

  /// Handle customer info updates from RevenueCat.
  ///
  /// Authenticated pre-link, superseded, and signed-out callbacks are unknown;
  /// they never mutate the currently expected identity.
  @visibleForTesting
  void handleCustomerInfoUpdate(BillingCustomer customerInfo) {
    if (_disposed) return;
    if (!_canAcceptCustomerInfoForCurrentIdentity()) {
      _publishUnknownForExpectedIdentity();
      return;
    }
    if (_isStaleCustomerInfo(customerInfo)) return;

    _acceptCustomerInfo(customerInfo);
    final status = _mapToSubscriptionStatus(customerInfo);
    _publishStatus(status);
    AppLogger.instance.event(
      LogEvents.subscriptionStatusUpdateTrace,
      fields: {'plan': LogValue.token(status.planId)},
    );
  }

  void _acceptCustomerInfo(BillingCustomer customerInfo) {
    if (_expectedUserId == null) _rememberDevicePurchase(customerInfo);
    _customerInfo = customerInfo;
    final requestDate = DateTime.tryParse(customerInfo.requestDate);
    if (requestDate != null &&
        (_minimumCustomerInfoRequestDate == null ||
            requestDate.isAfter(_minimumCustomerInfoRequestDate!))) {
      _minimumCustomerInfoRequestDate = requestDate;
    }
  }

  bool _isStaleCustomerInfo(BillingCustomer customerInfo) {
    final currentOriginalAppUserId = _customerInfo?.originalAppUserId;
    if (currentOriginalAppUserId != null &&
        customerInfo.originalAppUserId != currentOriginalAppUserId) {
      return true;
    }
    final minimum = _minimumCustomerInfoRequestDate;
    final requestDate = DateTime.tryParse(customerInfo.requestDate);
    return minimum != null &&
        requestDate != null &&
        requestDate.isBefore(minimum);
  }

  bool _canAcceptCustomerInfoForCurrentIdentity() {
    if (_disposed) return false;
    final expectedUserId = _expectedUserId;
    if (expectedUserId != null) {
      return _isLinkedToAccount && _linkedUserId == expectedUserId;
    }
    return _allowAnonymousCustomerInfo;
  }

  /// Map store evidence to our SubscriptionStatus model
  SubscriptionStatus _mapToSubscriptionStatus(BillingCustomer customerInfo) {
    if (!_canAcceptCustomerInfoForCurrentIdentity()) {
      return _unknownStatusForExpectedIdentity();
    }

    final expectedUserId = _expectedUserId;
    final retained = _retainedDeviceCustomer;
    var deviceStoreOnly = false;
    if (retained != null &&
        !_purchaseOwnershipConfirmed &&
        verifiedProEntitlement(
              customerInfo.activeEntitlements[proEntitlementId],
              DateTime.now(),
            ) ==
            null &&
        verifiedProEntitlement(
              retained.activeEntitlements[proEntitlementId],
              DateTime.now(),
            ) !=
            null) {
      // Account switching must not revoke this device's already verified store
      // term. This remains a local store source; Cloud still requires its own
      // server-issued grant. Never extend the captured expiry or server rights.
      customerInfo = retained;
      deviceStoreOnly = true;
      if (!_deviceRetentionObserved) {
        _deviceRetentionObserved = true;
        AppLogger.instance.event(
          LogEvents.subscriptionCloudAccountObserved,
          fields: {'state': LogValue.token('device_pro_retained')},
        );
      }
    }
    final verifiedAt = DateTime.tryParse(customerInfo.requestDate);
    final proEntitlement = customerInfo.activeEntitlements[proEntitlementId];
    final verified = verifiedProEntitlement(proEntitlement, DateTime.now());
    if (proEntitlement == null || verified == null) {
      return SubscriptionStatus.free(
        userId: expectedUserId,
        verification: EntitlementVerification.store,
        verifiedAt: verifiedAt,
      );
    }

    final planId = verified.planId;
    // Determine status
    SubscriptionPlanStatus status;
    if (proEntitlement.willRenew) {
      status = SubscriptionPlanStatus.active;
    } else if (proEntitlement.isActive) {
      status = SubscriptionPlanStatus.cancelled; // Active but won't renew
    } else {
      status = SubscriptionPlanStatus.expired;
    }

    // Check for billing issues (grace period)
    if (proEntitlement.billingIssueDetectedAt != null) {
      status = SubscriptionPlanStatus.gracePeriod;
    }

    return SubscriptionStatus(
      userId: expectedUserId,
      isPro: true,
      planId: planId,
      status: status,
      expiresAt: verified.expiresAt,
      startedAt: DateTime.parse(proEntitlement.originalPurchaseDate),
      autoRenewEnabled: proEntitlement.willRenew,
      originalPlatform: proEntitlement.storeName,
      revenueCatId: customerInfo.originalAppUserId,
      deviceStoreOnly: deviceStoreOnly,
      verification: EntitlementVerification.store,
      verifiedAt: verifiedAt,
    );
  }

  /// Refresh customer info from RevenueCat; [forceRefresh] skips its cache.
  Future<SubscriptionStatus> refreshCustomerInfo({bool forceRefresh = false}) =>
      _refreshCustomerInfoForGeneration(
        _authGeneration,
        _expectedUserId,
        forceRefresh: forceRefresh,
      );

  Future<SubscriptionStatus> _refreshCustomerInfoForGeneration(
    int generation,
    String? expectedUserId, {
    bool sdkReady = false,
    bool forceRefresh = false,
  }) async {
    final stopwatch = Stopwatch()..start();
    final operationId = identityHashCode(stopwatch);
    AppLogger.instance.event(
      LogEvents.subscriptionCustomerInfoRefreshStarted,
      fields: {'operationId': LogValue.count(operationId)},
    );
    var stage = 'sdk_readiness';
    try {
      if (!sdkReady &&
          !await ensureSdkReadyForOperation('refresh customer info')) {
        AppLogger.instance.event(
          LogEvents.subscriptionCustomerInfoRefreshBlocked,
          fields: {
            'operationId': LogValue.count(operationId),
            'reason': LogValue.token('sdk_not_ready'),
            'errorCode': LogValue.errorCode(
              AppErrorCode.subscriptionStoreUnavailable,
            ),
            'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
          },
        );
        return _unknownStatusForExpectedIdentity();
      }
      stage = 'customer_info_read';
      final customerInfo = await getCustomerInfoFromSdk(forceRefresh);
      if (!_isCurrentAuthGeneration(generation, expectedUserId) ||
          !_canAcceptCustomerInfoForCurrentIdentity() ||
          _isStaleCustomerInfo(customerInfo)) {
        AppLogger.instance.event(
          LogEvents.subscriptionCustomerInfoRefreshBlocked,
          fields: {
            'operationId': LogValue.count(operationId),
            'reason': LogValue.token('stale_identity_or_response'),
            'errorCode': LogValue.errorCode(
              AppErrorCode.subscriptionReadCancelled,
            ),
            'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
          },
        );
        return _unknownStatusForExpectedIdentity();
      }
      stage = 'status_mapping';
      _acceptCustomerInfo(customerInfo);
      final status = _mapToSubscriptionStatus(customerInfo);
      _publishStatus(status);
      AppLogger.instance.event(
        LogEvents.subscriptionCustomerInfoRefreshOk,
        fields: {
          'operationId': LogValue.count(operationId),
          'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
        },
      );
      return status;
    } catch (e) {
      final diagnostic = subscriptionStoreDiagnostic(e);
      AppLogger.instance.event(
        diagnostic.customerInfoEvent,
        fields: {
          ...diagnostic.fields,
          'stage': LogValue.token(stage),
          'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
          'operationId': LogValue.count(operationId),
        },
      );
      return _unknownStatusForExpectedIdentity();
    }
  }

  /// Get current subscription status
  SubscriptionStatus get currentStatus {
    if (_customerInfo != null && _canAcceptCustomerInfoForCurrentIdentity()) {
      return _mapToSubscriptionStatus(_customerInfo!);
    }
    return _unknownStatusForExpectedIdentity();
  }

  /// Get available subscription packages
  Future<List<BillingPackage>> getOfferings() async {
    if (!await ensureSdkReadyForOperation('get offerings')) return const [];
    final watch = Stopwatch()..start();
    final operationId = identityHashCode(watch);
    AppLogger.instance.event(
      LogEvents.subscriptionOfferingsLoadStarted,
      fields: {'operationId': LogValue.count(operationId)},
    );
    try {
      final packages = await bounded(
        Future<List<BillingPackage>>.sync(billing.packages),
        within: InteractionBudgets.network,
        onTimeout: LogEvents.subscriptionOfferingsLoadTimedOut,
        reportError: (error, elapsed) {
          final diagnostic = subscriptionStoreDiagnostic(
            error,
            fallbackCode: AppErrorCode.subscriptionOfferingsLoadFailed,
          );
          AppLogger.instance.event(
            diagnostic.offeringsEvent,
            fields: {
              ...diagnostic.fields,
              'operationId': LogValue.count(operationId),
              'elapsedMs': LogValue.elapsed(elapsed),
            },
          );
        },
      );
      AppLogger.instance.event(
        LogEvents.subscriptionOfferingsLoadOk,
        fields: {
          'operationId': LogValue.count(operationId),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
          'count': LogValue.count(packages.length),
        },
      );
      return packages;
      // log-hygiene: ignore bounded reportError owns every terminal diagnostic.
    } catch (error) {
      return [];
    }
  }

  /// Get monthly package if available
  Future<BillingPackage?> getMonthlyPackage() async {
    final offerings = await getOfferings();
    return offerings
        .where((p) => p.packageType == BillingPeriod.monthly)
        .firstOrNull;
  }

  /// Get yearly package if available
  Future<BillingPackage?> getYearlyPackage() async {
    final offerings = await getOfferings();
    return offerings
        .where((p) => p.packageType == BillingPeriod.annual)
        .firstOrNull;
  }

  Future<({int generation, String? expectedUserId})?>
  _settleStoreOperationIdentityLocked() async {
    final generation = _authGeneration;
    final expectedUserId = _expectedUserId;
    if (expectedUserId != null &&
        !(_isLinkedToAccount && _linkedUserId == expectedUserId)) {
      final linked = await _linkToAccountForGeneration(
        expectedUserId,
        generation,
      );
      if (!linked) return null;
    }
    if (!_isCurrentAuthGeneration(generation, expectedUserId)) return null;
    if (expectedUserId == null && !_allowAnonymousCustomerInfo) return null;
    return (generation: generation, expectedUserId: expectedUserId);
  }

  /// Purchase a subscription package.
  Future<AppPurchaseResult> purchasePackage(BillingPackage package) async {
    if (!await ensureSdkReadyForOperation('purchase package')) {
      return const PurchaseFailure('Purchases are not configured');
    }
    AppPurchaseResult result = const PurchaseFailure.identityChanged();
    await _queueAuthOperation(() async {
      result = await _purchasePackageLocked(package);
    });
    if (result is PurchaseSuccess) await _refreshCloudAfterStoreChange();
    return result;
  }

  Future<AppPurchaseResult> _purchasePackageLocked(
    BillingPackage package,
  ) async {
    final watch = Stopwatch()..start();
    final operationId = identityHashCode(watch);
    AppLogger.instance.event(
      LogEvents.subscriptionPurchaseStarted,
      fields: {'operationId': LogValue.count(operationId)},
    );
    if (_expectedUserId == null) {
      AppLogger.instance.event(
        LogEvents.subscriptionPurchaseFailed,
        fields: {
          'operationId': LogValue.count(operationId),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
          'errorRuntimeType': LogValue.errorType(
            StateError('account_required'),
          ),
          'errorCode': LogValue.errorCode(
            AppErrorCode.subscriptionAccountRequired,
          ),
        },
      );
      return const PurchaseFailure(
        '',
        errorCode: AppErrorCode.subscriptionAccountRequired,
      );
    }
    final identity = await _settleStoreOperationIdentityLocked();
    if (identity == null) {
      AppLogger.instance.event(
        LogEvents.subscriptionPurchaseCancelled,
        fields: {
          'operationId': LogValue.count(operationId),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
          'reason': LogValue.token('identity_changed'),
          'errorRuntimeType': LogValue.errorType(
            StateError('identity_changed'),
          ),
          'errorCode': LogValue.errorCode(
            AppErrorCode.subscriptionReadCancelled,
          ),
        },
      );
      return const PurchaseFailure.identityChanged();
    }
    final generation = identity.generation;
    final expectedUserId = identity.expectedUserId;
    final sdkIdentity = await getAppUserId();
    if (!_isCurrentAuthGeneration(generation, expectedUserId) ||
        sdkIdentity.appUserId != expectedUserId) {
      AppLogger.instance.event(
        LogEvents.subscriptionPurchaseFailed,
        fields: {
          'operationId': LogValue.count(operationId),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
          'errorRuntimeType': LogValue.errorType(
            StateError('identity_unsettled'),
          ),
          'errorCode': LogValue.errorCode(
            AppErrorCode.subscriptionAccountRequired,
          ),
        },
      );
      return const PurchaseFailure.identityChanged();
    }
    try {
      final customerInfo = await purchasePackageFromSdk(package);
      if (!_isCurrentAuthGeneration(generation, expectedUserId) ||
          !_canAcceptCustomerInfoForCurrentIdentity() ||
          _isStaleCustomerInfo(customerInfo)) {
        return const PurchaseFailure.identityChanged();
      }
      _acceptCustomerInfo(customerInfo);
      final status = _mapToSubscriptionStatus(customerInfo);
      _publishStatus(status);

      AppLogger.instance.event(
        LogEvents.subscriptionPurchaseOk,
        fields: {
          'plan': LogValue.token(status.planId),
          'operationId': LogValue.count(operationId),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
      );
      return PurchaseSuccess(status);
    } on BillingException catch (e) {
      final errorCode = e.code;
      if (e.status == PlatformStatus.cancelled) {
        AppLogger.instance.event(
          LogEvents.subscriptionPurchaseCancelled,
          error: e,
        );
        return const PurchaseCancelled();
      }
      AppLogger.instance.event(
        LogEvents.subscriptionPurchaseFailed,
        fields: {'errorCode': LogValue.token(errorCode)},
        error: e,
        localErrorDetail: true,
      );
      return PurchaseFailure(e.message ?? errorCode, errorCode: errorCode);
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.subscriptionPurchaseFailed,
        fields: {'phase': LogValue.token('unexpected')},
        error: e,
        localErrorDetail: true,
      );
      return PurchaseFailure(e.toString());
    }
  }

  /// Restore previous purchases.
  Future<AppPurchaseResult> restorePurchases() async {
    if (!await ensureSdkReadyForOperation('restore purchases')) {
      return const PurchaseFailure('Purchases are not configured');
    }
    AppPurchaseResult result = const PurchaseFailure.identityChanged();
    await _queueAuthOperation(() async {
      result = await _restorePurchasesLocked();
    });
    final restored = switch (result) {
      PurchaseSuccess() => true,
      PurchaseFailure(errorCode: PurchaseFailure.nothingToRestoreErrorCode) =>
        true,
      _ => false,
    };
    if (restored) {
      await _refreshCloudAfterStoreChange();
    }
    return result;
  }

  Future<AppPurchaseResult> _restorePurchasesLocked() async {
    final identity = await _settleStoreOperationIdentityLocked();
    if (identity == null) return const PurchaseFailure.identityChanged();
    final generation = identity.generation;
    final expectedUserId = identity.expectedUserId;
    try {
      AppLogger.instance.event(LogEvents.subscriptionRestoreStarted);

      final customerInfo = await restorePurchasesFromSdk();
      if (!_isCurrentAuthGeneration(generation, expectedUserId) ||
          !_canAcceptCustomerInfoForCurrentIdentity() ||
          _isStaleCustomerInfo(customerInfo)) {
        return const PurchaseFailure.identityChanged();
      }
      _acceptCustomerInfo(customerInfo);
      final status = _mapToSubscriptionStatus(customerInfo);
      _publishStatus(status);

      if (status.isPro) {
        AppLogger.instance.event(
          LogEvents.subscriptionRestoreOk,
          fields: {'plan': LogValue.token(status.planId)},
        );
        return PurchaseSuccess(status);
      }
      AppLogger.instance.event(
        LogEvents.subscriptionRestoreObserved,
        fields: {'result': LogValue.token('none')},
      );
      return const PurchaseFailure.nothingToRestore();
    } catch (e) {
      final diagnostic = subscriptionStoreDiagnostic(
        e,
        fallbackCode: AppErrorCode.subscriptionRestoreFailed,
      );
      AppLogger.instance.event(
        diagnostic.restoreEvent,
        fields: diagnostic.fields,
      );
      return PurchaseFailure(e.toString(), errorCode: diagnostic.errorCode);
    }
  }

  /// Check if user has Pro access (quick check)
  bool get isPro {
    if (_customerInfo == null || !_canAcceptCustomerInfoForCurrentIdentity()) {
      return false;
    }
    final entitlement = _customerInfo!.activeEntitlements[proEntitlementId];
    return verifiedProEntitlement(entitlement, DateTime.now()) != null;
  }

  /// Get subscription management URL (for managing subscription on store)
  Future<String?> getManagementUrl() async {
    if (!await ensureSdkReadyForOperation('get management URL')) return null;

    String? managementUrl;
    await _queueAuthOperation(() async {
      final identity = await _settleStoreOperationIdentityLocked();
      if (identity == null) return;
      try {
        final customerInfo = await getCustomerInfoFromSdk();
        if (!_isCurrentAuthGeneration(
              identity.generation,
              identity.expectedUserId,
            ) ||
            !_canAcceptCustomerInfoForCurrentIdentity() ||
            _isStaleCustomerInfo(customerInfo)) {
          return;
        }
        managementUrl = customerInfo.managementURL;
      } catch (e) {
        AppLogger.instance.event(
          LogEvents.subscriptionManagementUrlFailed,
          error: e,
          localErrorDetail: true,
        );
      }
    });
    return managementUrl;
  }

  /// Clears any prior customer's in-memory entitlement before an identity change.
  /// This is synchronous so rebuilt providers cannot observe the previous account.
  void prepareForAuthStateChange(AuthState authState) {
    final nextUserId = authState.session?.user.id;
    final previousExpectedState = _expectedIdentityState;
    _invalidateForExpectedIdentity(
      userId: nextUserId,
      allowAnonymousCustomerInfo:
          nextUserId == null && authState.event != AuthChangeEvent.signedOut,
    );
    _preparedAuthTransition = (
      event: authState.event,
      userId: nextUserId,
      generation: _authGeneration,
      previousExpectedState: previousExpectedState,
    );
  }

  /// Called when Supabase auth state changes.
  /// Authenticated users are linked automatically; sign-out resets to anonymous.
  Future<void> onAuthStateChange(AuthState authState) {
    final nextUserId = authState.session?.user.id;
    var prepared = _preparedAuthTransition;
    if (prepared == null ||
        prepared.event != authState.event ||
        prepared.userId != nextUserId) {
      prepareForAuthStateChange(authState);
      prepared = _preparedAuthTransition!;
    }
    _preparedAuthTransition = null;
    final generation = prepared.generation;
    final previousExpectedState = prepared.previousExpectedState;

    return _queueAuthOperation(() async {
      if (!_isCurrentAuthGeneration(generation, nextUserId)) return;
      try {
        if (authState.event == AuthChangeEvent.signedOut) {
          await _unlinkForGeneration(
            generation,
            expectedUserId: null,
            allowAnonymousCustomerInfo: true,
            lookupExpectedState: previousExpectedState,
          );
          return;
        }

        if (nextUserId != null) {
          await _linkToAccountForGeneration(nextUserId, generation);
        }
      } catch (e, stackTrace) {
        AppLogger.instance.event(
          LogEvents.subscriptionAuthTransitionFailed,
          fields: {'phase': LogValue.token('current')},
          error: e,
          stackTrace: stackTrace,
          localErrorDetail: true,
        );
      }
    });
  }

  void _invalidateForExpectedIdentity({
    required String? userId,
    required bool allowAnonymousCustomerInfo,
  }) {
    _authGeneration++;
    _expectedUserId = userId;
    _allowAnonymousCustomerInfo = allowAnonymousCustomerInfo;
    _resetLinkedCustomerState();
    _publishUnknownForExpectedIdentity();
  }

  bool _isCurrentAuthGeneration(int generation, String? expectedUserId) {
    return !_disposed &&
        generation == _authGeneration &&
        expectedUserId == _expectedUserId;
  }

  _RevenueCatExpectedIdentityState get _expectedIdentityState =>
      _expectedStateForUserId(
        _expectedUserId ?? _supabase.auth.currentUser?.id,
      );

  _RevenueCatExpectedIdentityState _expectedStateForUserId(String? userId) {
    return userId == null
        ? _RevenueCatExpectedIdentityState.anonymous
        : _RevenueCatExpectedIdentityState.authenticated;
  }

  Future<RevenueCatIdentityLookup> _lookupAppUserIdFromConfiguredSdk({
    required _RevenueCatIdentityLookupPhase phase,
    required _RevenueCatExpectedIdentityState expectedState,
  }) async {
    try {
      return RevenueCatIdentityLookup.known(await getAppUserIdFromSdk());
    } catch (error, stackTrace) {
      if (expectedState == _RevenueCatExpectedIdentityState.authenticated) {
        AppLogger.instance.event(
          LogEvents.subscriptionIdentityLookupDegraded,
          fields: {
            'phase': LogValue.name(phase),
            'expectedState': LogValue.name(expectedState),
            'sdkState': LogValue.name(_RevenueCatSdkState.configured),
          },
          error: error,
          stackTrace: stackTrace,
        );
      }
      return RevenueCatIdentityLookup.unknown;
    }
  }

  SubscriptionStatus _unknownStatusForExpectedIdentity() {
    return SubscriptionStatus.free(
      userId: _expectedUserId,
      verification: EntitlementVerification.unknown,
    );
  }

  void _publishStatus(SubscriptionStatus status) {
    if (_statusController.isClosed) return;
    _statusController.add(status);
  }

  void _publishUnknownForExpectedIdentity() {
    _publishStatus(_unknownStatusForExpectedIdentity());
  }

  Future<void> _queueAuthOperation(Future<void> Function() operation) {
    final previousTransition = _authTransition;
    final nextTransition = () async {
      try {
        await previousTransition;
      } catch (e, stackTrace) {
        AppLogger.instance.event(
          LogEvents.subscriptionAuthTransitionFailed,
          fields: {'phase': LogValue.token('previous')},
          error: e,
          stackTrace: stackTrace,
          localErrorDetail: true,
        );
      }
      await operation();
    }();
    _authTransition = nextTransition;
    return nextTransition;
  }

  /// Dispose resources
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _setupGeneration++;
    _authGeneration++;
    _resetLinkedCustomerState();
    if (_customerInfoListenerRegistered) {
      billing.removeCustomerListener(_customerInfoUpdateListener);
      _customerInfoListenerRegistered = false;
    }
    _statusController.close();
  }
}
