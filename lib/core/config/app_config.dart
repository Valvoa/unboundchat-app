// SPDX-License-Identifier: MIT
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:unbound_platform/unbound_platform.dart';

import 'backend_build_profile.dart';

/// The canonical client-platform vocabulary.
///
/// One definition serves both the `x-unbound-platform` request header read by
/// `public.can_user_sync` and the `user_devices.platform` column, so the
/// client can never assert two different names for the same device.
abstract final class ClientPlatform {
  ClientPlatform._();

  static const String android = 'android';
  static const String ios = 'ios';
  static const String macos = 'macos';
  static const String windows = 'windows';
  static const String linux = 'linux';

  /// Every value the server whitelist accepts.
  static const Set<String> values = {android, ios, macos, windows, linux};

  /// Test seam for [current]. `Platform` cannot be faked in tests, so
  /// platform-dependent tests set this override and reset it in tearDown.
  /// Never set in production code.
  @visibleForTesting
  static String? debugOperatingSystemOverride;

  /// The canonical name of the platform this build is running on, or `null`
  /// on web and on any platform outside the vocabulary. `null` means "assert
  /// nothing" — never a placeholder such as `'unknown'`, which would reach
  /// the server as a value it has to reason about.
  static String? get current {
    final override = debugOperatingSystemOverride;
    if (override != null) return resolve(override);
    if (kIsWeb) return null;
    return resolve(Platform.operatingSystem);
  }

  /// Maps a Dart `Platform.operatingSystem` name onto the vocabulary.
  static String? resolve(String operatingSystem) =>
      values.contains(operatingSystem) ? operatingSystem : null;
}

class AppConfig {
  AppConfig._();

  // ============ Product URLs ============

  /// The product website's home page, or null when the build profile has no
  /// usable https download page (for example an unconfigured local build).
  /// It is shown as text in the store safety-instruction note, so it stays a
  /// bare origin: no path, query or fragment, and never a download address.
  /// It is the origin of the build profile's download page, so the deployment
  /// value lives in one place. Never throws.
  static String? get websiteUrl {
    final uri = Uri.tryParse(BackendBuildProfile.selected.downloadPageUrl);
    if (uri == null || uri.scheme != 'https' || uri.host.isEmpty) return null;
    return Uri(
      scheme: 'https',
      host: uri.host,
      port: uri.hasPort ? uri.port : null,
    ).toString();
  }

  /// The public repository with the source code of the app.
  static const String sourceCodeUrl =
      'https://github.com/Valvoa/unboundchat-app';

  /// How to take part. `HEAD` follows the default branch, whatever its name.
  static const String contributingUrl =
      '$sourceCodeUrl/blob/HEAD/CONTRIBUTING.md';

  /// Published from `website/app/terms/page.tsx`; keep both locations aligned.
  static String get termsOfServiceUrl =>
      BackendBuildProfile.selected.termsOfServiceUrl;

  /// Published from `website/app/privacy/page.tsx`; keep both locations aligned.
  static String get privacyPolicyUrl =>
      BackendBuildProfile.selected.privacyPolicyUrl;

  // ============ Platform Mode ============

  /// Test seam for distribution policy; reset after each test.
  @visibleForTesting
  static bool? debugFossOverride;

  /// The package graph, not a backend flag, owns distribution policy.
  static bool get kIsFoss =>
      debugFossOverride ?? platformDistribution == 'foss';

  /// FOSS local tools need no paid tier. This grants no hosted rights.
  static bool get kLocalFeaturesIncluded => kIsFoss;

  /// Test seam for [kIsApplePureByok]. `Platform` cannot be faked in tests,
  /// so gate-dependent tests set this override and reset it in tearDown.
  /// Never set in production code.
  @visibleForTesting
  static bool? debugApplePureByokOverride;

  /// Apple platforms (iOS and macOS App Store) ship as pure BYOK clients to
  /// comply with App Store guideline 3.1.1 (v1.0 build 342 rejection). On
  /// these platforms: no subscription tier, no server-proxied free tier, all
  /// features unlocked by default, optional Tip Jar via consumable IAP.
  /// Other platforms keep the full subscription + free tier + BYOK
  /// architecture.
  static bool get kIsApplePureByok =>
      debugApplePureByokOverride ??
      (!kIsWeb && (Platform.isIOS || Platform.isMacOS));

  /// Request header carrying the calling device's platform.
  ///
  /// `public.can_user_sync` grants Apple pure-BYOK devices their sync writes
  /// from this header alone, so it is deliberately per-request and never
  /// persisted: nothing is inherited by another device on the same account.
  /// PostgREST lowercases header names into `request.headers`, so the name is
  /// declared lowercase here to match what the server reads.
  static const String kClientPlatformHeader = 'x-unbound-platform';

  /// The value sent in [kClientPlatformHeader], or `null` when this build
  /// runs somewhere outside the vocabulary (web, future platforms).
  ///
  /// Derived from the platform, never from a build flag, so an Android build
  /// cannot claim to be Apple by flipping a constant.
  static String? get kClientPlatformHeaderValue => ClientPlatform.current;

  /// Custom headers for the single `Supabase.initialize` call.
  ///
  /// Empty when the platform is outside the vocabulary — asserting nothing is
  /// the honest signal, and the server treats a missing header as "not Apple".
  static Map<String, String> get kSupabaseClientHeaders {
    final platform = kClientPlatformHeaderValue;
    return platform == null
        ? const <String, String>{}
        : <String, String>{kClientPlatformHeader: platform};
  }

  // ============ Subscription Configuration ============

  /// Test seam for [kSubscriptionsEnabled].
  ///
  /// Exists so the "Apple build that DOES sell subscriptions" configuration is
  /// reachable in tests: [kSubscriptionsEnabled] is derived from
  /// [kIsApplePureByok], so it cannot otherwise be true and Apple at the same
  /// time. Never set in production code; reset it in tearDown.
  @visibleForTesting
  static bool? debugSubscriptionsEnabledOverride;

  /// Whether in-app subscription purchases are enabled.
  /// Disabled in FOSS and on Apple platforms (pure BYOK mode).
  /// Enabled on store Android/Windows
  /// where the Pro tier is sold via RevenueCat (Google Play / Stripe Web
  /// Billing).
  ///
  /// This is the single switch the sync layer keys its subscription behaviour
  /// off: when it is false there is nothing to sell, so a server write denial
  /// must not be attributed to a missing subscription and no paywall or trial
  /// flow may start (see `resolveWriteDenialBlockReason` in
  /// `lib/services/sync/sync_types.dart`). Should Apple subscriptions ever
  /// ship, dropping `!kIsApplePureByok` from this getter restores the paid
  /// behaviour everywhere at once — no sync-layer change is needed.
  static bool get kSubscriptionsEnabled =>
      !kIsFoss &&
      (debugSubscriptionsEnabledOverride ??
          (!kIsApplePureByok &&
              BackendBuildProfile.selected.revenueCatEnabled));

  /// Whether the store SDK itself may start.
  ///
  /// Public Apple builds keep this on for the Tip Jar even though they do not
  /// sell subscriptions. FOSS and isolated Android profiles turn the SDK off.
  static bool get kRevenueCatEnabled =>
      !kIsFoss && BackendBuildProfile.selected.revenueCatEnabled;

  /// Whether the server-proxied free tier is enabled.
  /// Disabled on Apple platforms — Apple treats giving away paid services as
  /// an upsell path that requires IAP. Apple users must bring their own API
  /// key.
  static bool get kServerFreeTierEnabled =>
      !kIsApplePureByok && BackendBuildProfile.selected.serverFreeTierEnabled;

  /// Whether the Tip Jar (consumable IAP) is shown.
  /// Apple-only, replaces subscription as the optional monetization path.
  static bool get kTipJarEnabled => kIsApplePureByok && kRevenueCatEnabled;

  /// RevenueCat Web Purchase Link token (for Stripe checkout on desktop).
  /// From RevenueCat Dashboard > Web section > Purchase Links.
  static String get kWebPurchaseLinkToken =>
      BackendBuildProfile.selected.webPurchaseLinkToken;

  /// RevenueCat public API key for Web Billing (Stripe).
  /// From RevenueCat Dashboard > Apps & Providers > Web app.
  static String get kRevenueCatWebApiKey =>
      BackendBuildProfile.selected.revenueCatWebApiKey;
}
