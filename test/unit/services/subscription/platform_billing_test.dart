// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/services/subscription/revenuecat_service.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';

import '../../../helpers/fake_billing_port.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import '../../../helpers/deployment_fixtures.dart';
// ignore: avoid_relative_lib_imports
import '../../../../packages/platform_foss/lib/unbound_platform.dart' as foss;

class _Service extends RevenueCatService {
  _Service(BillingPort billing)
    : super(
        SupabaseClient('https://example.invalid', 'synthetic'),
        billing: billing,
      );
  @override
  String get storeApiKey => 'synthetic-store-key';
}

class _RejectedOfferings extends FakeBillingPort {
  @override
  Future<List<BillingPackage>> packages() async => throw const BillingException(
    PlatformStatus.failed,
    code: 'configurationError',
    message: 'PRIVATE_STORE',
  );
}

const monthly = BillingPackage(
  'month',
  BillingPeriod.monthly,
  BillingProduct('monthly', 'Monthly', 'Monthly', 5, '€5', 'EUR'),
);
const annual = BillingPackage(
  'year',
  BillingPeriod.annual,
  BillingProduct('yearly', 'Yearly', 'Yearly', 40, '€40', 'EUR'),
);

void main() {
  test('offerings failure carries the typed store diagnosis', () async {
    final service = _Service(_RejectedOfferings());
    addTearDown(service.dispose);
    await service.initialize();
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    expect(await service.getOfferings(), isEmpty);
    expect(logs.join(), contains('event=subscription.offerings_load.failed'));
    expect(logs.join(), contains('errorCode=subscription_store_configuration'));
    expect(logs.join(), contains('providerCode=configuration_error'));
    expect(logs.join(), isNot(contains('PRIVATE_STORE')));
  });

  setUp(
    () => BackendBuildProfile.debugSelectedOverride =
        DeploymentFixtures.production,
  );
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);
  tearDown(() => AppConfig.debugFossOverride = null);

  test(
    'initialize keeps anonymous-first calls and removes the exact listener',
    () async {
      final port = FakeBillingPort();
      final service = _Service(port);
      await service.initialize();
      expect(port.calls, [
        'log',
        'configure',
        'identity',
        'listen',
        'customer',
      ]);
      expect(service.isSdkConfigured, isTrue);
      service.dispose();
      expect(port.calls.last, 'unlisten');
      expect(port.listeners, isEmpty);
    },
  );

  test(
    'catalog, price cadence, purchase and restore use the same port',
    () async {
      final port = FakeBillingPort()..offering = [monthly, annual];
      final service = _Service(port);
      addTearDown(service.dispose);
      await service.initialize();
      expect(await service.settleAccountIdentity('account'), isTrue);
      expect(await service.getOfferings(), [monthly, annual]);
      expect(await service.getMonthlyPackage(), monthly);
      expect(await service.getYearlyPackage(), annual);
      expect(await service.purchasePackage(annual), isA<PurchaseSuccess>());
      expect(await service.restorePurchases(), isA<PurchaseFailure>());
      expect(port.calls.where((c) => c == 'packages'), hasLength(3));
      expect(port.calls, containsAllInOrder(['purchase', 'restore']));
      expect(await service.settleAccountIdentity('account'), isTrue);
      expect(port.calls, contains('login'));
      expect(await service.unlinkFromAccount(), isTrue);
      expect(port.calls, contains('logout'));
    },
  );

  test(
    'cancellation and store error codes retain their existing outcomes',
    () async {
      final port = FakeBillingPort();
      final service = _Service(port);
      addTearDown(service.dispose);
      await service.initialize();
      expect(await service.settleAccountIdentity('account'), isTrue);
      port.purchaseError = const BillingException(
        PlatformStatus.cancelled,
        code: 'purchaseCancelledError',
      );
      expect(await service.purchasePackage(annual), isA<PurchaseCancelled>());
      port.purchaseError = const BillingException(
        PlatformStatus.failed,
        code: 'storeProblemError',
        message: 'Store unavailable',
      );
      final result = await service.purchasePackage(annual) as PurchaseFailure;
      expect(result.errorCode, 'storeProblemError');
    },
  );

  test('FOSS never configures or reads the purchase port', () async {
    AppConfig.debugFossOverride = true;
    final port = FakeBillingPort();
    final service = _Service(port);
    addTearDown(service.dispose);
    await service.initialize();
    expect(await service.getOfferings(), isEmpty);
    expect(await service.purchasePackage(annual), isA<PurchaseFailure>());
    expect(await service.restorePurchases(), isA<PurchaseFailure>());
    expect(port.calls, isEmpty);
    expect(service.currentStatus.isPro, isFalse);
    expect(foss.platformBilling.supported, isFalse);
    await expectLater(
      foss.platformBilling.configure('synthetic'),
      throwsA(
        isA<BillingException>().having(
          (e) => e.status,
          'status',
          PlatformStatus.unsupported,
        ),
      ),
    );
  });
}
