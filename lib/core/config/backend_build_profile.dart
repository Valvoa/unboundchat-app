// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'backend_build_profile_defines.dart';
export 'backend_build_profile_defines.dart';

enum BackendBuildProfileKind { public, internalStaging, unconfigured }

enum BackendBuildProfileFailure {
  malformedInput,
  duplicateKey,
  unexpectedFields,
  invalidFieldType,
  unknownProfile,
  partialProfile,
  identityMismatch,
  publishableKeyMismatch,
  flavorMismatch,
}

/// A stable diagnostic that never includes profile values.
final class BackendBuildProfileException implements Exception {
  const BackendBuildProfileException(this.failure);
  final BackendBuildProfileFailure failure;
  String get safeMessage => 'Build profile rejected: ${failure.name}.';
  @override
  String toString() => safeMessage;
}

/// One typed deployment profile; an absent profile is a local BYOK build.
final class BackendBuildProfile {
  const BackendBuildProfile._(this._values, this.kind);
  final Map<String, Object?> _values;
  final BackendBuildProfileKind kind;
  static const internalStagingMarker = 'internalStaging';
  static const publicFlutterFlavor = 'public';
  static const internalStagingFlutterFlavor = 'internalStaging';
  static const unconfigured = BackendBuildProfile._(
    {},
    BackendBuildProfileKind.unconfigured,
  );
  bool get isInternalStaging => kind == BackendBuildProfileKind.internalStaging;
  bool get isConfigured => kind != BackendBuildProfileKind.unconfigured;
  String get flutterFlavor =>
      isInternalStaging ? internalStagingFlutterFlavor : publicFlutterFlavor;
  String _string(String key) => _values[key] as String? ?? '';
  bool _flag(String key) => _values[key] as bool? ?? false;
  String get hermesEnvironment => isConfigured
      ? _string(BackendBuildProfileDefines.hermesEnvironment)
      : 'off';
  String? get hermesRelayOrigin =>
      _string(BackendBuildProfileDefines.hermesRelayOrigin).isEmpty
      ? null
      : _string(BackendBuildProfileDefines.hermesRelayOrigin);
  String get supabaseUrl => _string(BackendBuildProfileDefines.supabaseUrl);
  String get supabasePublishableKey =>
      _string(BackendBuildProfileDefines.supabasePublishableKey);
  String get firebaseProjectId =>
      _string(BackendBuildProfileDefines.firebaseProjectId);
  String get firebaseProjectNumber =>
      _string(BackendBuildProfileDefines.firebaseProjectNumber);
  String get firebaseAppId => _string(BackendBuildProfileDefines.firebaseAppId);
  String get androidPackageName =>
      _string(BackendBuildProfileDefines.androidPackageName);
  String get googleWebClientId =>
      _string(BackendBuildProfileDefines.googleWebClientId);
  bool get revenueCatEnabled =>
      _flag(BackendBuildProfileDefines.revenueCatEnabled);
  bool get sentryEnabled => _flag(BackendBuildProfileDefines.sentryEnabled);
  bool get serverFreeTierEnabled =>
      _flag(BackendBuildProfileDefines.serverFreeTierEnabled);
  String get hermesRelayFallbackHost =>
      _string(BackendBuildProfileDefines.hermesRelayFallbackHost);
  int get hermesRelayFallbackPort =>
      _values[BackendBuildProfileDefines.hermesRelayFallbackPort] as int? ?? 0;
  String get sentryDsn => _string(BackendBuildProfileDefines.sentryDsn);
  String get revenueCatAndroidApiKey =>
      _string(BackendBuildProfileDefines.revenueCatAndroidApiKey);
  String get revenueCatAppleApiKey =>
      _string(BackendBuildProfileDefines.revenueCatAppleApiKey);
  String get webPurchaseLinkToken =>
      _string(BackendBuildProfileDefines.webPurchaseLinkToken);
  String get revenueCatWebApiKey =>
      _string(BackendBuildProfileDefines.revenueCatWebApiKey);
  String get termsOfServiceUrl =>
      _string(BackendBuildProfileDefines.termsOfServiceUrl);
  String get privacyPolicyUrl =>
      _string(BackendBuildProfileDefines.privacyPolicyUrl);
  String get storeProductId =>
      _string(BackendBuildProfileDefines.storeProductId);
  String get supportEndpoint =>
      _string(BackendBuildProfileDefines.supportEndpoint);
  String get anonymousEmailDomain =>
      _string(BackendBuildProfileDefines.anonymousEmailDomain);
  String get passwordResetCallbackUrl =>
      _string(BackendBuildProfileDefines.passwordResetCallbackUrl);
  String get googleIosClientId =>
      _string(BackendBuildProfileDefines.googleIosClientId);
  String get updateManifestUrl =>
      _string(BackendBuildProfileDefines.updateManifestUrl);
  String get downloadPageUrl =>
      _string(BackendBuildProfileDefines.downloadPageUrl);
  String get releaseOrigin => _string(BackendBuildProfileDefines.releaseOrigin);
  String get connectorReleaseBaseUrl =>
      _string(BackendBuildProfileDefines.connectorReleaseBaseUrl);
  String get openRouterReferer =>
      _string(BackendBuildProfileDefines.openRouterReferer);
  String get authScheme =>
      _string(BackendBuildProfileDefines.authScheme).isEmpty
      ? 'unboundchat'
      : _string(BackendBuildProfileDefines.authScheme);
  String get androidNativeOauthClientId =>
      _string(BackendBuildProfileDefines.androidNativeOauthClientId);
  String get androidDebugCertificateSha1 =>
      _string(BackendBuildProfileDefines.androidDebugCertificateSha1);
  String get supabasePublishableKeySha256 =>
      _string(BackendBuildProfileDefines.supabasePublishableKeySha256);

  String get appleBundleId => _string(BackendBuildProfileDefines.appleBundleId);

  static BackendBuildProfile? debugSelectedOverride;
  static BackendBuildProfile get selected {
    const isProduct = bool.fromEnvironment('dart.vm.product');
    final debugOverride = debugSelectedOverride;
    if (isProduct && debugOverride != null) {
      throw const BackendBuildProfileException(
        BackendBuildProfileFailure.unknownProfile,
      );
    }
    return debugOverride ?? _compileTimeSelected;
  }

  /// Validate before creating any services.
  static void validateSelected() {
    selected;
  }

  /// Decode and validate an entire JSON profile atomically.
  static BackendBuildProfile validateDefinesFile(
    String source, {
    required String flutterAppFlavor,
  }) => fromValues(
    decodeBackendBuildProfileJson(source),
    flutterAppFlavor: flutterAppFlavor,
  );

  /// Validate typed JSON or the string representation carried by Dart defines.
  static BackendBuildProfile fromValues(
    Map<String, Object?> values, {
    String flutterAppFlavor = '',
    bool compiled = false,
  }) {
    Never reject(BackendBuildProfileFailure failure) =>
        throw BackendBuildProfileException(failure);
    if (values.length != BackendBuildProfileDefines.ownedKeys.length ||
        !values.keys.toSet().containsAll(
          BackendBuildProfileDefines.ownedKeys,
        )) {
      reject(BackendBuildProfileFailure.unexpectedFields);
    }
    final parsed = <String, Object?>{};
    for (final entry in values.entries) {
      final value = entry.value;
      if (_boolKeys.contains(entry.key)) {
        if (compiled && (value == 'true' || value == 'false')) {
          parsed[entry.key] = value == 'true';
        } else if (!compiled && value is bool) {
          parsed[entry.key] = value;
        } else {
          reject(BackendBuildProfileFailure.invalidFieldType);
        }
      } else if (entry.key ==
          BackendBuildProfileDefines.hermesRelayFallbackPort) {
        final port = compiled && value is String ? int.tryParse(value) : value;
        if (port is! int || port < 0 || port > 65535) {
          reject(BackendBuildProfileFailure.invalidFieldType);
        }
        parsed[entry.key] = port;
      } else {
        if (value is! String || value.trim() != value) {
          reject(BackendBuildProfileFailure.invalidFieldType);
        }
        parsed[entry.key] = value;
      }
    }
    final marker = parsed[BackendBuildProfileDefines.profile];
    final kind = switch (marker) {
      'production' => BackendBuildProfileKind.public,
      'internalStaging' => BackendBuildProfileKind.internalStaging,
      'unconfigured' => BackendBuildProfileKind.unconfigured,
      _ => reject(BackendBuildProfileFailure.unknownProfile),
    };
    final result = BackendBuildProfile._(Map.unmodifiable(parsed), kind);
    final backendFlavor = switch (flutterAppFlavor) {
      'playPublic' || 'fossPublic' => publicFlutterFlavor,
      'playInternalStaging' => internalStagingFlutterFlavor,
      _ => flutterAppFlavor,
    };
    if (backendFlavor.isNotEmpty && backendFlavor != result.flutterFlavor) {
      reject(BackendBuildProfileFailure.flavorMismatch);
    }
    if (kind == BackendBuildProfileKind.unconfigured) {
      // Example files cannot accidentally activate even an optional endpoint.
      const localKeys = {
        BackendBuildProfileDefines.profile,
        BackendBuildProfileDefines.hermesEnvironment,
        BackendBuildProfileDefines.androidPackageName,
        BackendBuildProfileDefines.appleBundleId,
        BackendBuildProfileDefines.authScheme,
      };
      if (parsed[BackendBuildProfileDefines.hermesEnvironment] != 'off' ||
          parsed.entries.any(
            (entry) =>
                !localKeys.contains(entry.key) &&
                entry.value != '' &&
                entry.value != false &&
                entry.value != 0,
          )) {
        reject(BackendBuildProfileFailure.identityMismatch);
      }
      if (result.supabaseUrl.isNotEmpty ||
          result.supabasePublishableKey.isNotEmpty ||
          result.hermesRelayOrigin != null ||
          result.revenueCatEnabled ||
          result.sentryEnabled ||
          result.serverFreeTierEnabled) {
        reject(BackendBuildProfileFailure.identityMismatch);
      }
      return result;
    }
    for (final key in _httpsKeys) {
      final value = parsed[key]! as String;
      if (value.isEmpty) continue;
      final uri = Uri.tryParse(value);
      if (uri == null ||
          uri.scheme != 'https' ||
          uri.host.isEmpty ||
          (key != BackendBuildProfileDefines.sentryDsn &&
              uri.userInfo.isNotEmpty)) {
        reject(BackendBuildProfileFailure.identityMismatch);
      }
    }
    // Installers use this directory in shell commands. Admit only canonical
    // URLs with literal, unreserved path segments, never shell syntax.
    if (result.connectorReleaseBaseUrl.isNotEmpty) {
      final value = result.connectorReleaseBaseUrl;
      final uri = Uri.parse(value);
      if (!_isProfileHost(uri.host) ||
          uri.hasQuery ||
          uri.hasFragment ||
          value.endsWith('/') ||
          value != uri.toString() ||
          uri.pathSegments.any(
            (part) =>
                part == '.' ||
                part == '..' ||
                !RegExp(r'^[A-Za-z0-9._~-]+$').hasMatch(part),
          )) {
        reject(BackendBuildProfileFailure.identityMismatch);
      }
    }
    if (result.androidPackageName.isEmpty ||
        result.appleBundleId.isEmpty ||
        result.authScheme.isEmpty ||
        result.supabaseUrl.isEmpty ||
        result.supabasePublishableKey.isEmpty ||
        result.googleWebClientId.isEmpty ||
        result.anonymousEmailDomain.isEmpty) {
      reject(BackendBuildProfileFailure.partialProfile);
    }
    for (final key in [
      BackendBuildProfileDefines.supabaseUrl,
      BackendBuildProfileDefines.hermesRelayOrigin,
      BackendBuildProfileDefines.releaseOrigin,
    ]) {
      final value = parsed[key]! as String;
      if (value.isNotEmpty && Uri.parse(value).origin != value) {
        reject(BackendBuildProfileFailure.identityMismatch);
      }
    }
    if (!RegExp(r'^[a-z][a-z0-9+.-]*$').hasMatch(result.authScheme) ||
        !RegExp(
          r'^[a-zA-Z][a-zA-Z0-9_]*(\.[a-zA-Z][a-zA-Z0-9_]*)+$',
        ).hasMatch(result.androidPackageName) ||
        result.hermesRelayFallbackHost.isNotEmpty &&
            result.hermesRelayFallbackPort == 0) {
      reject(BackendBuildProfileFailure.identityMismatch);
    }
    for (final value in [
      result.googleWebClientId,
      result.googleIosClientId,
      result.androidNativeOauthClientId,
    ]) {
      if (value.isNotEmpty &&
          !RegExp(
            r'^[0-9]+-[a-z0-9]+\.apps\.googleusercontent\.com$',
          ).hasMatch(value)) {
        reject(BackendBuildProfileFailure.identityMismatch);
      }
    }
    if (!_isProfileHost(result.anonymousEmailDomain) ||
        result.hermesRelayFallbackHost.isNotEmpty &&
            !_isProfileHost(result.hermesRelayFallbackHost)) {
      reject(BackendBuildProfileFailure.identityMismatch);
    }
    if (result.isInternalStaging &&
        (result.firebaseProjectNumber.isEmpty ||
            result.androidNativeOauthClientId.isEmpty ||
            !RegExp(r'^[0-9]+$').hasMatch(result.firebaseProjectNumber) ||
            !RegExp(
              r'^[0-9a-f]{40}$',
            ).hasMatch(result.androidDebugCertificateSha1))) {
      reject(BackendBuildProfileFailure.partialProfile);
    }
    final expected = result.supabasePublishableKeySha256;
    if (sha256.convert(utf8.encode(result.supabasePublishableKey)).toString() !=
        expected) {
      reject(BackendBuildProfileFailure.publishableKeyMismatch);
    }
    if (result.hermesEnvironment !=
            (result.isInternalStaging ? 'staging' : 'production') &&
        result.hermesEnvironment != 'off') {
      reject(BackendBuildProfileFailure.identityMismatch);
    }
    final origin = result.hermesRelayOrigin;
    if (result.hermesEnvironment != 'off' &&
        (origin == null || Uri.parse(origin).origin != origin)) {
      reject(BackendBuildProfileFailure.identityMismatch);
    }
    if (result.sentryEnabled && result.sentryDsn.isEmpty ||
        result.revenueCatEnabled &&
            (result.revenueCatAndroidApiKey.isEmpty ||
                result.revenueCatAppleApiKey.isEmpty ||
                result.revenueCatWebApiKey.isEmpty ||
                result.webPurchaseLinkToken.isEmpty)) {
      reject(BackendBuildProfileFailure.partialProfile);
    }
    if (result.isInternalStaging &&
        (result.revenueCatEnabled ||
            result.sentryEnabled ||
            result.serverFreeTierEnabled ||
            result.firebaseProjectId.isEmpty ||
            result.firebaseAppId.isEmpty)) {
      reject(BackendBuildProfileFailure.identityMismatch);
    }
    return result;
  }
}

const _boolKeys = {
  BackendBuildProfileDefines.revenueCatEnabled,
  BackendBuildProfileDefines.sentryEnabled,
  BackendBuildProfileDefines.serverFreeTierEnabled,
};
const _httpsKeys = {
  BackendBuildProfileDefines.supabaseUrl,
  BackendBuildProfileDefines.hermesRelayOrigin,
  BackendBuildProfileDefines.sentryDsn,
  BackendBuildProfileDefines.termsOfServiceUrl,
  BackendBuildProfileDefines.privacyPolicyUrl,
  BackendBuildProfileDefines.supportEndpoint,
  BackendBuildProfileDefines.passwordResetCallbackUrl,
  BackendBuildProfileDefines.updateManifestUrl,
  BackendBuildProfileDefines.downloadPageUrl,
  BackendBuildProfileDefines.releaseOrigin,
  BackendBuildProfileDefines.connectorReleaseBaseUrl,
  BackendBuildProfileDefines.openRouterReferer,
};
bool _isProfileHost(String value) =>
    value.isNotEmpty &&
    value.length <= 253 &&
    value
        .split('.')
        .every(
          (label) =>
              label.length <= 63 &&
              RegExp(r'^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?$').hasMatch(label),
        );

final BackendBuildProfile _compileTimeSelected = _selectCompileTimeProfile();
BackendBuildProfile _selectCompileTimeProfile() {
  const values = <String, Object?>{
    BackendBuildProfileDefines.appleBundleId: String.fromEnvironment(
      BackendBuildProfileDefines.appleBundleId,
    ),
    BackendBuildProfileDefines.profile: String.fromEnvironment(
      BackendBuildProfileDefines.profile,
    ),
    BackendBuildProfileDefines.hermesEnvironment: String.fromEnvironment(
      BackendBuildProfileDefines.hermesEnvironment,
    ),
    BackendBuildProfileDefines.hermesRelayOrigin: String.fromEnvironment(
      BackendBuildProfileDefines.hermesRelayOrigin,
    ),
    BackendBuildProfileDefines.supabaseUrl: String.fromEnvironment(
      BackendBuildProfileDefines.supabaseUrl,
    ),
    BackendBuildProfileDefines.supabasePublishableKey: String.fromEnvironment(
      BackendBuildProfileDefines.supabasePublishableKey,
    ),
    BackendBuildProfileDefines.firebaseProjectId: String.fromEnvironment(
      BackendBuildProfileDefines.firebaseProjectId,
    ),
    BackendBuildProfileDefines.firebaseProjectNumber: String.fromEnvironment(
      BackendBuildProfileDefines.firebaseProjectNumber,
    ),
    BackendBuildProfileDefines.firebaseAppId: String.fromEnvironment(
      BackendBuildProfileDefines.firebaseAppId,
    ),
    BackendBuildProfileDefines.androidPackageName: String.fromEnvironment(
      BackendBuildProfileDefines.androidPackageName,
    ),
    BackendBuildProfileDefines.googleWebClientId: String.fromEnvironment(
      BackendBuildProfileDefines.googleWebClientId,
    ),
    BackendBuildProfileDefines.revenueCatEnabled: String.fromEnvironment(
      BackendBuildProfileDefines.revenueCatEnabled,
    ),
    BackendBuildProfileDefines.sentryEnabled: String.fromEnvironment(
      BackendBuildProfileDefines.sentryEnabled,
    ),
    BackendBuildProfileDefines.serverFreeTierEnabled: String.fromEnvironment(
      BackendBuildProfileDefines.serverFreeTierEnabled,
    ),
    BackendBuildProfileDefines.hermesRelayFallbackHost: String.fromEnvironment(
      BackendBuildProfileDefines.hermesRelayFallbackHost,
    ),
    BackendBuildProfileDefines.hermesRelayFallbackPort: String.fromEnvironment(
      BackendBuildProfileDefines.hermesRelayFallbackPort,
    ),
    BackendBuildProfileDefines.sentryDsn: String.fromEnvironment(
      BackendBuildProfileDefines.sentryDsn,
    ),
    BackendBuildProfileDefines.revenueCatAndroidApiKey: String.fromEnvironment(
      BackendBuildProfileDefines.revenueCatAndroidApiKey,
    ),
    BackendBuildProfileDefines.revenueCatAppleApiKey: String.fromEnvironment(
      BackendBuildProfileDefines.revenueCatAppleApiKey,
    ),
    BackendBuildProfileDefines.webPurchaseLinkToken: String.fromEnvironment(
      BackendBuildProfileDefines.webPurchaseLinkToken,
    ),
    BackendBuildProfileDefines.revenueCatWebApiKey: String.fromEnvironment(
      BackendBuildProfileDefines.revenueCatWebApiKey,
    ),
    BackendBuildProfileDefines.termsOfServiceUrl: String.fromEnvironment(
      BackendBuildProfileDefines.termsOfServiceUrl,
    ),
    BackendBuildProfileDefines.privacyPolicyUrl: String.fromEnvironment(
      BackendBuildProfileDefines.privacyPolicyUrl,
    ),
    BackendBuildProfileDefines.storeProductId: String.fromEnvironment(
      BackendBuildProfileDefines.storeProductId,
    ),
    BackendBuildProfileDefines.supportEndpoint: String.fromEnvironment(
      BackendBuildProfileDefines.supportEndpoint,
    ),
    BackendBuildProfileDefines.anonymousEmailDomain: String.fromEnvironment(
      BackendBuildProfileDefines.anonymousEmailDomain,
    ),
    BackendBuildProfileDefines.passwordResetCallbackUrl: String.fromEnvironment(
      BackendBuildProfileDefines.passwordResetCallbackUrl,
    ),
    BackendBuildProfileDefines.googleIosClientId: String.fromEnvironment(
      BackendBuildProfileDefines.googleIosClientId,
    ),
    BackendBuildProfileDefines.updateManifestUrl: String.fromEnvironment(
      BackendBuildProfileDefines.updateManifestUrl,
    ),
    BackendBuildProfileDefines.downloadPageUrl: String.fromEnvironment(
      BackendBuildProfileDefines.downloadPageUrl,
    ),
    BackendBuildProfileDefines.releaseOrigin: String.fromEnvironment(
      BackendBuildProfileDefines.releaseOrigin,
    ),
    BackendBuildProfileDefines.connectorReleaseBaseUrl: String.fromEnvironment(
      BackendBuildProfileDefines.connectorReleaseBaseUrl,
    ),
    BackendBuildProfileDefines.openRouterReferer: String.fromEnvironment(
      BackendBuildProfileDefines.openRouterReferer,
    ),
    BackendBuildProfileDefines.authScheme: String.fromEnvironment(
      BackendBuildProfileDefines.authScheme,
    ),
    BackendBuildProfileDefines.androidNativeOauthClientId:
        String.fromEnvironment(
          BackendBuildProfileDefines.androidNativeOauthClientId,
        ),
    BackendBuildProfileDefines.androidDebugCertificateSha1:
        String.fromEnvironment(
          BackendBuildProfileDefines.androidDebugCertificateSha1,
        ),
    BackendBuildProfileDefines.supabasePublishableKeySha256:
        String.fromEnvironment(
          BackendBuildProfileDefines.supabasePublishableKeySha256,
        ),
  };
  if (values.values.every((value) => value == '')) {
    return BackendBuildProfile.unconfigured;
  }
  // Flutter appends explicit defines after file inputs. A separate off switch
  // avoids a duplicate identity key, which the native guard must reject.
  return BackendBuildProfile.fromValues(
    {
      ...values,
      if (const bool.fromEnvironment('UNBOUND_DISABLE_HERMES'))
        BackendBuildProfileDefines.hermesEnvironment: 'off',
    },
    compiled: true,
    flutterAppFlavor: const String.fromEnvironment('FLUTTER_APP_FLAVOR'),
  );
}

/// Decodes one complete object and rejects duplicate keys before values are
/// discarded by Dart's normal JSON map decoder.
Map<String, Object?> decodeBackendBuildProfileJson(String source) {
  try {
    final keys = _topLevelJsonKeys(source);
    if (keys.toSet().length != keys.length) {
      throw const BackendBuildProfileException(
        BackendBuildProfileFailure.duplicateKey,
      );
    }
    final decoded = jsonDecode(source);
    if (decoded is! Map<String, dynamic>) {
      throw const BackendBuildProfileException(
        BackendBuildProfileFailure.malformedInput,
      );
    }
    return Map<String, Object?>.unmodifiable(decoded);
  } on BackendBuildProfileException {
    rethrow;
  } on FormatException {
    throw const BackendBuildProfileException(
      BackendBuildProfileFailure.malformedInput,
    );
  }
}

List<String> _topLevelJsonKeys(String source) {
  final keys = <String>[];
  var objectDepth = 0;
  var arrayDepth = 0;
  var index = 0;
  var expectingKey = false;

  while (index < source.length) {
    final code = source.codeUnitAt(index);
    if (code == 0x22) {
      final end = _jsonStringEnd(source, index);
      if (objectDepth == 1 && arrayDepth == 0 && expectingKey) {
        final decoded = jsonDecode(source.substring(index, end + 1));
        if (decoded is! String) {
          throw const FormatException();
        }
        keys.add(decoded);
        expectingKey = false;
      }
      index = end + 1;
      continue;
    }
    if (code == 0x7b) {
      objectDepth++;
      if (objectDepth == 1) expectingKey = true;
    } else if (code == 0x7d) {
      objectDepth--;
    } else if (code == 0x5b) {
      arrayDepth++;
    } else if (code == 0x5d) {
      arrayDepth--;
    } else if (code == 0x2c && objectDepth == 1 && arrayDepth == 0) {
      expectingKey = true;
    }
    index++;
  }
  return keys;
}

int _jsonStringEnd(String source, int start) {
  var escaped = false;
  for (var index = start + 1; index < source.length; index++) {
    final code = source.codeUnitAt(index);
    if (escaped) {
      escaped = false;
    } else if (code == 0x5c) {
      escaped = true;
    } else if (code == 0x22) {
      return index;
    }
  }
  throw const FormatException();
}
