// SPDX-License-Identifier: MIT
import 'package:platform_api/platform_api.dart' show StoreUpdateOperation;

import '../../core/config/backend_build_profile.dart';

import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';

import '../../core/errors/exceptions.dart';
import '../logging/log_fields.dart';

const int currentUpdateManifestVersion = 2;
const String updateManifestSignatureAlgorithm = 'Ed25519';

/// An update manifest could not be fetched, trusted or decoded.
class UpdateManifestException with LoggableError implements Exception {
  const UpdateManifestException(this.code);

  final String code;

  @override
  String get errorCode => switch (code) {
    'provider_rate_limited' => AppErrorCode.providerRateLimited,
    'provider_service_unavailable' => AppErrorCode.providerServiceUnavailable,
    'provider_invalid_request' => AppErrorCode.providerInvalidRequest,
    'provider_api_error' => AppErrorCode.providerApiError,
    'update_manifest_key_missing' => AppErrorCode.updateManifestKeyMissing,
    'update_manifest_key_invalid' => AppErrorCode.updateManifestKeyInvalid,
    'update_manifest_invalid' => AppErrorCode.updateManifestInvalid,
    'update_manifest_signature_algorithm_invalid' =>
      AppErrorCode.updateManifestSignatureAlgorithmInvalid,
    'update_manifest_signature_missing' =>
      AppErrorCode.updateManifestSignatureMissing,
    'update_manifest_signature_invalid' =>
      AppErrorCode.updateManifestSignatureInvalid,
    'update_manifest_payload_invalid' =>
      AppErrorCode.updateManifestPayloadInvalid,
    'update_manifest_version_unsupported' =>
      AppErrorCode.updateManifestVersionUnsupported,
    'update_manifest_version_invalid' =>
      AppErrorCode.updateManifestVersionInvalid,
    'update_manifest_number_invalid' =>
      AppErrorCode.updateManifestNumberInvalid,
    'update_manifest_sha256_invalid' =>
      AppErrorCode.updateManifestSha256Invalid,
    'update_manifest_publisher_invalid' =>
      AppErrorCode.updateManifestPublisherInvalid,
    'update_manifest_kill_switch_invalid' =>
      AppErrorCode.updateManifestKillSwitchInvalid,
    'update_download_origin_invalid' =>
      AppErrorCode.updateDownloadOriginInvalid,
    'update_manifest_origin_invalid' =>
      AppErrorCode.updateManifestOriginInvalid,
    'update_manifest_too_large' => AppErrorCode.updateManifestTooLarge,
    'update_manifest_field_invalid:version' =>
      AppErrorCode.updateManifestVersionFieldInvalid,
    'update_manifest_field_invalid:build_number' =>
      AppErrorCode.updateManifestBuildNumberFieldInvalid,
    'update_manifest_field_invalid:download_url' =>
      AppErrorCode.updateManifestDownloadUrlFieldInvalid,
    'update_manifest_field_invalid:release_notes' =>
      AppErrorCode.updateManifestReleaseNotesFieldInvalid,
    'update_manifest_field_invalid:release_date' =>
      AppErrorCode.updateManifestReleaseDateFieldInvalid,
    'update_manifest_field_invalid:min_version' =>
      AppErrorCode.updateManifestMinVersionFieldInvalid,
    'update_manifest_field_invalid:file_size' =>
      AppErrorCode.updateManifestFileSizeFieldInvalid,
    'update_manifest_field_invalid:android_version' =>
      AppErrorCode.updateManifestAndroidVersionFieldInvalid,
    'update_manifest_field_invalid:android_build_number' =>
      AppErrorCode.updateManifestAndroidBuildNumberFieldInvalid,
    'update_manifest_field_invalid:android_min_version' =>
      AppErrorCode.updateManifestAndroidMinVersionFieldInvalid,
    'update_manifest_field_invalid:installer_sha256' =>
      AppErrorCode.updateManifestInstallerSha256FieldInvalid,
    'update_manifest_field_invalid:authenticode_publisher' =>
      AppErrorCode.updateManifestAuthenticodePublisherFieldInvalid,
    _ => AppErrorCode.updateManifestFailureUnclassified,
  };

  @override
  Map<String, LogValue> get fields => {
    'manifestCode': LogValue.errorCode(code),
  };

  @override
  String toString() => code;
}

/// Verifies the detached Ed25519 signature before parsing update metadata.
class UpdateManifestVerifier {
  UpdateManifestVerifier._(this._publicKey, this._releaseOrigin);

  final SimplePublicKey _publicKey;
  final String? _releaseOrigin;

  factory UpdateManifestVerifier.fromBase64Url(
    String encodedPublicKey, {
    String? releaseOrigin,
  }) {
    if (encodedPublicKey.isEmpty) {
      throw const UpdateManifestException('update_manifest_key_missing');
    }
    final bytes = _decodeBase64Url(
      encodedPublicKey,
      failureCode: 'update_manifest_key_invalid',
    );
    if (bytes.length != 32) {
      throw const UpdateManifestException('update_manifest_key_invalid');
    }
    return UpdateManifestVerifier._(
      SimplePublicKey(bytes, type: KeyPairType.ed25519),
      releaseOrigin,
    );
  }

  Future<UpdateInfo> verifyAndParse(Object? manifest) async {
    if (manifest is! Map) {
      throw const UpdateManifestException('update_manifest_invalid');
    }
    final root = Map<String, dynamic>.from(manifest);
    if (root['signature_algorithm'] != updateManifestSignatureAlgorithm) {
      throw const UpdateManifestException(
        'update_manifest_signature_algorithm_invalid',
      );
    }

    final encodedPayload = root['signed_payload'];
    final encodedSignature = root['signature'];
    if (encodedPayload is! String || encodedSignature is! String) {
      throw const UpdateManifestException('update_manifest_signature_missing');
    }

    final payloadBytes = _decodeBase64Url(
      encodedPayload,
      failureCode: 'update_manifest_payload_invalid',
    );
    final signatureBytes = _decodeBase64Url(
      encodedSignature,
      failureCode: 'update_manifest_signature_invalid',
    );
    if (signatureBytes.length != 64) {
      throw const UpdateManifestException('update_manifest_signature_invalid');
    }

    final valid = await Ed25519().verify(
      payloadBytes,
      signature: Signature(signatureBytes, publicKey: _publicKey),
    );
    if (!valid) {
      throw const UpdateManifestException('update_manifest_signature_invalid');
    }

    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(payloadBytes, allowMalformed: false));
    } on FormatException {
      throw const UpdateManifestException('update_manifest_payload_invalid');
    }
    if (decoded is! Map) {
      throw const UpdateManifestException('update_manifest_payload_invalid');
    }
    return UpdateInfo._fromSignedPayload(
      Map<String, dynamic>.from(decoded),
      _releaseOrigin,
    );
  }

  static List<int> _decodeBase64Url(
    String encoded, {
    required String failureCode,
  }) {
    if (encoded.isEmpty ||
        encoded.contains('=') ||
        !RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(encoded)) {
      throw UpdateManifestException(failureCode);
    }
    try {
      return base64Url.decode(base64Url.normalize(encoded));
    } on FormatException {
      throw UpdateManifestException(failureCode);
    }
  }
}

/// Trusted update information parsed from a signed Windows manifest or the
/// legacy Android metadata surface.
class UpdateInfo {
  const UpdateInfo._({
    required this.version,
    required this.buildNumber,
    required this.downloadUrl,
    required this.releaseNotes,
    required this.releaseDate,
    required this.minVersion,
    required this.fileSize,
    required this.androidVersion,
    required this.androidBuildNumber,
    required this.androidMinVersion,
    required this.androidDownloadUrl,
    required this.androidFileSize,
    required this.androidSha256,
    required this.windowsUpdateEnabled,
    required this.installerSha256,
    required this.authenticodePublisher,
    required bool verifiedWindowsArtifact,
    this.hasReleaseVersion = true,
  }) : _verifiedWindowsArtifact = verifiedWindowsArtifact;

  /// Latest available version (for example, `1.5.38`).
  final String version;

  /// Whether the version describes the offer rather than the installed app.
  final bool hasReleaseVersion;

  /// Build number for the latest version.
  final int buildNumber;

  /// Direct Windows installer URL; empty for an explicitly retired channel.
  final String downloadUrl;

  /// Release notes / changelog.
  final String? releaseNotes;

  /// Release date.
  final DateTime? releaseDate;

  /// Minimum supported Windows version.
  final String? minVersion;

  /// Signed installer size in bytes.
  final int? fileSize;

  /// Android-specific version (allows independent release cycles).
  final String? androidVersion;

  /// Android-specific build number.
  final int? androidBuildNumber;

  /// Android-specific minimum version.
  final String? androidMinVersion;

  /// Direct APK identity from the signed manifest, when published.
  final String? androidDownloadUrl;
  final int? androidFileSize;
  final String? androidSha256;

  /// Whether a direct APK is fully described by signed release metadata.
  bool get hasVerifiedAndroidArtifact =>
      androidDownloadUrl != null &&
      androidFileSize != null &&
      androidSha256 != null;

  /// Signed kill switch for direct Windows updates.
  final bool windowsUpdateEnabled;

  /// Signed lowercase SHA-256 digest for the Windows installer.
  final String? installerSha256;

  /// Signed exact Authenticode certificate subject expected on the installer.
  final String? authenticodePublisher;

  final bool _verifiedWindowsArtifact;

  /// True only when all Windows artifact fields came from a valid v2 signature.
  bool get hasVerifiedWindowsArtifact =>
      _verifiedWindowsArtifact &&
      fileSize != null &&
      installerSha256 != null &&
      authenticodePublisher != null;

  /// True only when the signed artifact is verified and direct updates enabled.
  bool get canInstallWindowsUpdate =>
      windowsUpdateEnabled && hasVerifiedWindowsArtifact;

  /// Returns the version for the current platform.
  String get platformVersion {
    if (Platform.isAndroid && androidVersion != null) {
      return androidVersion!;
    }
    return version;
  }

  /// Returns the build number for the current platform.
  int get platformBuildNumber {
    if (Platform.isAndroid && androidBuildNumber != null) {
      return androidBuildNumber!;
    }
    return buildNumber;
  }

  /// Returns the minimum version for the current platform.
  String? get platformMinVersion {
    if (Platform.isAndroid) return androidMinVersion;
    return minVersion;
  }

  /// Parses the backwards-compatible unsigned fields used only by Android.
  factory UpdateInfo.fromLegacyAndroidJson(Map<String, dynamic> json) {
    return UpdateInfo._(
      version: _requiredString(json, 'version'),
      buildNumber: _requiredInt(json, 'build_number'),
      downloadUrl: _requiredString(json, 'download_url'),
      releaseNotes: _optionalString(json, 'release_notes'),
      releaseDate: _optionalDate(json, 'release_date'),
      minVersion: _optionalString(json, 'min_version'),
      fileSize: _optionalInt(json, 'file_size'),
      androidVersion: _optionalString(json, 'android_version'),
      androidBuildNumber: _optionalInt(json, 'android_build_number'),
      androidMinVersion: _optionalString(json, 'android_min_version'),
      androidDownloadUrl: null,
      androidFileSize: null,
      androidSha256: null,
      windowsUpdateEnabled: false,
      installerSha256: null,
      authenticodePublisher: null,
      verifiedWindowsArtifact: false,
    );
  }

  /// Old-dialog metadata when Play has no matching release description.
  factory UpdateInfo.playCompatibility(String installedVersion, int build) =>
      UpdateInfo._(
        version: installedVersion,
        buildNumber: build,
        downloadUrl: '',
        releaseNotes: null,
        releaseDate: null,
        minVersion: null,
        fileSize: null,
        androidVersion: null,
        androidBuildNumber: null,
        androidMinVersion: null,
        androidDownloadUrl: null,
        androidFileSize: null,
        androidSha256: null,
        windowsUpdateEnabled: false,
        installerSha256: null,
        authenticodePublisher: null,
        verifiedWindowsArtifact: false,
        hasReleaseVersion: false,
      );

  factory UpdateInfo._fromSignedPayload(
    Map<String, dynamic> json,
    String? releaseOrigin,
  ) {
    if (json['manifest_version'] != currentUpdateManifestVersion) {
      throw const UpdateManifestException(
        'update_manifest_version_unsupported',
      );
    }

    final version = _requiredString(json, 'version');
    if (!RegExp(r'^\d+\.\d+\.\d+$').hasMatch(version)) {
      throw const UpdateManifestException('update_manifest_version_invalid');
    }
    final buildNumber = _requiredInt(json, 'build_number');
    if (buildNumber < 0) {
      throw const UpdateManifestException('update_manifest_number_invalid');
    }
    final enabled = json['windows_update_enabled'];
    if (enabled is! bool) {
      throw const UpdateManifestException(
        'update_manifest_kill_switch_invalid',
      );
    }
    final hasWindowsArtifact = const [
      'download_url',
      'file_size',
      'installer_sha256',
    ].any((key) => json[key] != null);
    String downloadUrl = '';
    int? fileSize;
    String? digest;
    final publisher = _optionalString(json, 'authenticode_publisher');
    // Complete Windows identities keep every existing validation, even when
    // disabled. An Android-only manifest cannot invent a Windows artifact.
    if (enabled || hasWindowsArtifact) {
      fileSize = _requiredInt(json, 'file_size');
      if (fileSize <= 0) {
        throw const UpdateManifestException('update_manifest_number_invalid');
      }
      downloadUrl = _requiredString(json, 'download_url');
      _validateInstallerUri(downloadUrl, version, buildNumber, releaseOrigin);
      digest = _requiredString(json, 'installer_sha256');
      if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(digest)) {
        throw const UpdateManifestException('update_manifest_sha256_invalid');
      }
    } else if (publisher != null) {
      throw const UpdateManifestException('update_manifest_payload_invalid');
    }
    if (publisher != null &&
        (publisher.trim().isEmpty ||
            publisher.length > 512 ||
            publisher.codeUnits.any((unit) => unit < 0x20 || unit == 0x7f))) {
      throw const UpdateManifestException('update_manifest_publisher_invalid');
    }

    final androidUrl = _optionalString(json, 'android_download_url');
    final androidSize = _optionalInt(json, 'android_file_size');
    final androidDigest = _optionalString(json, 'android_sha256');
    if (androidUrl != null || androidSize != null || androidDigest != null) {
      if (androidUrl == null ||
          androidSize == null ||
          androidDigest == null ||
          androidSize <= 0) {
        throw const UpdateManifestException('update_manifest_payload_invalid');
      }
      final androidVersion = _requiredString(json, 'android_version');
      final androidBuild = _requiredInt(json, 'android_build_number');
      _validateAndroidUri(
        androidUrl,
        androidVersion,
        androidBuild,
        releaseOrigin,
      );
      if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(androidDigest)) {
        throw const UpdateManifestException('update_manifest_sha256_invalid');
      }
    }

    if (!hasWindowsArtifact && androidUrl == null) {
      throw const UpdateManifestException('update_manifest_payload_invalid');
    }

    return UpdateInfo._(
      version: version,
      buildNumber: buildNumber,
      downloadUrl: downloadUrl,
      releaseNotes: _optionalString(json, 'release_notes'),
      releaseDate: _optionalDate(json, 'release_date'),
      minVersion: _optionalString(json, 'min_version'),
      fileSize: fileSize,
      androidVersion: _optionalString(json, 'android_version'),
      androidBuildNumber: _optionalInt(json, 'android_build_number'),
      androidMinVersion: _optionalString(json, 'android_min_version'),
      androidDownloadUrl: androidUrl,
      androidFileSize: androidSize,
      androidSha256: androidDigest,
      windowsUpdateEnabled: enabled,
      installerSha256: digest,
      authenticodePublisher: publisher,
      verifiedWindowsArtifact: hasWindowsArtifact,
    );
  }

  /// Returns human-readable file size.
  String get fileSizeFormatted {
    if (fileSize == null) return '';
    if (fileSize! < 1024) return '$fileSize B';
    if (fileSize! < 1024 * 1024) {
      return '${(fileSize! / 1024).toStringAsFixed(1)} KB';
    }
    return '${(fileSize! / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
}

void _validateInstallerUri(
  String value,
  String version,
  int buildNumber,
  String? releaseOrigin,
) {
  final origin = releaseOrigin ?? BackendBuildProfile.selected.releaseOrigin;
  final legacy = '$origin/v$version/UnboundChat-Setup.exe';
  final direct =
      '$origin/v$version/windows/'
      'UnboundChat-$version+$buildNumber-direct-Setup.exe';
  if (value != legacy && value != direct) {
    throw const UpdateManifestException('update_download_origin_invalid');
  }
}

void _validateAndroidUri(
  String value,
  String version,
  int buildNumber,
  String? releaseOrigin,
) {
  final origin = releaseOrigin ?? BackendBuildProfile.selected.releaseOrigin;
  final expected =
      '$origin/v$version/android/'
      'UnboundChat-$version+$buildNumber-direct.apk';
  if (value != expected) {
    throw const UpdateManifestException('update_download_origin_invalid');
  }
}

String _requiredString(Map<String, dynamic> json, String key) {
  final value = json[key];
  if (value is! String || value.isEmpty) {
    throw UpdateManifestException('update_manifest_field_invalid:$key');
  }
  return value;
}

String? _optionalString(Map<String, dynamic> json, String key) {
  final value = json[key];
  if (value == null) return null;
  if (value is! String) {
    throw UpdateManifestException('update_manifest_field_invalid:$key');
  }
  return value;
}

int _requiredInt(Map<String, dynamic> json, String key) {
  final value = json[key];
  if (value is! int) {
    throw UpdateManifestException('update_manifest_field_invalid:$key');
  }
  return value;
}

int? _optionalInt(Map<String, dynamic> json, String key) {
  final value = json[key];
  if (value == null) return null;
  if (value is! int) {
    throw UpdateManifestException('update_manifest_field_invalid:$key');
  }
  return value;
}

DateTime? _optionalDate(Map<String, dynamic> json, String key) {
  final value = _optionalString(json, key);
  if (value == null) return null;
  final parsed = DateTime.tryParse(value);
  if (parsed == null) {
    throw UpdateManifestException('update_manifest_field_invalid:$key');
  }
  return parsed;
}

/// Action offered by Play after checking this installation.
enum PlayUpdateAction {
  /// Download through Play while the app stays usable.
  flexible,

  /// Use Play's foreground installation flow.
  immediate,

  /// Install an already downloaded flexible update.
  restart,
}

/// Represents the result of checking for updates.
class UpdateCheckResult {
  /// Native action offered by Play; null preserves the existing manifest UI.
  final PlayUpdateAction? playAction;

  /// Last device work observed in the same Play lookup.
  final StoreUpdateOperation? playOperation;

  /// A Play read could not establish status while legacy metadata was shown.
  final bool playStatusUnknown;

  /// Public release identity used by Skip; Play offers use their build code.
  final String? skipIdentity;
  final bool updateAvailable;
  final bool isForced;
  final UpdateInfo? updateInfo;
  final String currentVersion;
  final int currentBuildNumber;

  /// Available store code or platform manifest build; null when unknown.
  final int? latestBuildCode;

  /// Build-code distance, retaining zero and negative values for callers.
  int? get behindCount =>
      latestBuildCode == null ? null : latestBuildCode! - currentBuildNumber;

  final String? error;

  const UpdateCheckResult({
    this.playAction,
    this.playOperation,
    this.playStatusUnknown = false,
    this.skipIdentity,
    this.latestBuildCode,
    required this.updateAvailable,
    this.isForced = false,
    this.updateInfo,
    required this.currentVersion,
    required this.currentBuildNumber,
    this.error,
  });

  factory UpdateCheckResult.noUpdate({
    required String currentVersion,
    required int currentBuildNumber,
  }) {
    return UpdateCheckResult(
      updateAvailable: false,
      currentVersion: currentVersion,
      currentBuildNumber: currentBuildNumber,
    );
  }

  factory UpdateCheckResult.available({
    required UpdateInfo updateInfo,
    required String currentVersion,
    required int currentBuildNumber,
    bool isForced = false,
    PlayUpdateAction? playAction,
    StoreUpdateOperation? playOperation,
    bool playStatusUnknown = false,
    String? skipIdentity,
    int? latestBuildCode,
  }) {
    return UpdateCheckResult(
      playAction: playAction,
      playOperation: playOperation,
      playStatusUnknown: playStatusUnknown,
      skipIdentity: skipIdentity,
      latestBuildCode: latestBuildCode,
      updateAvailable: true,
      isForced: isForced,
      updateInfo: updateInfo,
      currentVersion: currentVersion,
      currentBuildNumber: currentBuildNumber,
    );
  }

  factory UpdateCheckResult.error({
    required String error,
    required String currentVersion,
    required int currentBuildNumber,
  }) {
    return UpdateCheckResult(
      updateAvailable: false,
      currentVersion: currentVersion,
      currentBuildNumber: currentBuildNumber,
      error: error,
    );
  }
}
