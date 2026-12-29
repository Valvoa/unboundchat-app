// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unbound_platform/src/billing.dart';
import 'package:unbound_platform/unbound_platform.dart';

const _context = {
  'offeringIdentifier': 'default',
  'placementIdentifier': 'placement',
  'targetingContext': null,
};
const _product = {
  'identifier': 'pro_subscription:yearly-plan',
  'description': 'Yearly',
  'title': 'Yearly',
  'price': 40.0,
  'priceString': '€40',
  'currencyCode': 'EUR',
  'subscriptionPeriod': 'P1Y',
  'introPrice': {
    'price': 0.0,
    'priceString': '€0',
    'period': 'P1M',
    'cycles': 1,
    'periodUnit': 'MONTH',
    'periodNumberOfUnits': 1,
  },
};
const _entitlement = {
  'identifier': 'UnboundChat Pro',
  'isActive': true,
  'willRenew': true,
  'latestPurchaseDate': '2026-10-21T00:00:00Z',
  'originalPurchaseDate': '2026-10-01T00:00:00Z',
  'productIdentifier': 'pro_subscription',
  'productPlanIdentifier': 'yearly-plan',
  'isSandbox': false,
  'store': 'PLAY_STORE',
  'expirationDate': '2099-10-21T00:00:00Z',
};
const _customer = {
  'entitlements': {
    'all': {'UnboundChat Pro': _entitlement},
    'active': {'UnboundChat Pro': _entitlement},
  },
  'subscriptionsByProductIdentifier': {
    'pro_subscription': {
      'productIdentifier': 'pro_subscription',
      'purchaseDate': '2026-10-21T00:00:00Z',
      'isSandbox': false,
      'isActive': true,
      'willRenew': true,
      'storeTransactionId': 'transaction-evidence',
    },
  },
  'allPurchaseDates': <String, String>{},
  'activeSubscriptions': <String>[],
  'allPurchasedProductIdentifiers': <String>[],
  'nonSubscriptionTransactions': <Object>[],
  'firstSeen': '2026-10-01T00:00:00Z',
  'originalAppUserId': 'account',
  'allExpirationDates': <String, String>{},
  'requestDate': '2026-10-21T00:00:00Z',
  'managementURL': 'https://example.invalid/manage',
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('purchases_flutter');
  final calls = <MethodCall>[];
  Object? error;
  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    calls.clear();
    error = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          if (error != null) throw error!;
          return switch (call.method) {
            'getAppUserID' => 'account',
            'getOfferings' => {
              'all': <String, Object>{},
              'current': {
                'identifier': 'default',
                'serverDescription': 'Default',
                'metadata': <String, Object>{},
                'availablePackages': [
                  {
                    'identifier': 'year',
                    'packageType': 'ANNUAL',
                    'product': _product,
                    'presentedOfferingContext': _context,
                  },
                ],
              },
            },
            'getProductInfo' => [_product],
            'getCustomerInfo' || 'restorePurchases' || 'logOut' => _customer,
            'logIn' => {'customerInfo': _customer, 'created': false},
            'purchasePackage' || 'purchaseProduct' => {
              'customerInfo': _customer,
              'productIdentifier': 'pro_subscription:yearly-plan',
              'transaction': {
                'transactionIdentifier': 'synthetic',
                'productIdentifier': 'pro_subscription:yearly-plan',
                'purchaseDate': '2026-10-21T00:00:00Z',
              },
            },
            _ => null,
          };
        });
  });
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test(
    'Play adapter preserves native selection context and entitlement evidence',
    () async {
      final adapter = PlayBilling();
      await adapter.setDebugLogLevel();
      await adapter.configure('synthetic');
      expect(
        (calls.singleWhere((c) => c.method == 'setupPurchases').arguments
            as Map)['appUserId'],
        isNull,
      );
      expect(await adapter.appUserId(), 'account');
      final customer = await adapter.logIn('account');
      final entitlement = customer.activeEntitlements['UnboundChat Pro']!;
      expect(entitlement.storeTransactionId, 'transaction-evidence');
      expect(entitlement.store, BillingStore.playStore);
      expect(entitlement.productPlanIdentifier, 'yearly-plan');
      expect(entitlement.expirationDate, '2099-10-21T00:00:00Z');
      expect(customer.requestDate, '2026-10-21T00:00:00Z');
      final package = (await adapter.packages()).single;
      expect(package.packageType, BillingPeriod.annual);
      expect(package.storeProduct.hasIntroductoryPrice, isTrue);
      expect(package.storeProduct.priceString, '€40');
      await adapter.purchasePackage(package);
      expect(
        (calls.last.arguments as Map)['presentedOfferingContext'],
        _context,
      );
      expect((await adapter.restore()).originalAppUserId, 'account');
      final tips = await adapter.tipProducts(['tip']);
      expect((calls.last.arguments as Map)['type'], 'nonSubscription');
      await adapter.purchaseTip(tips.single);
      expect(calls.last.method, 'purchaseProduct');
      await adapter.logOut();
      expect(calls.last.method, 'logOut');
    },
  );

  test(
    'native callbacks stay SDK-free and duplicate registration is harmless',
    () async {
      final adapter = PlayBilling();
      final observed = <BillingCustomer>[];
      void listener(BillingCustomer customer) => observed.add(customer);
      adapter.addCustomerListener(listener);
      adapter.addCustomerListener(listener);
      observed.clear();
      Future<void> emit() async {
        await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .handlePlatformMessage(
              channel.name,
              const StandardMethodCodec().encodeMethodCall(
                const MethodCall('Purchases-CustomerInfoUpdated', _customer),
              ),
              null,
            );
      }

      await emit();
      expect(observed, hasLength(1));
      expect(
        observed.single.activeEntitlements['UnboundChat Pro']!.store,
        BillingStore.playStore,
      );
      adapter.removeCustomerListener(listener);
      await emit();
      expect(observed, hasLength(1));
    },
  );

  test('only a forced customer read discards the store cache first', () async {
    final adapter = PlayBilling();
    await adapter.customer();
    expect(calls.map((c) => c.method), ['getCustomerInfo']);
    calls.clear();
    final customer = await adapter.customer(forceRefresh: true);
    expect(calls.map((c) => c.method), [
      'invalidateCustomerInfoCache',
      'getCustomerInfo',
    ]);
    expect(customer.originalAppUserId, 'account');
  });

  test('vendor cancellation and failure become app-owned codes', () async {
    final adapter = PlayBilling();
    error = PlatformException(code: '1', message: 'Cancelled');
    await expectLater(
      adapter.restore(),
      throwsA(
        isA<BillingException>()
            .having((e) => e.status, 'status', PlatformStatus.cancelled)
            .having((e) => e.code, 'code', 'purchaseCancelledError'),
      ),
    );
    error = PlatformException(code: '2', message: 'Store failed');
    await expectLater(
      adapter.customer(),
      throwsA(
        isA<BillingException>().having(
          (e) => e.status,
          'status',
          PlatformStatus.failed,
        ),
      ),
    );
  });
}
