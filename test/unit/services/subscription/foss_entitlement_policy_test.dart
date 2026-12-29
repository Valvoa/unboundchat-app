// SPDX-License-Identifier: MIT
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/services/subscription/desktop_subscription_service.dart';
import 'package:unboundchat/services/subscription/premium_features.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';
import 'package:unboundchat/services/subscription/subscription_sync_service.dart';

import '../../../helpers/deployment_fixtures.dart';
import '../../../helpers/update_manifest_adapter.dart';

class _Sync extends Mock implements SubscriptionSyncService {}

void main() {
  final now = DateTime.utc(2026, 10, 21);
  setUp(() {
    AppConfig.debugFossOverride = true;
    AppConfig.debugApplePureByokOverride = false;
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
  });
  tearDown(() {
    AppConfig.debugFossOverride = null;
    AppConfig.debugApplePureByokOverride = null;
    BackendBuildProfile.debugSelectedOverride = null;
  });

  for (final paid in [false, true]) {
    test(
      'FOSS local access is free; hosted access follows server evidence (paid=$paid)',
      () async {
        final status = paid
            ? SubscriptionStatus(
                userId: 'account',
                isPro: true,
                planId: 'pro_yearly',
                status: SubscriptionPlanStatus.active,
                expiresAt: now.add(const Duration(days: 30)),
                verifiedAt: now,
                verification: EntitlementVerification.serverBilling,
              )
            : SubscriptionStatus.free(
                userId: 'account',
                verifiedAt: now,
                verification: EntitlementVerification.serverBilling,
              );
        final sync = _Sync();
        when(() => sync.statusStream).thenAnswer((_) => const Stream.empty());
        when(sync.getCachedStatus).thenAnswer((_) async => status);
        when(sync.syncStatus).thenAnswer((_) async => status);
        final container = ProviderContainer(
          overrides: [
            currentUserProvider.overrideWithValue(
              User(
                id: 'account',
                appMetadata: {},
                userMetadata: {},
                aud: 'authenticated',
                createdAt: now.toIso8601String(),
              ),
            ),
            revenueCatServiceProvider.overrideWith(
              (_) => throw StateError('FOSS read store'),
            ),
            desktopSubscriptionServiceProvider.overrideWith(
              (_) => throw StateError('FOSS read web billing'),
            ),
            subscriptionSyncServiceProvider.overrideWithValue(sync),
            entitlementNowProvider.overrideWithValue(() => now),
            entitlementClockProvider.overrideWithValue(now),
            debugProHonoredProvider.overrideWithValue(false),
          ],
        );
        addTearDown(container.dispose);
        final observation = container.listen(
          subscriptionStatusProvider,
          (_, next) {},
          fireImmediately: true,
        );
        addTearDown(observation.close);
        await container.read(subscriptionStatusProvider.future);
        for (var i = 0; i < 5; i++) {
          await Future<void>.delayed(Duration.zero);
        }
        expect(
          container.read(subscriptionStatusProvider).requireValue.isPro,
          paid,
        );
        expect(container.read(isProProvider), paid);
        expect(container.read(syncAccessProvider), paid);
        expect(container.read(effectiveProProvider), isTrue);
        for (final feature in PremiumFeature.values.where(
          (f) => f != PremiumFeature.cloudSync,
        )) {
          expect(container.read(featureUnlockedProvider(feature)), isTrue);
        }
        expect(container.read(trialAvailableProvider), isFalse);
        expect(
          await container.read(subscriptionPackagesProvider.future),
          isEmpty,
        );
        expect(await container.read(monthlyPackageProvider.future), isNull);
        expect(await container.read(yearlyPackageProvider.future), isNull);
        verify(sync.syncStatus).called(1);
      },
    );
  }

  test(
    'FOSS refuses desktop checkout and price reads even with configured keys',
    () async {
      var launches = 0;
      final http = UpdateManifestAdapter();
      final service = DesktopSubscriptionService(
        dio: Dio()..httpClientAdapter = http,
        webApiKey: 'synthetic',
        webPurchaseLinkToken: 'synthetic',
        urlLauncher: (_, {required mode}) async {
          launches++;
          return true;
        },
      );
      addTearDown(service.dispose);
      expect(service.isConfigured, isFalse);
      expect(await service.openCheckout('account'), isFalse);
      expect((await service.fetchPlanPrices()).isEmpty, isTrue);
      expect(launches, 0);
      expect(http.requests, 0);
    },
  );
}
