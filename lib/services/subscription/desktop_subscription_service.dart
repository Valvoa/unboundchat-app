// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:url_launcher/url_launcher.dart' as url_launcher;

import '../../core/config/supabase_providers.dart';
import '../../core/network/http_client_factory.dart';
import '../../core/async/bounded.dart';
import '../../core/config/app_config.dart';
import '../../core/config/backend_build_profile.dart';
import '../../core/config/interaction_budgets.dart';
import '../../core/database/tables.dart';
import '../../core/errors/exceptions.dart';
import '../../core/utils/log_ref.dart';
import '../api/api_logging_interceptor.dart';
import '../logging/app_logger.dart';
import '../logging/failure_diagnostics.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'revenuecat_product_catalog.dart';
import 'subscription_status.dart';

/// Injectable external-browser launcher used by desktop subscription tests.
typedef DesktopUrlLauncher =
    Future<bool> Function(Uri url, {required url_launcher.LaunchMode mode});

/// One plan's price exactly as RevenueCat quotes it.
///
/// Carries the raw amount and the store's own ISO-4217 currency so the
/// presentation layer can format it for the user's locale. No amount is ever
/// synthesised locally: a plan with no quote simply has no [DesktopPlanPrice].
@immutable
class DesktopPlanPrice {
  /// Canonical plan id (`pro_monthly` / `pro_yearly`) this price belongs to.
  final String planId;

  /// Price in major currency units (e.g. `96.0`, not `96000000` micros).
  final double amount;

  /// ISO-4217 currency code returned by RevenueCat for this product.
  final String currencyCode;

  /// ISO-8601 trial period (e.g. `P1M`) when the product offers one, else
  /// null. Used only to keep existing trial copy honest — no new strings.
  final String? trialPeriodDuration;

  const DesktopPlanPrice({
    required this.planId,
    required this.amount,
    required this.currencyCode,
    this.trialPeriodDuration,
  });
}

/// Outcome of one desktop offerings read.
///
/// A `null` plan means "we do not know this price" — either the product is not
/// sold through Web Billing, or the read failed. Callers must render a neutral
/// "price shown at checkout" affordance for it, never a fallback number.
@immutable
class DesktopPlanPrices {
  /// Monthly plan quote, or `null` when Web Billing sells no monthly product.
  final DesktopPlanPrice? monthly;

  /// Yearly plan quote, or `null` when the read failed.
  final DesktopPlanPrice? yearly;

  const DesktopPlanPrices({this.monthly, this.yearly});

  /// No price could be resolved — the UI must show the neutral fallback.
  const DesktopPlanPrices.unavailable() : monthly = null, yearly = null;

  /// Whether neither plan resolved to a quote.
  bool get isEmpty => monthly == null && yearly == null;

  /// Whether the offered products include a free trial: null when no quote
  /// resolved at all, so the caller can tell "no trial" from "don't know".
  bool? get offersTrial {
    if (isEmpty) return null;
    return (monthly?.trialPeriodDuration ?? yearly?.trialPeriodDuration) !=
        null;
  }
}

/// Lightweight subscription service for Windows/desktop platforms.
///
/// Uses RevenueCat's Web Billing (Stripe-powered) instead of the
/// `purchases_flutter` SDK which has no Windows support.
///
/// Purchase flow:
/// 1. Opens Web Purchase Link in browser (Stripe checkout)
/// 2. Polls RevenueCat REST API for entitlement activation
/// 3. Returns status when entitlement is detected or timeout
class DesktopSubscriptionService {
  static const String _baseUrl = 'https://api.revenuecat.com/v1';

  /// Web Billing (RC Billing) API root — the only endpoint that quotes prices.
  static const String _webBillingBaseUrl =
      'https://api.revenuecat.com/rcbilling/v1';

  /// Poll interval when waiting for purchase completion.
  static const Duration _pollInterval = Duration(seconds: 3);

  /// Maximum time to wait for purchase completion.
  static const Duration _pollTimeout = Duration(minutes: 2);

  /// `X-Platform` value that makes the offerings endpoint answer with the
  /// Web Billing (Stripe-powered) catalog rather than a store catalog.
  static const String _webBillingPlatform = 'rc_billing';

  /// App-user id used for the offerings read when nobody is signed in.
  ///
  /// The offerings endpoint is keyed by app user id, but prices are catalog
  /// data, not user data: no purchase can ever be attributed to this id
  /// because checkout always runs against the signed-in user's id.
  static const String anonymousPricingUserId = 'anonymous_web_pricing';

  final Dio _dio;
  final String _webApiKey;
  final String _webPurchaseLinkToken;
  final DesktopUrlLauncher _urlLauncher;
  final String? Function() _authenticatedAccountId;
  final Stream<String?> Function()? _accountChanges;
  StreamSubscription<String?>? _accountSubscription;
  String? _observedAccount;
  int _accountGeneration = 0;

  /// Session-lifetime cache of a successful offerings read. Prices change at
  /// most on a catalog edit, so one read per app run is enough; failures are
  /// never cached, so a transient outage does not pin the neutral fallback
  /// for the whole session.
  DesktopPlanPrices? _cachedPrices;

  DesktopSubscriptionService({
    Dio? dio,
    HttpClientFactory httpClientFactory = createHttpClient,
    String? webApiKey,
    String? webPurchaseLinkToken,
    DesktopUrlLauncher? urlLauncher,
    String? Function()? authenticatedAccountId,
    Stream<String?>? authenticatedAccountChanges,
  }) : _dio = dio ?? httpClientFactory(),
       _webApiKey = webApiKey ?? AppConfig.kRevenueCatWebApiKey,
       _webPurchaseLinkToken =
           webPurchaseLinkToken ?? AppConfig.kWebPurchaseLinkToken,
       _authenticatedAccountId =
           authenticatedAccountId ??
           (() => backendClient().auth.currentUser?.id),
       _accountChanges = authenticatedAccountChanges != null
           ? (() => authenticatedAccountChanges)
           : authenticatedAccountId == null
           ? (() => backendClient().auth.onAuthStateChange.map(
               (state) => state.session?.user.id,
             ))
           : null,
       _urlLauncher = urlLauncher ?? _launchExternalUrl {
    _dio.options.headers['Authorization'] = 'Bearer $_webApiKey';
    _dio.options.headers['Content-Type'] = 'application/json';
    _dio.options.connectTimeout = const Duration(seconds: 10);
    _dio.options.receiveTimeout = const Duration(seconds: 10);
    ApiLoggingInterceptor.attachTo(_dio);
  }

  /// Whether Web Billing is configured (API key + link token set).
  bool get isConfigured =>
      !AppConfig.kIsFoss &&
      _webApiKey.isNotEmpty &&
      _webPurchaseLinkToken.isNotEmpty &&
      !_webApiKey.startsWith('YOUR_') &&
      !_webPurchaseLinkToken.startsWith('YOUR_');

  static Future<bool> _launchExternalUrl(
    Uri url, {
    required url_launcher.LaunchMode mode,
  }) {
    return url_launcher.launchUrl(url, mode: mode);
  }

  bool _ensureConfigured() {
    if (isConfigured) return true;
    AppLogger.instance.event(
      LogEvents.subscriptionDesktopCheckoutBlocked,
      fields: {'reason': LogValue.token('web_billing_unconfigured')},
    );
    return false;
  }

  void _observeAccount(String? account) {
    if (_observedAccount == account) return;
    _observedAccount = account;
    _accountGeneration++;
  }

  bool _hasCheckoutAccount(String userId, {int? generation}) {
    _observeAccount(_authenticatedAccountId());
    // Watch transitions as well as the current ID: A -> B -> A must cancel
    // work started by the earlier A session.
    _accountSubscription ??= _accountChanges?.call().listen(
      _observeAccount,
      onError: (Object error, StackTrace stackTrace) {
        _accountGeneration++;
        AppLogger.instance.event(
          LogEvents.subscriptionDesktopCheckoutBlocked,
          fields: {
            'reason': LogValue.token('account_observation_failed'),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
          },
        );
      },
    );
    if (userId.isNotEmpty &&
        _observedAccount == userId &&
        (generation == null || generation == _accountGeneration)) {
      return true;
    }
    AppLogger.instance.event(
      LogEvents.subscriptionDesktopCheckoutBlocked,
      fields: {
        'reason': LogValue.token('account_required'),
        'errorRuntimeType': LogValue.errorType(StateError('account_required')),
        'errorCode': LogValue.errorCode(
          AppErrorCode.subscriptionAccountRequired,
        ),
      },
    );
    return false;
  }

  /// Open Stripe checkout in the user's browser.
  ///
  /// Builds the Web Purchase Link URL with the user's ID so RevenueCat
  /// can associate the Stripe subscription with their account.
  Future<bool> openCheckout(String userId, {String? email}) async {
    if (!_ensureConfigured() || !_hasCheckoutAccount(userId)) return false;
    final generation = _accountGeneration;

    // Build URL: https://pay.rev.cat/<token>/<app_user_id>
    var url = 'https://pay.rev.cat/$_webPurchaseLinkToken/$userId';

    // Append email as prefill if available
    if (email != null &&
        email.isNotEmpty &&
        !email.endsWith(
          '@${BackendBuildProfile.selected.anonymousEmailDomain}',
        )) {
      url += '?email=${Uri.encodeComponent(email)}';
    }

    AppLogger.instance.event(
      LogEvents.subscriptionDesktopCheckoutStarted,
      fields: {
        'userRef': LogValue.ref(LogRef.uuid(userId)),
        'hasEmail': LogValue.flag(email != null),
      },
    );

    try {
      final uri = Uri.parse(url);
      final launched = await _urlLauncher(
        uri,
        mode: url_launcher.LaunchMode.externalApplication,
      );

      if (!launched) {
        AppLogger.instance.event(
          LogEvents.subscriptionDesktopCheckoutFailed,
          fields: {'phase': LogValue.token('launch')},
        );
      }

      return launched && _hasCheckoutAccount(userId, generation: generation);
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.subscriptionDesktopCheckoutFailed,
        fields: {'phase': LogValue.token('open')},
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      return false;
    }
  }

  /// Read live plan prices from RevenueCat Web Billing.
  ///
  /// Two steps, because the offerings payload carries identifiers only:
  /// 1. `GET /v1/subscribers/<id>/offerings` — which products are offered.
  /// 2. `GET /rcbilling/v1/subscribers/<id>/products?id=<product>` — the
  ///    quote for each offered product.
  ///
  /// Both use the public Web Billing key as bearer and
  /// `X-Platform: rc_billing`. Never throws and never invents an amount:
  /// every failure path (unconfigured, non-200, timeout, malformed body,
  /// product absent) returns [DesktopPlanPrices.unavailable] so the caller
  /// renders the neutral "price shown at checkout" copy.
  Future<DesktopPlanPrices> fetchPlanPrices({String? appUserId}) async {
    final cached = _cachedPrices;
    if (cached != null) return cached;
    if (!_ensureConfigured()) return const DesktopPlanPrices.unavailable();

    final userId = (appUserId == null || appUserId.isEmpty)
        ? anonymousPricingUserId
        : appUserId;

    final productIds = await _fetchOfferedProductIds(userId);
    if (productIds == null || productIds.isEmpty) {
      return const DesktopPlanPrices.unavailable();
    }

    final prices = await _fetchProductPrices(userId, productIds);
    if (prices == null) return const DesktopPlanPrices.unavailable();

    _cachedPrices = prices;
    return prices;
  }

  /// Step 1: the product identifiers the current offering sells.
  ///
  /// Returns null on any failure (already logged). The current offering is
  /// read first so its products win when an identifier repeats.
  Future<List<String>?> _fetchOfferedProductIds(String userId) async {
    final response = await _getWebBilling(
      '$_baseUrl/subscribers/${Uri.encodeComponent(userId)}/offerings',
      phase: 'offerings',
    );
    if (response == null) return null;

    final data = response.data;
    if (data is! Map) {
      _logLoadFailure('offerings_parse');
      return null;
    }
    final offerings = data['offerings'];
    if (offerings is! List) {
      _logLoadFailure('offerings_parse');
      return null;
    }
    final currentId = data['current_offering_id'];
    final maps = offerings.whereType<Map>().toList();
    final ordered = <Map>[
      ...maps.where((offering) => offering['identifier'] == currentId),
      ...maps.where((offering) => offering['identifier'] != currentId),
    ];

    final productIds = <String>[];
    for (final offering in ordered) {
      final packages = offering['packages'];
      if (packages is! List) continue;
      for (final package in packages.whereType<Map>()) {
        final product = package['product'];
        final productMap = product is Map
            ? product
            : const <dynamic, dynamic>{};
        final productId = _firstString([
          package['platform_product_identifier'],
          package['product_identifier'],
          productMap['identifier'],
        ]);
        if (productId != null && !productIds.contains(productId)) {
          productIds.add(productId);
        }
      }
    }
    if (productIds.isEmpty) _logLoadFailure('offerings_parse');
    return productIds;
  }

  /// Step 2: the quote for each offered product.
  ///
  /// Plan identity comes from `normal_period_duration` (`P1M` / `P1Y`), not
  /// from package names, so a renamed package cannot mislabel a price. A
  /// product with no recognisable period is skipped — which is how the
  /// monthly tile hides when Web Billing sells no monthly product.
  Future<DesktopPlanPrices?> _fetchProductPrices(
    String userId,
    List<String> productIds,
  ) async {
    final response = await _getWebBilling(
      '$_webBillingBaseUrl/subscribers/${Uri.encodeComponent(userId)}/products',
      phase: 'products',
      queryParameters: {'id': productIds},
    );
    if (response == null) return null;

    final data = response.data;
    final details = data is Map ? data['product_details'] : null;
    if (details is! List) {
      _logLoadFailure('products_parse');
      return null;
    }

    DesktopPlanPrice? monthly;
    DesktopPlanPrice? yearly;
    for (final detail in details.whereType<Map>()) {
      final identifier = _firstString([detail['identifier']]);
      if (identifier == null || !productIds.contains(identifier)) continue;
      final planId = _planIdForPeriod(
        _firstString([detail['normal_period_duration']]),
      );
      if (planId == null) continue;
      final price = _parsePrice(planId, detail);
      if (price == null) continue;
      if (planId == 'pro_monthly') {
        monthly ??= price;
      } else {
        yearly ??= price;
      }
    }

    if (monthly == null && yearly == null) {
      _logLoadFailure('products_parse');
      return null;
    }
    return DesktopPlanPrices(monthly: monthly, yearly: yearly);
  }

  /// One bounded Web Billing GET. Returns null (already logged) on timeout,
  /// transport failure or a non-200 status.
  Future<Response<dynamic>?> _getWebBilling(
    String url, {
    required String phase,
    Map<String, dynamic>? queryParameters,
  }) async {
    final watch = Stopwatch()..start();
    final operationId = identityHashCode(watch);
    AppLogger.instance.event(
      LogEvents.subscriptionOfferingsLoadStarted,
      fields: {
        'phase': LogValue.token(phase),
        'operationId': LogValue.count(operationId),
      },
    );
    final Response<dynamic> response;
    try {
      response = await bounded<Response<dynamic>>(
        Future<Response<dynamic>>.sync(
          () => _dio.get<dynamic>(
            url,
            queryParameters: queryParameters,
            options: Options(
              headers: const {'X-Platform': _webBillingPlatform},
            ),
          ),
        ),
        within: InteractionBudgets.network,
        onTimeout: LogEvents.subscriptionOfferingsLoadTimedOut,
        reportError: (error, elapsed) {
          final diagnostic = FailureDiagnostic.subscription(
            error,
            fallbackCode: AppErrorCode.subscriptionOfferingsLoadFailed,
          );
          AppLogger.instance.event(
            diagnostic.offeringsEvent,
            fields: {
              ...diagnostic.fields,
              'phase': LogValue.token(phase),
              'operationId': LogValue.count(operationId),
              'elapsedMs': LogValue.elapsed(elapsed),
            },
          );
        },
      );
      // log-hygiene: ignore bounded reportError owns every terminal diagnostic.
    } catch (error) {
      return null;
    }

    if (response.statusCode != 200) {
      AppLogger.instance.event(
        LogEvents.subscriptionOfferingsLoadFailed,
        fields: {
          'phase': LogValue.token(switch (phase) {
            'offerings' => 'offerings_status',
            'products' => 'products_status',
            _ => 'unknown_status',
          }),
          ...const FailureDiagnostic(
            reason: 'http_rejected',
            errorCode: AppErrorCode.subscriptionOfferingsLoadFailed,
          ).fields,
          if (response.statusCode != null)
            'statusCode': LogValue.number(response.statusCode!),
        },
      );
      return null;
    }
    AppLogger.instance.event(
      LogEvents.subscriptionOfferingsLoadOk,
      fields: {
        'phase': LogValue.token(phase),
        'operationId': LogValue.count(operationId),
        'elapsedMs': LogValue.elapsed(watch.elapsed),
      },
    );
    return response;
  }

  static void _logLoadFailure(String phase) {
    AppLogger.instance.event(
      LogEvents.subscriptionOfferingsLoadFailed,
      fields: {
        ...const FailureDiagnostic(
          reason: 'response_invalid',
          errorCode: AppErrorCode.subscriptionOfferingsLoadFailed,
        ).fields,
        'phase': LogValue.token(phase),
      },
    );
  }

  /// ISO-8601 billing period to canonical plan id. Anything else is unknown
  /// and therefore unpriced.
  static String? _planIdForPeriod(String? period) {
    return switch (period?.toUpperCase()) {
      'P1M' => 'pro_monthly',
      'P1Y' || 'P12M' => 'pro_yearly',
      _ => null,
    };
  }

  /// Quote for one `product_details` entry.
  ///
  /// `current_price` is authoritative (`amount_micros` are micros of the
  /// major unit; `amount` is cents and is deliberately not used). Falls back
  /// to a purchase option's base price when `current_price` is absent. The
  /// trial period, when the product offers one, rides along so the UI can
  /// keep its existing trial copy honest.
  DesktopPlanPrice? _parsePrice(String planId, Map<dynamic, dynamic> detail) {
    final options = detail['purchase_options'];
    final optionMaps = options is Map
        ? options.values.whereType<Map>().toList()
        : const <Map>[];

    final sources = <dynamic>[
      detail['current_price'],
      for (final option in optionMaps)
        if (option['base'] is Map) (option['base'] as Map)['price'],
    ];

    String? trialPeriod;
    for (final option in optionMaps) {
      final trial = option['trial'];
      if (trial is Map) {
        trialPeriod ??= _firstString([trial['period_duration']]);
      }
    }

    for (final source in sources) {
      if (source is! Map) continue;
      final micros = source['amount_micros'];
      if (micros is! num || micros <= 0) continue;
      final currency = _firstString([
        source['currency'],
        source['currency_code'],
      ]);
      if (currency == null || currency.length != 3) continue;
      return DesktopPlanPrice(
        planId: planId,
        amount: micros / 1000000,
        currencyCode: currency.toUpperCase(),
        trialPeriodDuration: trialPeriod,
      );
    }
    return null;
  }

  static String? _firstString(List<dynamic> candidates) {
    for (final candidate in candidates) {
      if (candidate is String && candidate.isNotEmpty) return candidate;
    }
    return null;
  }

  /// Check if user has active "pro" entitlement via REST API.
  ///
  /// Returns a [SubscriptionStatus] reflecting the current state.
  Future<SubscriptionStatus> checkEntitlement(String userId) async {
    if (!_ensureConfigured()) {
      return SubscriptionStatus.free(
        userId: userId,
        verification: EntitlementVerification.unknown,
      );
    }
    DateTime? verifiedAt;
    try {
      final response = await _dio.get('$_baseUrl/subscribers/$userId');

      if (response.statusCode == 200) {
        final data = response.data as Map<String, dynamic>;
        verifiedAt = _responseVerifiedAt(data);
        final subscriber = data['subscriber'] as Map<String, dynamic>? ?? {};
        final entitlements =
            subscriber['entitlements'] as Map<String, dynamic>? ?? {};
        final proEntitlement =
            entitlements[RevenueCatProductCatalog.entitlementId]
                as Map<String, dynamic>?;
        final productId = proEntitlement?['product_identifier'] as String?;
        final productPlanId =
            proEntitlement?['product_plan_identifier'] as String?;
        final subscriptions =
            subscriber['subscriptions'] as Map<String, dynamic>? ?? {};
        final subscription =
            RevenueCatProductCatalog.isProProduct(
              productId,
              productPlanId: productPlanId,
            )
            ? subscriptions[productId] as Map<String, dynamic>?
            : null;

        if (proEntitlement != null && subscription != null) {
          final result = _parseSubscription(
            userId,
            subscription,
            productId,
            productPlanId,
            verifiedAt,
          );
          if (result != null) return result;
        }
      }

      AppLogger.instance.event(
        LogEvents.subscriptionDesktopEntitlementTrace,
        fields: {
          'phase': LogValue.token('not_entitled'),
          'userRef': LogValue.ref(LogRef.uuid(userId)),
        },
      );
      return SubscriptionStatus.free(
        userId: userId,
        verification: EntitlementVerification.store,
        verifiedAt: verifiedAt,
      );
    } on DioException catch (e) {
      // 404 means subscriber doesn't exist yet — that's fine
      if (e.response?.statusCode == 404) {
        AppLogger.instance.event(
          LogEvents.subscriptionDesktopEntitlementTrace,
          fields: {
            'phase': LogValue.token('subscriber_missing'),
            'userRef': LogValue.ref(LogRef.uuid(userId)),
          },
        );
        return SubscriptionStatus.free(
          userId: userId,
          verification: EntitlementVerification.store,
        );
      }
      AppLogger.instance.event(
        LogEvents.subscriptionDesktopEntitlementFailed,
        fields: {
          if (e.response?.statusCode != null)
            'statusCode': LogValue.number(e.response!.statusCode!),
        },
        error: e,
        localErrorDetail: true,
      );
      return SubscriptionStatus.free(
        userId: userId,
        verification: EntitlementVerification.unknown,
      );
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.subscriptionDesktopEntitlementFailed,
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      return SubscriptionStatus.free(
        userId: userId,
        verification: EntitlementVerification.unknown,
      );
    }
  }

  /// Parse a production Pro subscription into a [SubscriptionStatus].
  /// Returns null unless product, environment, and expiry all verify.
  SubscriptionStatus? _parseSubscription(
    String userId,
    Map<String, dynamic> subscription,
    String? productId,
    String? entitlementPlanId,
    DateTime? verifiedAt,
  ) {
    final subscriptionPlanId =
        subscription['product_plan_identifier'] as String?;
    final planId = RevenueCatProductCatalog.planIdFor(
      productId,
      productPlanId: entitlementPlanId,
    );
    final subscriptionPlan = RevenueCatProductCatalog.planIdFor(
      productId,
      productPlanId: subscriptionPlanId,
    );
    final store = subscription['store'] as String?;
    if (planId == null ||
        subscriptionPlan != planId ||
        !RevenueCatProductCatalog.isProductForStore(
          productId,
          store,
          productPlanId: subscriptionPlanId,
        ) ||
        subscription['is_sandbox'] != false ||
        subscription['refunded_at'] != null) {
      return null;
    }

    final expiresAt = DateTime.tryParse(
      subscription['expires_date'] as String? ?? '',
    );
    final graceExpiresAt = DateTime.tryParse(
      subscription['grace_period_expires_date'] as String? ?? '',
    );
    if (expiresAt == null) return null;
    final accessExpiresAt =
        graceExpiresAt != null && graceExpiresAt.isAfter(expiresAt)
        ? graceExpiresAt
        : expiresAt;
    if (!accessExpiresAt.isAfter(DateTime.now())) {
      AppLogger.instance.event(
        LogEvents.subscriptionDesktopEntitlementTrace,
        fields: {
          'phase': LogValue.token('expired'),
          'plan': LogValue.token(planId),
        },
      );
      return null;
    }

    final billingIssue = subscription['billing_issues_detected_at'] != null;
    final cancelled = subscription['unsubscribe_detected_at'] != null;
    final status = billingIssue
        ? SubscriptionPlanStatus.gracePeriod
        : cancelled
        ? SubscriptionPlanStatus.cancelled
        : SubscriptionPlanStatus.active;
    final purchaseDate =
        subscription['original_purchase_date'] as String? ??
        subscription['purchase_date'] as String?;

    AppLogger.instance.event(
      LogEvents.subscriptionDesktopEntitlementOk,
      fields: {'plan': LogValue.token(planId)},
    );

    return SubscriptionStatus(
      userId: userId,
      isPro: true,
      planId: planId,
      status: status,
      expiresAt: accessExpiresAt,
      startedAt: DateTime.tryParse(purchaseDate ?? ''),
      autoRenewEnabled: !cancelled,
      originalPlatform: subscription['store'] as String?,
      verification: EntitlementVerification.store,
      verifiedAt: verifiedAt,
    );
  }

  static DateTime? _responseVerifiedAt(Map<String, dynamic> data) {
    final requestDate = DateTime.tryParse(
      data['request_date'] as String? ?? '',
    );
    if (requestDate != null) return requestDate;
    final requestDateMs = data['request_date_ms'];
    return requestDateMs is int && requestDateMs > 0
        ? DateTime.fromMillisecondsSinceEpoch(requestDateMs, isUtc: true)
        : null;
  }

  /// Poll for purchase completion after checkout opens.
  ///
  /// Checks entitlement every [_pollInterval] for up to [_pollTimeout].
  /// Returns the subscription status once pro entitlement is detected,
  /// or the last checked status on timeout.
  ///
  /// [onStatusCheck] is called on each poll with the current status,
  /// allowing UI to update (e.g., show elapsed time).
  Future<SubscriptionStatus> pollForPurchase(
    String userId, {
    void Function(SubscriptionStatus status, Duration elapsed)? onStatusCheck,
  }) async {
    if (!_ensureConfigured()) {
      return SubscriptionStatus.free(
        userId: userId,
        verification: EntitlementVerification.store,
      );
    }
    if (!_hasCheckoutAccount(userId)) {
      return SubscriptionStatus.free(
        userId: userId,
        verification: EntitlementVerification.unknown,
      );
    }
    final generation = _accountGeneration;
    final stopwatch = Stopwatch()..start();

    AppLogger.instance.event(
      LogEvents.subscriptionDesktopPurchasePollStarted,
      fields: {
        'userRef': LogValue.ref(LogRef.uuid(userId)),
        'elapsedMs': LogValue.elapsed(_pollTimeout),
      },
    );

    while (stopwatch.elapsed < _pollTimeout) {
      await Future.delayed(_pollInterval);

      if (!_hasCheckoutAccount(userId, generation: generation)) {
        return SubscriptionStatus.free(
          userId: userId,
          verification: EntitlementVerification.unknown,
        );
      }
      final status = await checkEntitlement(userId);
      if (!_hasCheckoutAccount(userId, generation: generation)) {
        return SubscriptionStatus.free(
          userId: userId,
          verification: EntitlementVerification.unknown,
        );
      }
      onStatusCheck?.call(status, stopwatch.elapsed);

      if (status.isPro) {
        AppLogger.instance.event(
          LogEvents.subscriptionDesktopPurchasePollOk,
          fields: {
            'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
            'plan': LogValue.token(status.planId),
          },
        );
        stopwatch.stop();
        return status;
      }
    }

    stopwatch.stop();
    AppLogger.instance.event(
      LogEvents.subscriptionDesktopPurchasePollTimedOut,
      fields: {'elapsedMs': LogValue.elapsed(_pollTimeout)},
    );

    return SubscriptionStatus.free(
      userId: userId,
      verification: EntitlementVerification.store,
    );
  }

  /// Get the management URL for Stripe subscriptions.
  ///
  /// RevenueCat REST API returns this in the subscriber object.
  Future<String?> getManagementUrl(String userId) async {
    if (!_ensureConfigured()) return null;
    try {
      final response = await _dio.get('$_baseUrl/subscribers/$userId');

      if (response.statusCode == 200) {
        final data = response.data as Map<String, dynamic>;
        final subscriber = data['subscriber'] as Map<String, dynamic>? ?? {};
        return subscriber['management_url'] as String?;
      }
      return null;
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.subscriptionManagementUrlFailed,
        error: e,
        localErrorDetail: true,
      );
      return null;
    }
  }

  void dispose() {
    _accountGeneration++;
    unawaited(_accountSubscription?.cancel());
    _dio.close();
  }
}
