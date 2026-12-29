// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';

enum PurchaseLinkResult { done, unknown, failed, otherAccount }

/// Ephemeral device-store evidence survives the account route, never telemetry.
final class DeviceProPurchase {
  const DeviceProPurchase(this.productId, this.transactionId, this.sourceId);
  final String productId;
  final String transactionId;
  final String sourceId;
}

enum RevenueCatIdentityState { authenticated, anonymous, unknown }

/// Tri-state identity observation returned from the configured RevenueCat SDK.
/// Lookup failures remain unknown rather than being treated as anonymous.
@immutable
final class RevenueCatIdentityLookup {
  const RevenueCatIdentityLookup._({
    required this.state,
    required this.appUserId,
  });

  factory RevenueCatIdentityLookup.known(String appUserId) {
    return RevenueCatIdentityLookup._(
      state: appUserId.startsWith(r'$RCAnonymousID')
          ? RevenueCatIdentityState.anonymous
          : RevenueCatIdentityState.authenticated,
      appUserId: appUserId,
    );
  }

  static const unknown = RevenueCatIdentityLookup._(
    state: RevenueCatIdentityState.unknown,
    appUserId: null,
  );

  final RevenueCatIdentityState state;
  final String? appUserId;

  bool? get isAnonymous => switch (state) {
    RevenueCatIdentityState.authenticated => false,
    RevenueCatIdentityState.anonymous => true,
    RevenueCatIdentityState.unknown => null,
  };
}
