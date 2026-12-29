// SPDX-License-Identifier: MIT
import 'dart:io';
import 'package:unboundchat/core/config/backend_build_profile.dart';

import 'package:unboundchat/core/config/hermes_build_settings.dart';

const desktopConnectorClientIdKey = 'GOOGLE_CONNECTOR_DESKTOP_CLIENT_ID';

/// Validates public Desktop-app metadata without accepting arbitrary defines.
/// The caller remains responsible for verifying this client's Google provenance.
String? validateDesktopConnectorClientId(
  String? value, {
  bool requiredForRelease = false,
}) {
  if (value == null || value.isEmpty) {
    if (requiredForRelease) {
      throw const FormatException(
        'Windows/Linux releases require GOOGLE_CONNECTOR_DESKTOP_CLIENT_ID '
        'with the verified dedicated connector Desktop-app public client ID.',
      );
    }
    return null;
  }
  if (value.length > 256 ||
      RegExp(
            r'^[0-9]+-[a-z0-9]+\.apps\.googleusercontent\.com$',
          ).stringMatch(value) !=
          value) {
    throw const FormatException(
      'GOOGLE_CONNECTOR_DESKTOP_CLIENT_ID is malformed; provide only the '
      'dedicated Desktop-app public client ID.',
    );
  }
  return value;
}

const linuxBuildUsage =
    'Use dart run tool/build_linux.dart --debug or --release on Linux, '
    'with optional --hermes-environment=off|production.';

/// Validated mode and public Hermes profile for one Linux build.
class LinuxBuildSelection {
  const LinuxBuildSelection._(
    this.release,
    this.hermesSettings,
    this.safetyMode,
    this.desktopConnectorClientId,
    this.localPackages,
  );

  /// Rejects absent, contradictory, repeated or unsupported selections.
  factory LinuxBuildSelection.fromArguments(
    List<String> arguments, {
    String? desktopConnectorClientId,
    bool requireDesktopConnectorClientId = false,
    BackendBuildProfile Function()? profileLoader,
  }) {
    bool? release;
    var environment = HermesBuildEnvironment.off;
    var sawEnvironment = false;
    var safetyMode = 'store';
    var localPackages = false;
    for (final argument in arguments) {
      if (argument == '--debug' || argument == '--release') {
        if (release != null) throw const FormatException(linuxBuildUsage);
        release = argument == '--release';
      } else if (argument == '--local-packages' && !localPackages) {
        localPackages = true;
      } else if (argument.startsWith('--hermes-environment=')) {
        if (sawEnvironment) throw const FormatException(linuxBuildUsage);
        sawEnvironment = true;
        final parsed = HermesBuildEnvironment.tryParse(
          argument.substring('--hermes-environment='.length),
        );
        if (parsed == null || parsed == HermesBuildEnvironment.staging) {
          throw const FormatException(linuxBuildUsage);
        }
        environment = parsed;
      } else if (argument == '--safety-mode=direct' ||
          argument == '--safety-mode=store') {
        safetyMode = argument.substring('--safety-mode='.length);
      } else {
        throw const FormatException(linuxBuildUsage);
      }
    }
    if (localPackages && release != false) {
      throw const FormatException('--local-packages requires --debug.');
    }
    if (release == null) throw const FormatException(linuxBuildUsage);
    final checkedDesktopClientId = validateDesktopConnectorClientId(
      desktopConnectorClientId,
      requiredForRelease: release && requireDesktopConnectorClientId,
    );
    return LinuxBuildSelection._(
      release,
      HermesBuildSettings.resolve(
        backendProfile:
            profileLoader?.call() ??
            BackendBuildProfile.validateDefinesFile(
              File('config/production.json').readAsStringSync(),
              flutterAppFlavor: BackendBuildProfile.publicFlutterFlavor,
            ),
        environment: environment,
        artifact: release
            ? HermesArtifactClass.store
            : HermesArtifactClass.development,
      ),
      safetyMode,
      checkedDesktopClientId,
      localPackages,
    );
  }

  /// Whether obfuscation, symbols and mandatory Sentry upload are required.
  final bool release;

  /// Offline diagnostic RPM/AppImage trial; never a publishable release.
  final bool localPackages;

  /// Canonical public profile; Android flavor arguments must not be forwarded.
  final HermesBuildSettings hermesSettings;
  final String safetyMode;

  /// Dedicated public Desktop-app OAuth metadata, never a client secret.
  final String? desktopConnectorClientId;
}
