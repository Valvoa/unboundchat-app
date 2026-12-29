// SPDX-License-Identifier: MIT
import '../../../helpers/deployment_fixtures.dart';

import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/services/subscription/revenuecat_service.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';

const _fakeKey = 'synthetic-internal-staging-gate-key';

BackendBuildProfile _internalProfile() {
  return DeploymentFixtures.validateForTesting(
    values: <String, Object?>{
      BackendBuildProfileDefines.profile:
          BackendBuildProfile.internalStagingMarker,
      BackendBuildProfileDefines.hermesEnvironment: 'staging',
      BackendBuildProfileDefines.hermesRelayOrigin:
          DeploymentFixtures.internalStagingHermesRelayOrigin,
      BackendBuildProfileDefines.supabaseUrl:
          DeploymentFixtures.internalStagingSupabaseUrl,
      BackendBuildProfileDefines.supabasePublishableKey: _fakeKey,
      BackendBuildProfileDefines.firebaseProjectId:
          DeploymentFixtures.internalStagingFirebaseProjectId,
      BackendBuildProfileDefines.firebaseProjectNumber:
          DeploymentFixtures.internalStagingFirebaseProjectNumber,
      BackendBuildProfileDefines.firebaseAppId:
          DeploymentFixtures.internalStagingFirebaseAppId,
      BackendBuildProfileDefines.androidPackageName:
          DeploymentFixtures.internalStagingAndroidPackageName,
      BackendBuildProfileDefines.googleWebClientId:
          DeploymentFixtures.internalStagingGoogleWebClientId,
      BackendBuildProfileDefines.revenueCatEnabled: false,
      BackendBuildProfileDefines.sentryEnabled: false,
      BackendBuildProfileDefines.serverFreeTierEnabled: false,
    },
    flutterAppFlavor: BackendBuildProfile.internalStagingFlutterFlavor,
    expectedPublishableKeySha256: sha256
        .convert(utf8.encode(_fakeKey))
        .toString(),
  );
}

final class _RecordingRevenueCatService extends RevenueCatService {
  _RecordingRevenueCatService(super.supabase);

  int logLevelCalls = 0;
  int configureCalls = 0;
  int listenerCalls = 0;
  int loginCalls = 0;
  int logoutCalls = 0;

  @override
  String? get storeApiKey =>
      RevenueCatService.storeApiKeyForPlatform(TargetPlatform.android);

  @override
  Future<void> setSdkLogLevel() async {
    logLevelCalls++;
  }

  @override
  Future<void> configureSdk(String configuration) async {
    configureCalls++;
  }

  @override
  void addCustomerInfoUpdateListener(void Function(BillingCustomer) listener) {
    listenerCalls++;
  }

  @override
  Future<BillingCustomer> logInCustomer(String userId) async {
    loginCalls++;
    throw StateError('disabled login was called');
  }

  @override
  Future<void> logOutCustomer() async {
    logoutCalls++;
  }
}

void main() {
  setUp(
    () => BackendBuildProfile.debugSelectedOverride =
        DeploymentFixtures.production,
  );
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);
  setUp(() {
    BackendBuildProfile.debugSelectedOverride = _internalProfile();
    AppConfig.debugApplePureByokOverride = false;
  });

  tearDown(() {
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
    AppConfig.debugApplePureByokOverride = null;
  });

  test('profile disables billing, subscriptions, and server free tier', () {
    expect(AppConfig.kRevenueCatEnabled, isFalse);
    expect(AppConfig.kSubscriptionsEnabled, isFalse);
    expect(AppConfig.kServerFreeTierEnabled, isFalse);
    expect(AppConfig.kTipJarEnabled, isFalse);
  });

  test('Android-capable RevenueCat path makes zero SDK calls', () async {
    final supabase = SupabaseClient('https://example.supabase.co', 'anon-key');
    final service = _RecordingRevenueCatService(supabase);
    addTearDown(service.dispose);

    await service.initialize();
    const user = User(
      id: 'user-a',
      appMetadata: {},
      userMetadata: null,
      aud: 'authenticated',
      createdAt: '',
    );
    final authState = AuthState(
      AuthChangeEvent.signedIn,
      Session(accessToken: 'test-token', tokenType: 'bearer', user: user),
    );
    service.prepareForAuthStateChange(authState);
    await service.onAuthStateChange(authState);

    expect(service.isSdkConfigured, isFalse);
    expect(service.logLevelCalls, 0);
    expect(service.configureCalls, 0);
    expect(service.listenerCalls, 0);
    expect(service.loginCalls, 0);
    expect(service.logoutCalls, 0);
  });

  test(
    'status and auth lifecycle do not mount billing service chains',
    () async {
      var revenueCatReads = 0;
      var syncReads = 0;
      final supabase = SupabaseClient(
        'https://example.supabase.co',
        'anon-key',
      );
      final revenueCat = _RecordingRevenueCatService(supabase);
      addTearDown(revenueCat.dispose);
      final container = ProviderContainer(
        overrides: [
          supabaseReadyProvider.overrideWithValue(true),
          revenueCatServiceProvider.overrideWith((_) {
            revenueCatReads++;
            return revenueCat;
          }),
          subscriptionSyncServiceProvider.overrideWith((_) {
            syncReads++;
            throw StateError('disabled sync service was mounted');
          }),
        ],
      );
      addTearDown(container.dispose);

      container.read(subscriptionAuthLifecycleProvider);
      final statusReady = Completer<SubscriptionStatus>();
      final statusSubscription = container.listen(subscriptionStatusProvider, (
        previous,
        current,
      ) {
        if (current case AsyncData(:final value)) {
          statusReady.complete(value);
        }
      }, fireImmediately: true);
      addTearDown(statusSubscription.close);
      final status = await statusReady.future;

      expect(status.isPro, isFalse);
      expect(revenueCatReads, 0);
      expect(syncReads, 0);
    },
  );
}
