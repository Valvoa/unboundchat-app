// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/features/subscription/presentation/screens/subscription_screen.dart';
import 'package:unboundchat/shared/widgets/upgrade_prompt_sheet.dart';
import '../../helpers/test_app.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/subscription/desktop_subscription_service.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';
import 'package:unboundchat/shared/providers/account_checkout_provider.dart';
import 'package:unboundchat/shared/providers/cloud_account_link_provider.dart';
import 'package:unboundchat/shared/providers/pending_identity_action.dart';
import 'package:unboundchat/shared/providers/subscription_presentation_provider.dart';
import 'package:unboundchat/shared/widgets/account_gate_flow.dart';

const gateMonthly = BillingPackage(
  r'$rc_monthly',
  BillingPeriod.monthly,
  BillingProduct(
    'pro_monthly',
    'Monthly Pro',
    'Monthly Pro',
    4.99,
    '€4.99',
    'EUR',
    subscriptionPeriod: 'P1M',
  ),
);
const gateYearly = BillingPackage(
  r'$rc_annual',
  BillingPeriod.annual,
  BillingProduct(
    'pro_yearly',
    'Yearly Pro',
    'Yearly Pro',
    39.99,
    '€39.99',
    'EUR',
    subscriptionPeriod: 'P1Y',
  ),
);
const gateTrialYearly = BillingPackage(
  r'$rc_annual',
  BillingPeriod.annual,
  BillingProduct(
    'pro_yearly',
    'Yearly Pro',
    'Yearly Pro',
    39.99,
    '€39.99',
    'EUR',
    subscriptionPeriod: 'P1Y',
    hasIntroductoryPrice: true,
  ),
);
const gateUser = User(
  id: 'gate-user',
  appMetadata: {},
  userMetadata: {},
  aud: 'authenticated',
  email: 'fixture@anon.unboundchat.app',
  createdAt: '2026-10-12T00:00:00Z',
);
const gateEmailUser = User(
  id: 'gate-user',
  appMetadata: {},
  userMetadata: {},
  aud: 'authenticated',
  email: 'reader@example.org',
  createdAt: '2026-10-12T00:00:00Z',
);

class AccountGateFixture {
  User? user;
  User accountUser = gateUser;
  bool pro = false;
  DateTime? now;
  bool offersTrial = false;
  bool packageAvailable = true;
  bool authResult = true;
  Object? authError;
  Object? checkoutIdentityError;
  PendingIdentityAction? resumingAction;
  int authCalls = 0;
  int anonymousCalls = 0;
  int recoveryCalls = 0;
  int preparations = 0;
  int purchases = 0;
  int restores = 0;
  int webRestores = 0;
  int links = 0;
  Future<PurchaseLinkResult> Function()? link;

  String? purchasedPackage;
  Future<bool> Function()? prepare;
  Future<bool?> Function(BuildContext)? authenticate;
  AppPurchaseResult restoreResult = const PurchaseFailure.nothingToRestore();
  late ProviderContainer container;

  void refresh() {
    container.invalidate(currentUserProvider);
    container.invalidate(subscriptionStatusProvider);
    container.invalidate(entitlementAccessProvider);
  }

  Future<bool?> signIn(BuildContext context) async {
    authCalls++;
    if (authError case final error?) throw error;
    if (authenticate != null) return authenticate!(context);
    if (!authResult) return false;
    user = accountUser;
    refresh();
    return true;
  }

  SubscriptionStatus get status => pro
      ? SubscriptionStatus(
          userId: user?.id,
          isPro: true,
          planId: 'pro_yearly',
          status: SubscriptionPlanStatus.active,
          originalPlatform: 'play_store',
          verification: EntitlementVerification.store,
          expiresAt: DateTime.utc(2030, 10, 12),
        )
      : SubscriptionStatus.free(
          userId: user?.id,
          verification: EntitlementVerification.server,
        );

  List<Override> get overrides => [
    entitlementClockProvider.overrideWith((_) => now ?? DateTime.now()),
    cloudAccountCaptureProvider.overrideWithValue(() async {}),
    cloudAccountConfirmProvider.overrideWithValue(() async {
      links++;
      return await (link?.call() ?? Future.value(PurchaseLinkResult.done));
    }),
    currentUserProvider.overrideWith((_) => user),
    localDataIdentityProvider.overrideWith(_GateIdentity.new),
    subscriptionPresentationProvider.overrideWith((ref) {
      final access = ref.watch(entitlementAccessProvider).pro;
      ref.watch(currentUserProvider);
      return AsyncData(
        SubscriptionPresentationState(access: access, status: status),
      );
    }),
    subscriptionStatusProvider.overrideWith((ref) {
      ref.watch(currentUserProvider);
      return Stream.value(status);
    }),
    entitlementAccessProvider.overrideWith((ref) {
      ref.watch(currentUserProvider);
      return EntitlementAccessState(
        pro: pro ? EntitlementDecision.granted : EntitlementDecision.unknown,
        sync: pro ? EntitlementDecision.granted : EntitlementDecision.unknown,
      );
    }),
    subscriptionLinkedProvider.overrideWith(
      (ref) => ref.watch(currentUserProvider) != null,
    ),
    monthlyPackageProvider.overrideWithValue(const AsyncData(gateMonthly)),
    yearlyPackageProvider.overrideWithValue(
      AsyncData(offersTrial ? gateTrialYearly : gateYearly),
    ),
    sharedMonthlyPackageProvider.overrideWithValue(
      const AsyncData(gateMonthly),
    ),
    sharedYearlyPackageProvider.overrideWithValue(
      AsyncData(packageAvailable ? gateYearly : null),
    ),
    sharedSubscriptionPackagesProvider.overrideWith(
      (_) async => [gateMonthly, gateYearly],
    ),
    sharedTrialAvailableProvider.overrideWithValue(false),
    sharedSubscriptionHasUsedTrialProvider.overrideWithValue(false),
    sharedSubscriptionLinkedProvider.overrideWithValue(true),
    desktopSubscriptionServiceProvider.overrideWith((_) => _GateWeb(this)),
    desktopPlanPricesProvider.overrideWithValue(
      const AsyncData(
        DesktopPlanPrices(
          monthly: DesktopPlanPrice(
            planId: 'pro_monthly',
            amount: 4.99,
            currencyCode: 'EUR',
          ),
          yearly: DesktopPlanPrice(
            planId: 'pro_yearly',
            amount: 39.99,
            currencyCode: 'EUR',
          ),
        ),
      ),
    ),
    hasAnyApiKeyProvider.overrideWith((_) async => true),
    accountCheckoutPreparationProvider.overrideWith(
      (_) => () async {
        preparations++;
        final result = await (prepare?.call() ?? Future.value(pro));
        if (result) {
          pro = true;
          refresh();
        }
        return result;
      },
    ),
    identityDialogLauncherProvider.overrideWithValue(signIn),
    accountGateAnonymousLauncherProvider.overrideWithValue((context) {
      anonymousCalls++;
      return signIn(context);
    }),
    accountGateRecoveryLauncherProvider.overrideWithValue((context) {
      recoveryCalls++;
      return signIn(context);
    }),
    sharedSubscriptionControllerProvider.overrideWith(
      (ref) => _GateController(ref, this),
    ),
    overrideGateResumingAction(action: resumingAction),
    subscriptionNotifierProvider.overrideWith(() => _GateStore(this)),
  ];
}

class _GateController extends SharedSubscriptionController {
  _GateController(super.ref, this.fixture);
  final AccountGateFixture fixture;
  @override
  String? get currentUserId {
    if (fixture.checkoutIdentityError case final error?) throw error;
    return super.currentUserId;
  }

  @override
  Future<SharedSubscriptionActionResult> purchase(
    BillingPackage package,
  ) async {
    fixture.purchases++;
    fixture.purchasedPackage = package.identifier;
    return SharedSubscriptionActionResult.fromService(
      const PurchaseCancelled(),
    );
  }

  @override
  Future<SharedSubscriptionActionResult> restorePurchases() async {
    fixture.restores++;
    return SharedSubscriptionActionResult.fromService(fixture.restoreResult);
  }

  @override
  Future<SharedDesktopRestoreResult> checkDesktopEntitlement(
    String userId,
  ) async {
    fixture.webRestores++;
    return fixture.pro
        ? SharedDesktopRestoreResult.restored
        : SharedDesktopRestoreResult.empty;
  }
}

class _GateStore extends SubscriptionNotifier {
  _GateStore(this.fixture);
  final AccountGateFixture fixture;
  @override
  Future<SubscriptionStatus> build() async => fixture.status;
  @override
  Future<AppPurchaseResult> restorePurchases() async {
    fixture.restores++;
    if (fixture.restoreResult is PurchaseSuccess) {
      fixture.pro = true;
      fixture.refresh();
    }
    return fixture.restoreResult;
  }
}

class _GateIdentity extends LocalDataIdentityNotifier {
  @override
  LocalDataIdentity build() {
    final user = ref.watch(currentUserProvider);
    return user == null
        ? const LocalDataIdentity.guest()
        : LocalDataIdentity.authenticated(user.id);
  }
}

Override overrideGateResumingAction({
  PendingIdentityAction? action,
  bool clearBeforeTake = false,
}) => resumingIdentityActionProvider.overrideWith(
  () => _GateResumingAction(action, clearBeforeTake: clearBeforeTake),
);

class _GateResumingAction extends ResumingIdentityActionNotifier {
  _GateResumingAction(this.action, {required this.clearBeforeTake});

  final PendingIdentityAction? action;
  final bool clearBeforeTake;

  @override
  PendingIdentityAction? build() => action;

  @override
  PendingIdentityAction? take(
    PendingIdentityActionKind kind, {
    PendingIdentityAction? expected,
  }) {
    if (clearBeforeTake) {
      expect(expected, isNotNull);
      expect(state, same(expected));
      clear(expected!);
    }
    return super.take(kind, expected: expected);
  }
}

Future<void> pumpGateFixture(
  WidgetTester tester,
  AccountGateFixture fixture, {
  bool desktop = false,
  bool upgrade = false,
}) async {
  PlatformUI.debugIsDesktopOverride = desktop;
  await tester.pumpWidget(
    createTestApp(
      child: upgrade
          ? Scaffold(
              body: UpgradePromptSheet(resumeAction: fixture.resumingAction),
            )
          : SubscriptionScreen(resumeAction: fixture.resumingAction),
      overrides: fixture.overrides,
    ),
  );
  fixture.container = ProviderScope.containerOf(
    tester.element(find.byType(Scaffold).first),
  );
  await tester.pumpAndSettle();
}

Future<void> tapPageBuy(WidgetTester tester) async {
  final buy = find.text('Upgrade to Pro');
  await tester.scrollUntilVisible(
    buy,
    300,
    scrollable: find.byType(Scrollable).first,
  );
  await tester.tap(buy);
  await tester.pumpAndSettle();
}

class _GateWeb extends Mock implements DesktopSubscriptionService {
  _GateWeb(this.fixture);
  final AccountGateFixture fixture;
  @override
  Future<SubscriptionStatus> checkEntitlement(String userId) async {
    fixture.webRestores++;
    return fixture.status.copyWith(verification: EntitlementVerification.store);
  }
}
