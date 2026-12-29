// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:platform_api/platform_api.dart';
import 'package:purchases_flutter/purchases_flutter.dart' as sdk;

/// Thin anonymous-first adapter; account fences remain in the host service.
final class PlayBilling implements BillingPort {
  /// Creates no native state until configure is called.
  PlayBilling();

  final _packages = Expando<sdk.Package>();
  final _products = Expando<sdk.StoreProduct>();
  final _listeners =
      <void Function(BillingCustomer), sdk.CustomerInfoUpdateListener>{};

  @override
  bool get supported =>
      !kIsWeb &&
      const {
        TargetPlatform.android,
        TargetPlatform.iOS,
        TargetPlatform.macOS,
      }.contains(defaultTargetPlatform);

  Future<T> _call<T>(Future<T> Function() operation) async {
    if (!supported) {
      throw const BillingException(
        PlatformStatus.unsupported,
        code: 'unsupported',
      );
    }
    try {
      return await operation();
    } on TimeoutException {
      throw const BillingException(PlatformStatus.timedOut, code: 'timedOut');
    } on MissingPluginException {
      throw const BillingException(
        PlatformStatus.unavailable,
        code: 'unavailable',
      );
    } on PlatformException catch (error) {
      final code = sdk.PurchasesErrorHelper.getErrorCode(error);
      throw BillingException(
        code == sdk.PurchasesErrorCode.purchaseCancelledError
            ? PlatformStatus.cancelled
            : PlatformStatus.failed,
        code: code.name,
        message: error.message,
      );
    } on BillingException {
      rethrow;
    } on Object {
      throw const BillingException(
        PlatformStatus.failed,
        code: 'storeOperationError',
      );
    }
  }

  @override
  Future<void> setDebugLogLevel() =>
      _call(() => sdk.Purchases.setLogLevel(sdk.LogLevel.debug));
  @override
  Future<void> configure(String apiKey) =>
      _call(() => sdk.Purchases.configure(sdk.PurchasesConfiguration(apiKey)));
  @override
  void addCustomerListener(void Function(BillingCustomer) listener) {
    if (_listeners.containsKey(listener)) return;
    void callback(sdk.CustomerInfo info) => listener(_customer(info));
    _listeners[listener] = callback;
    sdk.Purchases.addCustomerInfoUpdateListener(callback);
  }

  @override
  void removeCustomerListener(void Function(BillingCustomer) listener) {
    final callback = _listeners.remove(listener);
    if (callback != null)
      sdk.Purchases.removeCustomerInfoUpdateListener(callback);
  }

  @override
  Future<String> appUserId() => _call(() => sdk.Purchases.appUserID);
  @override
  Future<BillingCustomer> logIn(String userId) => _call(
    () async => _customer((await sdk.Purchases.logIn(userId)).customerInfo),
  );
  @override
  Future<void> logOut() => _call(() async {
    await sdk.Purchases.logOut();
  });
  @override
  Future<BillingCustomer> customer({bool forceRefresh = false}) =>
      _call(() async {
        if (forceRefresh) await sdk.Purchases.invalidateCustomerInfoCache();
        return _customer(await sdk.Purchases.getCustomerInfo());
      });
  @override
  Future<List<BillingPackage>> packages() => _call(() async {
    final offering = (await sdk.Purchases.getOfferings()).current;
    return [
      for (final item in offering?.availablePackages ?? <sdk.Package>[])
        _package(item),
    ];
  });

  BillingProduct _product(sdk.StoreProduct product) {
    final quote = BillingProduct(
      product.identifier,
      product.description,
      product.title,
      product.price,
      product.priceString,
      product.currencyCode,
      subscriptionPeriod: product.subscriptionPeriod,
      hasIntroductoryPrice: product.introductoryPrice != null,
    );
    _products[quote] = product;
    return quote;
  }

  BillingPackage _package(sdk.Package package) {
    final quote = BillingPackage(
      package.identifier,
      switch (package.packageType) {
        sdk.PackageType.monthly => BillingPeriod.monthly,
        sdk.PackageType.annual => BillingPeriod.annual,
        _ => BillingPeriod.other,
      },
      _product(package.storeProduct),
    );
    _packages[quote] = package;
    return quote;
  }

  @override
  Future<BillingCustomer> purchasePackage(BillingPackage package) =>
      _call(() async {
        final selection = _packages[package];
        if (selection == null)
          throw const BillingException(
            PlatformStatus.unavailable,
            code: 'selectionUnavailable',
          );
        // Keep the existing package purchase path and native offering context.
        return _customer(
          (await sdk.Purchases.purchasePackage(selection)).customerInfo,
        );
      });
  @override
  Future<BillingCustomer> restore() =>
      _call(() async => _customer(await sdk.Purchases.restorePurchases()));
  @override
  Future<List<BillingProduct>> tipProducts(List<String> identifiers) =>
      _call(() async {
        final products = await sdk.Purchases.getProducts(
          identifiers,
          productCategory: sdk.ProductCategory.nonSubscription,
        );
        return products.map(_product).toList();
      });
  @override
  Future<void> purchaseTip(BillingProduct product) => _call(() async {
    final selection = _products[product];
    if (selection == null)
      throw const BillingException(
        PlatformStatus.unavailable,
        code: 'selectionUnavailable',
      );
    await sdk.Purchases.purchase(sdk.PurchaseParams.storeProduct(selection));
  });
}

BillingCustomer _customer(sdk.CustomerInfo info) => BillingCustomer(
  activeEntitlements: info.entitlements.active.map(
    (id, entitlement) => MapEntry(
      id,
      BillingEntitlement(
        productIdentifier: entitlement.productIdentifier,
        productPlanIdentifier: entitlement.productPlanIdentifier,
        storeTransactionId:
            (info.subscriptionsByProductIdentifier[entitlement
                        .productIdentifier] ??
                    info.subscriptionsByProductIdentifier['${entitlement.productIdentifier}:${entitlement.productPlanIdentifier}'])
                ?.storeTransactionId,
        store: switch (entitlement.store) {
          sdk.Store.playStore => BillingStore.playStore,
          sdk.Store.rcBilling => BillingStore.rcBilling,
          _ => BillingStore.other,
        },
        storeName: entitlement.store.name,
        isActive: entitlement.isActive,
        willRenew: entitlement.willRenew,
        isSandbox: entitlement.isSandbox,
        originalPurchaseDate: entitlement.originalPurchaseDate,
        expirationDate: entitlement.expirationDate,
        billingIssueDetectedAt: entitlement.billingIssueDetectedAt,
      ),
    ),
  ),
  originalAppUserId: info.originalAppUserId,
  requestDate: info.requestDate,
  managementURL: info.managementURL,
);
