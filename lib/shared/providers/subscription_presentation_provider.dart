// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unbound_platform/unbound_platform.dart';
import '../../core/config/supabase_providers.dart';

import '../../core/config/app_config.dart';
import '../../features/subscription/data/providers/server_alert_providers.dart'
    show cloudPlansLiveProvider;
import '../../services/subscription/premium_features.dart';
import '../../services/subscription/subscription_providers.dart';
import '../../services/subscription/subscription_status.dart';

final sharedSubscriptionControllerProvider =
    Provider<SharedSubscriptionController>(SharedSubscriptionController.new);

final sharedEffectiveProProvider = Provider<bool>((ref) {
  return ref.watch(effectiveProProvider);
});

final sharedFeatureUnlockedProvider = Provider.family<bool, PremiumFeature>((
  ref,
  feature,
) {
  return ref.watch(featureUnlockedProvider(feature));
});

final sharedTrialAvailableProvider = Provider<bool>((ref) {
  return ref.watch(trialAvailableProvider);
});

final sharedSubscriptionHasUsedTrialProvider = Provider<bool>((ref) {
  final statusAsync = ref.watch(subscriptionStatusProvider);
  return statusAsync.whenOrNull(data: (status) => status.hasUsedTrial) ?? false;
});

final sharedMonthlyPackageProvider = FutureProvider<BillingPackage?>((ref) {
  return ref.watch(monthlyPackageProvider.future);
});

final sharedYearlyPackageProvider = FutureProvider<BillingPackage?>((ref) {
  return ref.watch(yearlyPackageProvider.future);
});

final sharedSubscriptionPackagesProvider = FutureProvider<List<BillingPackage>>(
  (ref) {
    return ref.watch(subscriptionPackagesProvider.future);
  },
);

final sharedSubscriptionLinkedProvider = Provider<bool>((ref) {
  return ref.watch(subscriptionLinkedProvider);
});

final sharedShowNudgeBannerProvider = FutureProvider.autoDispose<bool>((
  ref,
) async {
  if (!AppConfig.kSubscriptionsEnabled) return false;

  final isPro = ref.watch(sharedEffectiveProProvider);
  if (isPro) return false;

  return ref
      .read(sharedSubscriptionControllerProvider)
      .shouldShowNudgeBanner(isPro: isPro);
});

/// Paid features that are not on offer yet, so no upgrade surface may
/// advertise them. Server-down alerts stay here until cloud plans are live.
final sharedUnofferedPaidFeaturesProvider = Provider<Set<PremiumFeature>>((
  ref,
) {
  return ref.watch(cloudPlansLiveProvider)
      ? const {}
      : const {PremiumFeature.serverAlerts};
});

final sharedHighlightFeatureProvider =
    FutureProvider.autoDispose<PremiumFeature>((ref) {
      return ref
          .read(sharedSubscriptionControllerProvider)
          .getNextHighlightFeature();
    });

class SharedSubscriptionController {
  SharedSubscriptionController(this._ref);

  final Ref _ref;

  bool get isSignedIn => _ref.read(currentUserProvider) != null;

  String? get currentUserId => _ref.read(currentUserProvider)?.id;

  String? get currentUserEmail => _ref.read(currentUserProvider)?.email;

  Future<SharedSubscriptionActionResult> purchase(
    BillingPackage package,
  ) async {
    final result = await _ref
        .read(subscriptionNotifierProvider.notifier)
        .purchase(package);
    return SharedSubscriptionActionResult.fromService(result);
  }

  Future<SharedSubscriptionActionResult> restorePurchases() async {
    final result = await _ref
        .read(subscriptionNotifierProvider.notifier)
        .restorePurchases();
    return SharedSubscriptionActionResult.fromService(result);
  }

  Future<bool> openDesktopCheckout(String userId, {String? email}) {
    return _ref
        .read(desktopSubscriptionServiceProvider)
        .openCheckout(userId, email: email);
  }

  Future<bool> pollForDesktopPurchase(String userId) async {
    final status = await _ref
        .read(desktopSubscriptionServiceProvider)
        .pollForPurchase(userId);
    return status.isPro;
  }

  Future<SharedDesktopRestoreResult> checkDesktopEntitlement(
    String userId,
  ) async {
    final status = await _ref
        .read(desktopSubscriptionServiceProvider)
        .checkEntitlement(userId);
    if (status.verification == EntitlementVerification.unknown) {
      return SharedDesktopRestoreResult.unavailable;
    }
    return status.isPro
        ? SharedDesktopRestoreResult.restored
        : SharedDesktopRestoreResult.empty;
  }

  Future<bool> linkCurrentRevenueCatAccount() {
    return _ref.read(revenueCatServiceProvider).linkToAccount();
  }

  Future<bool> shouldShowNudgeBanner({required bool isPro}) {
    return _ref
        .read(upgradeNudgeServiceProvider)
        .shouldShowNudgeBanner(
          isPro: isPro,
          subsEnabled: AppConfig.kSubscriptionsEnabled,
        );
  }

  Future<PremiumFeature> getNextHighlightFeature() {
    return _ref
        .read(upgradeNudgeServiceProvider)
        .getNextHighlightFeature(
          exclude: _ref.read(sharedUnofferedPaidFeaturesProvider),
        );
  }

  Future<bool> shouldShowLaunchPrompt({required bool isPro}) {
    return _ref
        .read(upgradeNudgeServiceProvider)
        .shouldShowLaunchPrompt(
          isPro: isPro,
          subsEnabled: AppConfig.kSubscriptionsEnabled,
        );
  }

  Future<void> recordLaunchPromptShown() {
    return _ref.read(upgradeNudgeServiceProvider).recordLaunchPromptShown();
  }

  Future<void> recordNudgeDismissed() {
    return _ref.read(upgradeNudgeServiceProvider).recordDismissed();
  }

  void invalidateStatus() {
    _ref.invalidate(subscriptionStatusProvider);
  }

  /// Loads the monthly and yearly packages once more when both finished
  /// without a package. A failed offerings read settles as null and would
  /// otherwise stay cached until the app restarts. Running or successful
  /// loads are left alone.
  void reloadPackagesIfBothEmpty() {
    bool settledEmpty(AsyncValue<BillingPackage?> value) =>
        value.hasValue && value.value == null && !value.isLoading;
    if (!settledEmpty(_ref.read(monthlyPackageProvider)) ||
        !settledEmpty(_ref.read(yearlyPackageProvider))) {
      return;
    }
    _ref.invalidate(monthlyPackageProvider);
    _ref.invalidate(yearlyPackageProvider);
  }
}

/// Desktop restoration keeps an unverified lookup distinct from no purchases.
enum SharedDesktopRestoreResult { restored, empty, unavailable }

enum SharedSubscriptionActionResultType { success, failure, cancelled }

class SharedSubscriptionActionResult {
  const SharedSubscriptionActionResult._(
    this.type, {
    this.message,
    this.errorCode,
  });

  final SharedSubscriptionActionResultType type;
  final String? message;
  final String? errorCode;

  bool get isSuccess => type == SharedSubscriptionActionResultType.success;

  bool get identityChanged =>
      errorCode == PurchaseFailure.identityChangedErrorCode;

  factory SharedSubscriptionActionResult.fromService(AppPurchaseResult result) {
    switch (result) {
      case PurchaseSuccess():
        return const SharedSubscriptionActionResult._(
          SharedSubscriptionActionResultType.success,
        );
      case PurchaseFailure(message: final message, errorCode: final errorCode):
        return SharedSubscriptionActionResult._(
          SharedSubscriptionActionResultType.failure,
          message: message,
          errorCode: errorCode,
        );
      case PurchaseCancelled():
        return const SharedSubscriptionActionResult._(
          SharedSubscriptionActionResultType.cancelled,
        );
    }
  }
}
