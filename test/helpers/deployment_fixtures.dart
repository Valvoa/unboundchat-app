// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';

import 'public_copy.dart';

/// Deployment inputs for tests of production and isolated staging behavior.
abstract final class DeploymentFixtures {
  /// The public source copy has no deployment files and gets invented values. In
  /// the private checkout a missing file stays an error.
  static Map<String, Object?> values(String name) =>
      isPublicCopy && name != 'example' ? publicCopyValues(name) : _read(name);

  static Map<String, Object?> _read(String name) => Map<String, Object?>.from(
    jsonDecode(File('config/$name.json').readAsStringSync()) as Map,
  );

  /// The example profile, completed with invented accounts and the public
  /// addresses of the app.
  static Map<String, Object?> publicCopyValues(String name) => {
    ..._read('example'),
    ..._publicCopyShared,
    ...switch (name) {
      'production' => _publicCopyProduction,
      'staging' => _publicCopyStaging,
      _ => throw ArgumentError.value(name, 'name'),
    },
  };

  static BackendBuildProfile get production =>
      BackendBuildProfile.fromValues(values('production'));
  static BackendBuildProfile get staging =>
      BackendBuildProfile.fromValues(values('staging'));
  static String get publicSupabaseUrl =>
      values('production')[BackendBuildProfileDefines.supabaseUrl]! as String;
  static String get publicSupabasePublishableKey =>
      values('production')[BackendBuildProfileDefines.supabasePublishableKey]!
          as String;
  static String get publicGoogleWebClientId =>
      values('production')[BackendBuildProfileDefines.googleWebClientId]!
          as String;
  static String get publicProductionHermesRelayOrigin =>
      values('production')[BackendBuildProfileDefines.hermesRelayOrigin]!
          as String;
  static String get internalStagingPublishableKeySha256 =>
      values(
            'staging',
          )[BackendBuildProfileDefines.supabasePublishableKeySha256]!
          as String;
  static String get internalStagingHermesRelayOrigin =>
      values('staging')[BackendBuildProfileDefines.hermesRelayOrigin]!
          as String;
  static String get internalStagingSupabaseUrl =>
      values('staging')[BackendBuildProfileDefines.supabaseUrl]! as String;
  static String get internalStagingFirebaseProjectId =>
      values('staging')[BackendBuildProfileDefines.firebaseProjectId]!
          as String;
  static String get internalStagingFirebaseProjectNumber =>
      values('staging')[BackendBuildProfileDefines.firebaseProjectNumber]!
          as String;
  static String get internalStagingFirebaseAppId =>
      values('staging')[BackendBuildProfileDefines.firebaseAppId]! as String;
  static String get internalStagingAndroidPackageName =>
      values('staging')[BackendBuildProfileDefines.androidPackageName]!
          as String;
  static String get internalStagingGoogleWebClientId =>
      values('staging')[BackendBuildProfileDefines.googleWebClientId]!
          as String;
  static BackendBuildProfile validateForTesting({
    required Map<String, Object?> values,
    required String flutterAppFlavor,
    required String expectedPublishableKeySha256,
  }) => BackendBuildProfile.fromValues({
    ...DeploymentFixtures.values('staging'),
    ...values,
    BackendBuildProfileDefines.supabasePublishableKeySha256:
        expectedPublishableKeySha256,
  }, flutterAppFlavor: flutterAppFlavor);
}

const _examplePublishableKey = 'sb_publishable_example';
final _publicCopyShared = <String, Object?>{
  BackendBuildProfileDefines.supabasePublishableKey: _examplePublishableKey,
  BackendBuildProfileDefines.supabasePublishableKeySha256: sha256
      .convert(utf8.encode(_examplePublishableKey))
      .toString(),
  BackendBuildProfileDefines.sentryDsn: 'https://public@sentry.example.test/1',
  BackendBuildProfileDefines.revenueCatAndroidApiKey: 'goog_example',
  BackendBuildProfileDefines.revenueCatAppleApiKey: 'appl_example',
  BackendBuildProfileDefines.revenueCatWebApiKey: 'rcb_example',
  BackendBuildProfileDefines.webPurchaseLinkToken: 'example',
  BackendBuildProfileDefines.storeProductId: 'EXAMPLE00000',
  BackendBuildProfileDefines.googleIosClientId:
      '000000000000-exampleexampleexampleexampleexa2.apps.googleusercontent.com',
  BackendBuildProfileDefines.appleBundleId: 'com.marko.unboundchat',
  BackendBuildProfileDefines.anonymousEmailDomain: 'anon.unboundchat.app',
  BackendBuildProfileDefines.termsOfServiceUrl: 'https://unboundchat.net/terms',
  BackendBuildProfileDefines.privacyPolicyUrl:
      'https://unboundchat.net/privacy',
  BackendBuildProfileDefines.supportEndpoint:
      'https://unboundchat.net/api/support',
  BackendBuildProfileDefines.passwordResetCallbackUrl:
      'https://unboundchat.net/auth-callback/',
  BackendBuildProfileDefines.updateManifestUrl:
      'https://unboundchat.net/updates/latest.json',
  BackendBuildProfileDefines.downloadPageUrl:
      'https://unboundchat.net/#download',
  BackendBuildProfileDefines.releaseOrigin: 'https://releases.unboundchat.net',
  BackendBuildProfileDefines.connectorReleaseBaseUrl:
      'https://unboundchat.net/connector',
  BackendBuildProfileDefines.openRouterReferer: 'https://unboundchat.net',
};
const _publicCopyProduction = <String, Object?>{
  BackendBuildProfileDefines.profile: 'production',
  BackendBuildProfileDefines.hermesEnvironment: 'production',
  BackendBuildProfileDefines.hermesRelayOrigin:
      'https://hermes.unboundchat.net',
  BackendBuildProfileDefines.hermesRelayFallbackHost:
      'relay-fallback.unboundchat.net',
  BackendBuildProfileDefines.hermesRelayFallbackPort: 17443,
  BackendBuildProfileDefines.supabaseUrl:
      'https://exampleproductionref.supabase.co',
  BackendBuildProfileDefines.androidPackageName: 'com.marko.unboundchat',
  BackendBuildProfileDefines.googleWebClientId:
      '000000000000-exampleexampleexampleexampleexa1.apps.googleusercontent.com',
  BackendBuildProfileDefines.revenueCatEnabled: true,
  BackendBuildProfileDefines.sentryEnabled: true,
  BackendBuildProfileDefines.serverFreeTierEnabled: true,
};
const _publicCopyStaging = <String, Object?>{
  BackendBuildProfileDefines.profile: 'internalStaging',
  BackendBuildProfileDefines.hermesEnvironment: 'staging',
  BackendBuildProfileDefines.hermesRelayOrigin:
      'https://hermes-staging.example.test',
  BackendBuildProfileDefines.supabaseUrl:
      'https://examplestagingrefabc.supabase.co',
  BackendBuildProfileDefines.androidPackageName:
      'com.marko.unboundchat.staging',
  BackendBuildProfileDefines.googleWebClientId:
      '000000000001-exampleexampleexampleexampleexa3.apps.googleusercontent.com',
  BackendBuildProfileDefines.androidNativeOauthClientId:
      '000000000001-exampleexampleexampleexampleexa4.apps.googleusercontent.com',
  BackendBuildProfileDefines.firebaseProjectId: 'example-staging',
  BackendBuildProfileDefines.firebaseProjectNumber: '000000000001',
  BackendBuildProfileDefines.firebaseAppId: '1:000000000001:android:example',
  BackendBuildProfileDefines.androidDebugCertificateSha1:
      '0000000000000000000000000000000000000000',
};
