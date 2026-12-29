// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../../core/errors/exceptions.dart';
import '../logging/log_fields.dart';
import 'update_info.dart';

/// A downloaded installer bound to its verified signed manifest.
class VerifiedUpdateInstaller {
  const VerifiedUpdateInstaller({required this.path, required this.updateInfo});

  final String path;
  final UpdateInfo updateInfo;
}

/// An installer failed an integrity or publisher check.
class UpdateInstallerVerificationException
    with LoggableError
    implements Exception {
  const UpdateInstallerVerificationException(this.code);

  final String code;

  @override
  String get errorCode => switch (code) {
    'installer_manifest_unverified' =>
      AppErrorCode.updateInstallerManifestUnverified,
    'installer_updates_disabled' => AppErrorCode.updateInstallerUpdatesDisabled,
    'installer_file_missing' => AppErrorCode.updateInstallerFileMissing,
    'installer_size_mismatch' => AppErrorCode.updateInstallerSizeMismatch,
    'installer_sha256_mismatch' => AppErrorCode.updateInstallerSha256Mismatch,
    'installer_authenticode_invalid' =>
      AppErrorCode.updateInstallerAuthenticodeInvalid,
    'installer_publisher_mismatch' =>
      AppErrorCode.updateInstallerPublisherMismatch,
    'authenticode_platform_unsupported' =>
      AppErrorCode.updateInstallerAuthenticodePlatformUnsupported,
    'authenticode_check_failed' =>
      AppErrorCode.updateInstallerAuthenticodeCheckIncomplete,
    'authenticode_result_invalid' =>
      AppErrorCode.updateInstallerAuthenticodeResultUnreadable,
    'installer_download_origin_invalid' =>
      AppErrorCode.updateInstallerDownloadOriginInvalid,
    _ => AppErrorCode.updateInstallerVerificationUnclassified,
  };

  @override
  Map<String, LogValue> get fields => {
    'verificationCode': LogValue.token(code),
  };

  @override
  String toString() => code;
}

/// Verifies both the signed manifest digest and Windows Authenticode identity.
abstract interface class InstallerAuthenticityVerifier {
  Future<void> verify(VerifiedUpdateInstaller installer);
}

/// Parsed signature state used to compare a downloaded installer's publisher
/// identity with the publisher authorized by its signed manifest.
class AuthenticodeIdentity {
  const AuthenticodeIdentity({required this.isValid, required this.publisher});

  final bool isValid;
  final String? publisher;
}

typedef AuthenticodeIdentityReader =
    Future<AuthenticodeIdentity> Function(String installerPath);

/// Accepts a Windows installer only when its authorized size, SHA-256 digest,
/// valid Authenticode signature, and publisher identity all match.
class WindowsInstallerAuthenticityVerifier
    implements InstallerAuthenticityVerifier {
  WindowsInstallerAuthenticityVerifier({
    AuthenticodeIdentityReader? identityReader,
  }) : _identityReader = identityReader ?? _readAuthenticodeIdentity;

  final AuthenticodeIdentityReader _identityReader;

  @override
  Future<void> verify(VerifiedUpdateInstaller installer) async {
    final updateInfo = installer.updateInfo;
    if (!updateInfo.hasVerifiedWindowsArtifact) {
      throw const UpdateInstallerVerificationException(
        'installer_manifest_unverified',
      );
    }
    if (!updateInfo.canInstallWindowsUpdate) {
      throw const UpdateInstallerVerificationException(
        'installer_updates_disabled',
      );
    }

    final file = File(installer.path);
    if (!await file.exists()) {
      throw const UpdateInstallerVerificationException(
        'installer_file_missing',
      );
    }
    if (await file.length() != updateInfo.fileSize) {
      throw const UpdateInstallerVerificationException(
        'installer_size_mismatch',
      );
    }

    final actualDigest = await sha256.bind(file.openRead()).first;
    if (actualDigest.toString() != updateInfo.installerSha256) {
      throw const UpdateInstallerVerificationException(
        'installer_sha256_mismatch',
      );
    }

    final identity = await _identityReader(installer.path);
    if (!identity.isValid) {
      throw const UpdateInstallerVerificationException(
        'installer_authenticode_invalid',
      );
    }
    if (identity.publisher != updateInfo.authenticodePublisher) {
      throw const UpdateInstallerVerificationException(
        'installer_publisher_mismatch',
      );
    }
  }

  static Future<AuthenticodeIdentity> _readAuthenticodeIdentity(
    String installerPath,
  ) async {
    if (!Platform.isWindows) {
      throw const UpdateInstallerVerificationException(
        'authenticode_platform_unsupported',
      );
    }

    const command = r'''
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
$signature = Get-AuthenticodeSignature -LiteralPath $env:UNBOUNDCHAT_INSTALLER_PATH
$result = [ordered]@{
  status = $signature.Status.ToString()
  publisher = if ($null -eq $signature.SignerCertificate) {
    $null
  } else {
    $signature.SignerCertificate.Subject
  }
}
[Console]::Out.Write(($result | ConvertTo-Json -Compress))
''';
    final result = await Process.run(
      'powershell.exe',
      const [
        '-NoLogo',
        '-NoProfile',
        '-NonInteractive',
        '-ExecutionPolicy',
        'Bypass',
        '-Command',
        command,
      ],
      environment: {
        ...Platform.environment,
        'UNBOUNDCHAT_INSTALLER_PATH': installerPath,
      },
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    );
    if (result.exitCode != 0 || result.stdout is! String) {
      throw const UpdateInstallerVerificationException(
        'authenticode_check_failed',
      );
    }

    final Object? decoded;
    try {
      decoded = jsonDecode(result.stdout as String);
    } on FormatException {
      throw const UpdateInstallerVerificationException(
        'authenticode_result_invalid',
      );
    }
    if (decoded is! Map) {
      throw const UpdateInstallerVerificationException(
        'authenticode_result_invalid',
      );
    }
    final resultMap = Map<String, dynamic>.from(decoded);
    final status = resultMap['status'];
    final publisher = resultMap['publisher'];
    if (status is! String || (publisher != null && publisher is! String)) {
      throw const UpdateInstallerVerificationException(
        'authenticode_result_invalid',
      );
    }
    return AuthenticodeIdentity(
      isValid: status == 'Valid',
      publisher: publisher as String?,
    );
  }
}
