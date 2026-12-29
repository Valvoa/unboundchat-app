// SPDX-License-Identifier: MIT
import 'package:unbound_platform/unbound_platform.dart';

/// Tier of the Tip Jar consumable.
enum TipTier { small, medium, large }

/// View-model for a Tip Jar product loaded from the App Store.
class TipProduct {
  final TipTier tier;
  final BillingProduct storeProduct;

  const TipProduct({required this.tier, required this.storeProduct});

  String get id => storeProduct.identifier;

  /// Localized price string in the user's storefront currency
  /// (e.g. "$1.99", "1,99 €", "¥240").
  String get displayPrice => storeProduct.priceString;
}
