// SPDX-License-Identifier: MIT
import 'package:unbound_platform/unbound_platform.dart';

import '../../../core/errors/exceptions.dart';
import '../../../core/config/app_config.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../../../services/subscription/revenuecat_service.dart';
import 'tip_product.dart';

/// Outcome of a Tip Jar purchase attempt.
enum TipPurchaseResult { success, cancelled, failure, unavailable }

/// Thrown when the underlying purchase SDK has not been configured (e.g.
/// missing API key in development). The Tip Jar UI degrades gracefully on
/// this — calling any `Purchases.*` method without configuration would
/// otherwise raise a fatal Swift/Java error.
class TipJarUnavailableException with LoggableError implements Exception {
  const TipJarUnavailableException();

  @override
  String get errorCode => AppErrorCode.tipJarUnavailable;

  @override
  String toString() =>
      'TipJarUnavailableException: RevenueCat SDK is not configured';
}

/// Repository for the Apple Tip Jar (consumable IAPs via RevenueCat).
///
/// Tips are cosmetic — they unlock no features, grant no entitlements, and
/// are not synced across devices. The repository fetches localized product
/// info from the App Store and processes purchases.
class TipJarRepository {
  final RevenueCatService _revenueCat;

  TipJarRepository(this._revenueCat);

  BillingPort get _billing => _revenueCat.billing;

  /// Fetch the three tip products from the App Store, sorted by price ascending.
  Future<List<TipProduct>> loadProducts() async {
    if (!AppConfig.kTipJarEnabled || !_billing.supported) {
      AppLogger.instance.event(LogEvents.subscriptionTipProductsLoadBlocked);
      throw const TipJarUnavailableException();
    }
    try {
      // Configuration is single-flight and may already be in progress at startup.
      // Never issue a store request until that shared operation has settled.
      await _revenueCat.initialize();
      if (!_revenueCat.isSdkConfigured) {
        AppLogger.instance.event(LogEvents.subscriptionTipProductsLoadBlocked);
        throw const TipJarUnavailableException();
      }
      final products = await _billing.tipProducts(
        RevenueCatService.tipJarProductIds,
      );

      AppLogger.instance.event(
        LogEvents.subscriptionTipProductsLoadOk,
        fields: {'productCount': LogValue.count(products.length)},
      );

      final byId = {for (final p in products) p.identifier: p};

      final result = <TipProduct>[];
      for (final entry in const [
        (RevenueCatService.tipSmallProductId, TipTier.small),
        (RevenueCatService.tipMediumProductId, TipTier.medium),
        (RevenueCatService.tipLargeProductId, TipTier.large),
      ]) {
        final product = byId[entry.$1];
        if (product != null) {
          result.add(TipProduct(tier: entry.$2, storeProduct: product));
        } else {
          AppLogger.instance.event(
            LogEvents.subscriptionTipProductsLoadDegraded,
            fields: {
              'state': LogValue.token('product_missing'),
              'tier': LogValue.name(entry.$2),
            },
          );
        }
      }
      // Treat zero products as "unavailable" rather than an error: this is
      // the expected state when IAPs haven't been submitted/approved in App
      // Store Connect yet, or when the sandbox hasn't propagated them. The
      // App Review reviewer saw "Could not load tips" because of exactly
      // this case — we now surface the unavailable copy instead.
      if (result.isEmpty) {
        AppLogger.instance.event(
          LogEvents.subscriptionTipProductsLoadDegraded,
          fields: {
            'state': LogValue.token('empty_response'),
            'productCount': LogValue.count(result.length),
          },
        );
        throw const TipJarUnavailableException();
      }
      return result;
    } on TipJarUnavailableException {
      rethrow;
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.subscriptionTipProductsLoadFailed,
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      rethrow;
    }
  }

  /// Purchase a tip. The product is consumable — RevenueCat finishes
  /// the StoreKit transaction automatically once the purchase resolves.
  Future<TipPurchaseResult> purchase(TipProduct product) async {
    if (!AppConfig.kTipJarEnabled ||
        !_billing.supported ||
        !_revenueCat.isSdkConfigured) {
      AppLogger.instance.event(
        LogEvents.subscriptionTipPurchaseBlocked,
        fields: {'tier': LogValue.name(product.tier)},
      );
      return TipPurchaseResult.unavailable;
    }
    try {
      AppLogger.instance.event(
        LogEvents.subscriptionTipPurchaseStarted,
        fields: {'tier': LogValue.name(product.tier)},
      );
      await _billing.purchaseTip(product.storeProduct);
      AppLogger.instance.event(
        LogEvents.subscriptionTipPurchaseOk,
        fields: {'tier': LogValue.name(product.tier)},
      );
      return TipPurchaseResult.success;
    } on BillingException catch (e, stackTrace) {
      final code = e.code;
      if (e.status == PlatformStatus.cancelled) {
        AppLogger.instance.event(
          LogEvents.subscriptionTipPurchaseObserved,
          fields: {
            'tier': LogValue.name(product.tier),
            'state': LogValue.token('cancelled'),
          },
        );
        return TipPurchaseResult.cancelled;
      }
      AppLogger.instance.event(
        LogEvents.subscriptionTipPurchaseFailed,
        fields: {
          'tier': LogValue.name(product.tier),
          'purchaseCode': LogValue.token(code),
        },
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      return TipPurchaseResult.failure;
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.subscriptionTipPurchaseFailed,
        fields: {'tier': LogValue.name(product.tier)},
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      return TipPurchaseResult.failure;
    }
  }
}
