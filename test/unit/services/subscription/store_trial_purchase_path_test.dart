// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:unboundchat/services/subscription/revenuecat_service.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';
import 'package:unboundchat/services/subscription/subscription_sync_service.dart';

class _MockRevenueCatService extends Mock implements RevenueCatService {}

class _MockSubscriptionSyncService extends Mock
    implements SubscriptionSyncService {}

class _MockPackage extends Mock implements BillingPackage {}

void main() {
  test('subscription notifier purchases packages through RevenueCat', () async {
    final revenueCat = _MockRevenueCatService();
    final syncService = _MockSubscriptionSyncService();
    final package = _MockPackage();
    final free = SubscriptionStatus.free();

    when(() => syncService.getCachedStatus()).thenAnswer((_) async => free);
    when(
      () => revenueCat.purchasePackage(package),
    ).thenAnswer((_) async => const PurchaseCancelled());

    final container = ProviderContainer(
      overrides: [
        revenueCatServiceProvider.overrideWithValue(revenueCat),
        subscriptionSyncServiceProvider.overrideWithValue(syncService),
      ],
    );
    addTearDown(container.dispose);

    await container.read(subscriptionNotifierProvider.future);
    final result = await container
        .read(subscriptionNotifierProvider.notifier)
        .purchase(package);

    expect(result, isA<PurchaseCancelled>());
    verify(() => revenueCat.purchasePackage(package)).called(1);
  });

  test('held migration revokes authenticated self-grant execution', () {
    final sql = File(
      'supabase/migrations/'
      '20260724130000_revoke_start_own_trial_client_execute.sql',
    ).readAsStringSync();

    expect(
      sql,
      contains(
        'REVOKE EXECUTE ON FUNCTION public.start_own_trial(text) '
        'FROM authenticated;',
      ),
    );
    expect(sql, contains('MUST NOT be deployed'));
    expect(sql, contains('full production adoption'));
  });
}
