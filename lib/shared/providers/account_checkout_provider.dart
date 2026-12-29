// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/config/platform_ui.dart';
import '../../core/config/supabase_providers.dart';
import '../../core/errors/exceptions.dart';
import '../../services/anon_auth/anon_credential_service.dart';
import '../../services/subscription/subscription_providers.dart';
import '../../services/subscription/subscription_status.dart';

/// This tree has no direct-APK billing discriminator. Do not guess from a
/// failed store lookup: store unavailability is not a billing mode.
final accountUsesWebBillingProvider = Provider<bool>(
  (ref) =>
      PlatformUI.isDesktop &&
      defaultTargetPlatform != TargetPlatform.macOS &&
      defaultTargetPlatform != TargetPlatform.iOS,
);

final accountGateDisplayEmailProvider = Provider<String?>((ref) {
  final email = ref.watch(currentUserProvider)?.email;
  return AnonCredentialService.isAnonymousEmail(email) ? null : email;
});

/// Settles the SDK identity and refreshes both entitlement sources before a
/// checkout can be offered. The caller supplies the finite interaction budget.
final accountCheckoutPreparationProvider = Provider<Future<bool> Function()>(
  (ref) => () async {
    final userId = ref.read(currentUserProvider)?.id;
    if (userId == null) {
      throw const AccountCheckoutUnavailable(
        AppErrorCode.accountCheckoutAccountMissing,
      );
    }
    final webBilling = ref.read(accountUsesWebBillingProvider);
    final SubscriptionStatus store;
    if (webBilling) {
      store = await ref
          .read(desktopSubscriptionServiceProvider)
          .checkEntitlement(userId);
    } else {
      final service = ref.read(revenueCatServiceProvider);
      if (!await service.settleAccountIdentity(userId)) {
        throw const AccountCheckoutUnavailable(
          AppErrorCode.accountCheckoutIdentityUnsettled,
        );
      }
      final identity = await service.getAppUserId();
      if (identity.appUserId != userId) {
        throw const AccountCheckoutUnavailable(
          AppErrorCode.accountCheckoutIdentityUnsettled,
        );
      }
      // The store SDK's cache may predate a purchase made on another platform.
      store = await service.refreshCustomerInfo(forceRefresh: true);
    }
    final syncService = ref.read(subscriptionSyncServiceProvider);
    var server = await syncService.syncStatus();
    if (ref.read(currentUserProvider)?.id != userId) {
      throw const AccountCheckoutUnavailable(
        AppErrorCode.accountCheckoutIdentityChanged,
      );
    }
    final now = ref.read(entitlementNowProvider)();
    // This gate prevents a second charge; it does not grant entitlement.
    // A contradictory fresh paid source must be resolved outside checkout.
    bool hasPaidEvidence(DateTime at) =>
        (server.userId == userId &&
            server.verification.hasFreshServer &&
            server.effectivelyProAt(at)) ||
        (store.userId == userId &&
            store.verification.hasFreshStore &&
            store.effectivelyProAt(at));
    if (hasPaidEvidence(now)) {
      ref.invalidate(subscriptionStatusProvider);
      return true;
    }
    var status = SubscriptionEntitlementReconciler.reconcileAt(
      serverStatus: server,
      storeStatus: store,
      expectedUserId: userId,
      now: now,
    );
    if (!status.effectivelyProAt(now) &&
        !status.canConfirmEntitlementDenialAt(now)) {
      // A new account may have no subscription row yet. Ask the existing
      // server-owned writer to verify RevenueCat before deciding; absence or
      // a failed read alone must never authorize another purchase.
      await syncService.writeStatus(store);
      server = await syncService.syncStatus();
      if (ref.read(currentUserProvider)?.id != userId) {
        throw const AccountCheckoutUnavailable(
          AppErrorCode.accountCheckoutIdentityChanged,
        );
      }
      status = SubscriptionEntitlementReconciler.reconcileAt(
        serverStatus: server,
        storeStatus: store,
        expectedUserId: userId,
        now: ref.read(entitlementNowProvider)(),
      );
    }
    final settledNow = ref.read(entitlementNowProvider)();
    if (hasPaidEvidence(settledNow)) {
      ref.invalidate(subscriptionStatusProvider);
      return true;
    }
    if (store.userId != userId ||
        !store.verification.hasFreshStore ||
        (!status.effectivelyProAt(settledNow) &&
            !status.canConfirmEntitlementDenialAt(settledNow))) {
      throw const AccountCheckoutUnavailable(
        AppErrorCode.accountCheckoutStatusUnverified,
      );
    }
    ref.invalidate(subscriptionStatusProvider);
    return status.effectivelyProAt(settledNow);
  },
);

final class AccountCheckoutUnavailable with LoggableError implements Exception {
  const AccountCheckoutUnavailable(this.errorCode);
  @override
  final String errorCode;
}
