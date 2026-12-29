// SPDX-License-Identifier: MIT
import 'backend_build_profile.dart';

/// Configuration for Microsoft Store builds.
///
/// Use `--dart-define=STORE_BUILD=true` when building MSIX packages
/// to enable Store-specific behavior.
class StoreConfig {
  StoreConfig._();

  /// Whether this is a Microsoft Store build.
  ///
  /// Set at compile time via `--dart-define=STORE_BUILD=true`.
  /// Store builds:
  /// - Open the Microsoft Store for updates instead of downloading
  /// - May have other Store-specific behavior
  static const bool isStoreVersion = bool.fromEnvironment(
    'STORE_BUILD',
    defaultValue: false,
  );

  /// Microsoft Store Product ID for UnboundChat.
  static String get storeProductId =>
      BackendBuildProfile.selected.storeProductId;

  /// URI to open the Microsoft Store page for this app.
  ///
  /// Uses the `ms-windows-store://` protocol to open the Store app directly.
  static Uri get storeUri =>
      Uri.parse('ms-windows-store://pdp/?ProductId=$storeProductId');

  /// HTTPS URL to the Store page (for sharing/fallback).
  static Uri get storeWebUri =>
      Uri.parse('https://apps.microsoft.com/detail/$storeProductId');
}
