// SPDX-License-Identifier: MIT
import 'package:unbound_platform/unbound_platform.dart';

/// Records the exact native-operation order without loading a billing SDK.
class FakeBillingPort implements BillingPort {
  final calls = <String>[];
  final listeners = <void Function(BillingCustomer)>[];
  bool available = true;
  String identity = r'$RCAnonymousID:test';
  List<BillingPackage> offering = [];
  List<BillingProduct> tips = [];
  Object? purchaseError;
  BillingCustomer? nextCustomer;

  /// What the store's servers hold; a forced read returns it instead of the
  /// cached [snapshot].
  BillingCustomer? freshCustomer;

  BillingCustomer get snapshot =>
      nextCustomer ??
      BillingCustomer(
        activeEntitlements: {},
        originalAppUserId: identity,
        requestDate: DateTime.now().toUtc().toIso8601String(),
      );

  @override
  bool get supported => available;
  @override
  Future<void> setDebugLogLevel() async => calls.add('log');
  @override
  Future<void> configure(String apiKey) async => calls.add('configure');
  @override
  void addCustomerListener(void Function(BillingCustomer) listener) {
    calls.add('listen');
    listeners.add(listener);
  }

  @override
  void removeCustomerListener(void Function(BillingCustomer) listener) {
    calls.add('unlisten');
    listeners.remove(listener);
  }

  @override
  Future<String> appUserId() async {
    calls.add('identity');
    return identity;
  }

  @override
  Future<BillingCustomer> logIn(String userId) async {
    calls.add('login');
    identity = userId;
    return snapshot;
  }

  @override
  Future<void> logOut() async {
    calls.add('logout');
    identity = r'$RCAnonymousID:fresh';
  }

  @override
  Future<BillingCustomer> customer({bool forceRefresh = false}) async {
    calls.add(forceRefresh ? 'customer:fresh' : 'customer');
    return forceRefresh ? freshCustomer ?? snapshot : snapshot;
  }

  @override
  Future<List<BillingPackage>> packages() async {
    calls.add('packages');
    return offering;
  }

  @override
  Future<BillingCustomer> purchasePackage(BillingPackage package) async {
    calls.add('purchase');
    if (purchaseError != null) throw purchaseError!;
    return snapshot;
  }

  @override
  Future<BillingCustomer> restore() async {
    calls.add('restore');
    return snapshot;
  }

  @override
  Future<List<BillingProduct>> tipProducts(List<String> identifiers) async {
    calls.add('tips');
    return tips.where((p) => identifiers.contains(p.identifier)).toList();
  }

  @override
  Future<void> purchaseTip(BillingProduct product) async {
    calls.add('tip');
    if (purchaseError != null) throw purchaseError!;
  }
}
