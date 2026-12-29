// SPDX-License-Identifier: MIT
import 'package:platform_api/platform_api.dart';

import 'src/google_sign_in.dart';
import 'src/apple_sign_in.dart';
import 'src/push.dart';

export 'package:platform_api/platform_api.dart';

/// Distribution selected by the dependency graph, never a runtime flag.
const platformDistribution = 'foss';

/// Remote reporting is absent even if a host accidentally enables it.
final DiagnosticsSessionPort platformDiagnostics = _Diagnostics();

/// Store UI is unavailable in the FOSS distribution.
final PurchasesPort platformPurchases = _Purchases();

/// Local access policy must not fabricate paid/cloud entitlements.
final EntitlementPort platformEntitlements = _Entitlements();

/// Updates belong to the distributor; no Play request is made.
final UpdatePort platformUpdates = _Updates();

/// Native Google sign-in is not offered in FOSS.
final GoogleAuthPort platformGoogleAuth = _GoogleAuth();

/// No Apple SDK or browser fallback is included in the FOSS graph.
final AppleSignInPort platformAppleSignIn = const FossAppleSignIn();

/// The upstream connector registers private, encrypted wake endpoints.
final PushPort platformPush = FossPush();

class _Diagnostics implements DiagnosticsSessionPort {
  @override
  Object? createNavigationObserver() => null;
  @override
  void withdrawConsent() {}
  @override
  Future<void> updateContext(DiagnosticContext context) async {}
  @override
  Future<String?> captureException({
    required Object throwable,
    StackTrace? stackTrace,
    required DiagnosticContext context,
  }) async => null;
  @override
  Future<String?> captureReport(DiagnosticReport report) async => null;
  @override
  Future<void> recordBreadcrumb(DiagnosticBreadcrumb breadcrumb) async {}

  @override
  bool get supported => false;
  @override
  bool get isActive => false;
  @override
  Future<void> initialize(
    DiagnosticsConfiguration configuration,
    PlatformAppRunner appRunner,
  ) async => await appRunner();
  @override
  Future<void> capture(DiagnosticRecord record) async {}
  @override
  Future<void> addBreadcrumb(DiagnosticRecord record) async {}
  @override
  Future<void> close() async {}
}

class _Purchases implements PurchasesPort {
  @override
  bool get supported => false;
  @override
  Future<PlatformResult<void>> initialize({
    required String apiKey,
    required String accountId,
  }) async => const PlatformResult.withStatus(PlatformStatus.unsupported);
  @override
  Future<PlatformResult<List<PurchaseProduct>>> catalog() async =>
      const PlatformResult.withStatus(PlatformStatus.unsupported);
  @override
  Future<PlatformResult<EntitlementSnapshot>> purchase(
    String productId,
  ) async => const PlatformResult.withStatus(PlatformStatus.unsupported);
  @override
  Future<PlatformResult<EntitlementSnapshot>> restore() async =>
      const PlatformResult.withStatus(PlatformStatus.unsupported);
  @override
  Future<PlatformResult<void>> disconnect() async =>
      const PlatformResult.withStatus(PlatformStatus.unsupported);
}

class _Entitlements implements EntitlementPort {
  @override
  bool get supported => false;
  @override
  Future<PlatformResult<EntitlementSnapshot>> current() async =>
      const PlatformResult.withStatus(PlatformStatus.unsupported);
}

class _Updates implements UpdatePort {
  @override
  bool get supported => false;
  @override
  Future<PlatformResult<StoreUpdate>> check() async =>
      const PlatformResult.withStatus(PlatformStatus.unsupported);
  @override
  Future<PlatformResult<StoreUpdateOutcome>> start({
    required bool immediate,
  }) async => const PlatformResult.withStatus(PlatformStatus.unsupported);
  @override
  Future<PlatformResult<void>> complete() async =>
      const PlatformResult.withStatus(PlatformStatus.unsupported);
}

class _GoogleAuth implements GoogleAuthPort {
  @override
  final GoogleSignInPort native = const FossGoogleSignIn();
  @override
  bool get supported => false;
  @override
  Future<PlatformResult<void>> initialize({
    String? clientId,
    String? serverClientId,
  }) async => const PlatformResult.withStatus(PlatformStatus.unsupported);
  @override
  Future<PlatformResult<GoogleIdentity>> authenticate() async =>
      const PlatformResult.withStatus(PlatformStatus.unsupported);
  @override
  Future<PlatformResult<GoogleIdentity?>> restore() async =>
      const PlatformResult.withStatus(PlatformStatus.unsupported);
  @override
  Future<PlatformResult<String>> accessToken({
    required String expectedAccountId,
    required List<String> scopes,
    required bool promptIfNecessary,
  }) async => const PlatformResult.withStatus(PlatformStatus.unsupported);
  @override
  Future<PlatformResult<void>> disconnect() async =>
      const PlatformResult.withStatus(PlatformStatus.unsupported);
}

/// Store billing is absent; unsupported never means a paid entitlement.
final BillingPort platformBilling = _Billing();

class _Billing implements BillingPort {
  Never _unsupported() => throw const BillingException(
    PlatformStatus.unsupported,
    code: 'unsupported',
  );
  @override
  bool get supported => false;
  @override
  Future<void> setDebugLogLevel() async => _unsupported();
  @override
  Future<void> configure(String apiKey) async => _unsupported();
  @override
  void addCustomerListener(void Function(BillingCustomer) listener) {}
  @override
  void removeCustomerListener(void Function(BillingCustomer) listener) {}
  @override
  Future<String> appUserId() async => _unsupported();
  @override
  Future<BillingCustomer> logIn(String userId) async => _unsupported();
  @override
  Future<void> logOut() async => _unsupported();
  @override
  Future<BillingCustomer> customer({bool forceRefresh = false}) async =>
      _unsupported();
  @override
  Future<List<BillingPackage>> packages() async => _unsupported();
  @override
  Future<BillingCustomer> purchasePackage(BillingPackage package) async =>
      _unsupported();
  @override
  Future<BillingCustomer> restore() async => _unsupported();
  @override
  Future<List<BillingProduct>> tipProducts(List<String> identifiers) async =>
      _unsupported();
  @override
  Future<void> purchaseTip(BillingProduct product) async => _unsupported();
}
