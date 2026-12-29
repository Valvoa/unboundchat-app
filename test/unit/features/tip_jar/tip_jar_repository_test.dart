// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/features/tip_jar/presentation/providers/tip_jar_providers.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/features/tip_jar/data/tip_jar_repository.dart';
import 'package:unboundchat/features/tip_jar/data/tip_product.dart';
import 'package:unboundchat/services/subscription/revenuecat_service.dart';

import '../../../helpers/fake_billing_port.dart';
import '../../../helpers/deployment_fixtures.dart';

class _Service extends RevenueCatService {
  _Service(BillingPort port)
    : super(
        SupabaseClient('https://example.invalid', 'synthetic'),
        billing: port,
      );
  Completer<void>? initialization;
  var configured = true;
  var initializeCalls = 0;
  @override
  Future<void> initialize() async {
    initializeCalls++;
    await initialization?.future;
  }

  @override
  bool get isSdkConfigured => configured;
}

const small = BillingProduct(
  RevenueCatService.tipSmallProductId,
  'Small',
  'Small',
  1,
  '€1',
  'EUR',
);
const large = BillingProduct(
  RevenueCatService.tipLargeProductId,
  'Large',
  'Large',
  5,
  '€5',
  'EUR',
);

void main() {
  setUp(
    () => BackendBuildProfile.debugSelectedOverride =
        DeploymentFixtures.production,
  );
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);
  setUp(() => AppConfig.debugApplePureByokOverride = true);
  tearDown(() {
    AppConfig.debugApplePureByokOverride = null;
    AppConfig.debugFossOverride = null;
  });

  test('loading joins initialization before checking configuration', () async {
    final port = FakeBillingPort()..tips = [small];
    final service = _Service(port)
      ..configured = false
      ..initialization = Completer<void>();
    addTearDown(service.dispose);
    var settled = false;
    final loading = TipJarRepository(service).loadProducts().then((value) {
      settled = true;
      return value;
    });
    // Attach the assertion before yielding so the old early rejection is observed.
    final result = expectLater(loading, completion(hasLength(1)));
    await Future<void>.delayed(Duration.zero);
    expect(settled, isFalse);
    expect(port.calls, isEmpty);
    service.configured = true;
    service.initialization!.complete();
    await result;
    expect(service.initializeCalls, 1);
    expect(port.calls, ['tips']);
  });

  test('reopening reloads a transiently unavailable catalog', () async {
    final port = FakeBillingPort();
    final service = _Service(port);
    addTearDown(service.dispose);
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        tipJarRepositoryProvider.overrideWithValue(TipJarRepository(service)),
      ],
    );
    addTearDown(container.dispose);
    final first = container.listen(tipProductsProvider, (_, _) {});
    await expectLater(
      container.read(tipProductsProvider.future),
      throwsA(isA<TipJarUnavailableException>()),
    );
    first.close();
    await container.pump();
    port.tips = [small];
    final reopened = container.listen(tipProductsProvider, (_, _) {});
    addTearDown(reopened.close);
    expect(await container.read(tipProductsProvider.future), hasLength(1));
    expect(port.calls, ['tips', 'tips']);
  });

  test('tip catalog and purchase use the port and keep tier order', () async {
    final port = FakeBillingPort()..tips = [large, small];
    final service = _Service(port);
    addTearDown(service.dispose);
    final repo = TipJarRepository(service);
    final products = await repo.loadProducts();
    expect(products.map((p) => p.tier), [TipTier.small, TipTier.large]);
    expect(products.first.displayPrice, '€1');
    expect(await repo.purchase(products.first), TipPurchaseResult.success);
    expect(port.calls, ['tips', 'tip']);
  });

  test(
    'empty tips and cancellation preserve unavailable and cancelled',
    () async {
      final port = FakeBillingPort();
      final service = _Service(port);
      addTearDown(service.dispose);
      final repo = TipJarRepository(service);
      await expectLater(
        repo.loadProducts(),
        throwsA(isA<TipJarUnavailableException>()),
      );
      port.purchaseError = const BillingException(
        PlatformStatus.cancelled,
        code: 'purchaseCancelledError',
      );
      expect(
        await repo.purchase(
          const TipProduct(tier: TipTier.small, storeProduct: small),
        ),
        TipPurchaseResult.cancelled,
      );
    },
  );

  test(
    'FOSS cannot load tips or purchase even with a configured service',
    () async {
      AppConfig.debugFossOverride = true;
      final port = FakeBillingPort()..tips = [small];
      final service = _Service(port);
      addTearDown(service.dispose);
      final repo = TipJarRepository(service);
      await expectLater(
        repo.loadProducts(),
        throwsA(isA<TipJarUnavailableException>()),
      );
      expect(
        await repo.purchase(
          const TipProduct(tier: TipTier.small, storeProduct: small),
        ),
        TipPurchaseResult.unavailable,
      );
      expect(port.calls, isEmpty);
      expect(service.initializeCalls, 0);
    },
  );
}
