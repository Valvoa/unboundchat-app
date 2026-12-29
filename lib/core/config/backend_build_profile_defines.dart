// SPDX-License-Identifier: MIT
/// Keys in a complete deployment build profile.
abstract final class BackendBuildProfileDefines {
  static const profile = 'UNBOUND_BACKEND_PROFILE';
  static const hermesEnvironment = 'UNBOUND_HERMES_ENVIRONMENT';
  static const hermesRelayOrigin = 'UNBOUND_HERMES_RELAY_URL';
  static const supabaseUrl = 'UNBOUND_SUPABASE_URL';
  static const supabasePublishableKey = 'UNBOUND_SUPABASE_PUBLISHABLE_KEY';
  static const firebaseProjectId = 'UNBOUND_FIREBASE_PROJECT_ID';
  static const firebaseProjectNumber = 'UNBOUND_FIREBASE_PROJECT_NUMBER';
  static const firebaseAppId = 'UNBOUND_FIREBASE_APP_ID';
  static const androidPackageName = 'UNBOUND_ANDROID_PACKAGE_NAME';
  static const googleWebClientId = 'UNBOUND_GOOGLE_WEB_CLIENT_ID';
  static const revenueCatEnabled = 'UNBOUND_REVENUECAT_ENABLED';
  static const sentryEnabled = 'UNBOUND_SENTRY_ENABLED';
  static const serverFreeTierEnabled = 'UNBOUND_SERVER_FREE_TIER_ENABLED';
  static const hermesRelayFallbackHost = 'HERMES_RELAY_FALLBACK_HOST';
  static const hermesRelayFallbackPort = 'HERMES_RELAY_FALLBACK_PORT';
  static const sentryDsn = 'UNBOUND_SENTRY_DSN';
  static const revenueCatAndroidApiKey = 'UNBOUND_REVENUECAT_ANDROID_KEY';
  static const revenueCatAppleApiKey = 'UNBOUND_REVENUECAT_APPLE_KEY';
  static const webPurchaseLinkToken = 'UNBOUND_WEB_PURCHASE_LINK_TOKEN';
  static const revenueCatWebApiKey = 'UNBOUND_REVENUECAT_WEB_KEY';
  static const termsOfServiceUrl = 'UNBOUND_TERMS_URL';
  static const privacyPolicyUrl = 'UNBOUND_PRIVACY_URL';
  static const storeProductId = 'UNBOUND_STORE_PRODUCT_ID';
  static const supportEndpoint = 'UNBOUND_SUPPORT_URL';
  static const anonymousEmailDomain = 'UNBOUND_ANON_EMAIL_DOMAIN';
  static const passwordResetCallbackUrl = 'UNBOUND_PASSWORD_RESET_CALLBACK_URL';
  static const googleIosClientId = 'GOOGLE_IOS_CLIENT_ID';
  static const updateManifestUrl = 'UNBOUND_UPDATE_MANIFEST_URL';
  static const downloadPageUrl = 'UNBOUND_DOWNLOAD_PAGE_URL';
  static const releaseOrigin = 'UNBOUND_RELEASE_ORIGIN';
  static const connectorReleaseBaseUrl = 'UNBOUND_CONNECTOR_RELEASE_BASE_URL';
  static const openRouterReferer = 'UNBOUND_OPENROUTER_REFERER';
  static const authScheme = 'UNBOUND_AUTH_SCHEME';
  static const androidNativeOauthClientId =
      'UNBOUND_ANDROID_NATIVE_OAUTH_CLIENT_ID';
  static const androidDebugCertificateSha1 =
      'UNBOUND_ANDROID_DEBUG_CERTIFICATE_SHA1';
  static const supabasePublishableKeySha256 = 'UNBOUND_SUPABASE_KEY_SHA256';

  static const appleBundleId = 'UNBOUND_APPLE_BUNDLE_ID';

  static const ownedKeys = <String>{
    appleBundleId,
    profile,
    hermesEnvironment,
    hermesRelayOrigin,
    supabaseUrl,
    supabasePublishableKey,
    firebaseProjectId,
    firebaseProjectNumber,
    firebaseAppId,
    androidPackageName,
    googleWebClientId,
    revenueCatEnabled,
    sentryEnabled,
    serverFreeTierEnabled,
    hermesRelayFallbackHost,
    hermesRelayFallbackPort,
    sentryDsn,
    revenueCatAndroidApiKey,
    revenueCatAppleApiKey,
    webPurchaseLinkToken,
    revenueCatWebApiKey,
    termsOfServiceUrl,
    privacyPolicyUrl,
    storeProductId,
    supportEndpoint,
    anonymousEmailDomain,
    passwordResetCallbackUrl,
    googleIosClientId,
    updateManifestUrl,
    downloadPageUrl,
    releaseOrigin,
    connectorReleaseBaseUrl,
    openRouterReferer,
    authScheme,
    androidNativeOauthClientId,
    androidDebugCertificateSha1,
    supabasePublishableKeySha256,
  };
}
