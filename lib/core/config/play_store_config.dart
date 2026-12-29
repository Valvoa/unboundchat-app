// SPDX-License-Identifier: MIT
import 'backend_build_profile.dart';

/// Configuration for Google Play Store builds.
///
/// Provides Play Store URIs for Android update functionality.
class PlayStoreConfig {
  PlayStoreConfig._();

  /// Package ID for UnboundChat on Play Store.
  static String get packageId =>
      BackendBuildProfile.selected.androidPackageName;

  /// URI to open the Play Store app page directly.
  ///
  /// Uses the `market://` protocol to open the Play Store app.
  static Uri get storeUri => Uri.parse('market://details?id=$packageId');

  /// HTTPS URL to the Play Store page (for sharing/fallback).
  static Uri get storeWebUri =>
      Uri.parse('https://play.google.com/store/apps/details?id=$packageId');
}
