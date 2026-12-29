// SPDX-License-Identifier: MIT
import 'backend_build_profile.dart';

/// Compile-time name for the selected Hermes environment.
const hermesEnvironmentDefineName =
    BackendBuildProfileDefines.hermesEnvironment;

/// Compile-time name for the fixed Hermes relay origin.
const hermesRelayUrlDefineName = BackendBuildProfileDefines.hermesRelayOrigin;

/// Relay endpoints belong to the selected build, never to a source pin.
String get hermesStagingRelayOrigin =>
    BackendBuildProfile.selected.isInternalStaging
    ? BackendBuildProfile.selected.hermesRelayOrigin ?? ''
    : '';
String get hermesProductionRelayOrigin =>
    !BackendBuildProfile.selected.isInternalStaging
    ? BackendBuildProfile.selected.hermesRelayOrigin ?? ''
    : '';
String get hermesRelayFallbackHost =>
    BackendBuildProfile.selected.hermesRelayFallbackHost;
int get hermesRelayFallbackPort =>
    BackendBuildProfile.selected.hermesRelayFallbackPort;

/// A fallback may only route the exact configured origin and keeps its TLS name.
String? hermesRelayFallbackForOrigin(Uri origin) {
  final profile = BackendBuildProfile.selected;
  if (origin.scheme != 'https' ||
      origin.port != 443 ||
      origin.origin != profile.hermesRelayOrigin ||
      profile.hermesRelayFallbackHost.isEmpty) {
    return null;
  }
  return profile.hermesRelayFallbackHost;
}

/// A fixed Hermes environment selected by the build wrapper.
enum HermesBuildEnvironment {
  off('off'),
  staging('staging'),
  production('production');

  const HermesBuildEnvironment(this.value);

  final String value;

  /// Parses only the exact public CLI and `--dart-define` spelling.
  static HermesBuildEnvironment? tryParse(String value) {
    for (final environment in values) {
      if (environment.value == value) return environment;
    }
    return null;
  }
}

/// The audience and release guarantees of one build artifact.
enum HermesArtifactClass {
  development('development'),
  internal('internal'),
  store('store');

  const HermesArtifactClass(this.value);

  final String value;

  /// Parses only the exact public CLI spelling.
  static HermesArtifactClass? tryParse(String value) {
    for (final artifact in values) {
      if (artifact.value == value) return artifact;
    }
    return null;
  }
}

/// A safe, non-secret reason why a build selection was rejected.
enum HermesBuildSettingsFailure {
  environmentNotAllowed,
  productionUnconfigured,
  invalidPinnedOrigin,
  profileRequired,
  profileMismatch,
}

/// A build policy error whose message never includes caller input.
final class HermesBuildSettingsException implements Exception {
  const HermesBuildSettingsException(this.failure);

  final HermesBuildSettingsFailure failure;

  String get safeMessage => switch (failure) {
    HermesBuildSettingsFailure.environmentNotAllowed =>
      'That Hermes environment is not allowed for this artifact.',
    HermesBuildSettingsFailure.productionUnconfigured =>
      'The Hermes production environment is not configured.',
    HermesBuildSettingsFailure.invalidPinnedOrigin =>
      'The pinned Hermes relay origin is invalid.',
    HermesBuildSettingsFailure.profileRequired =>
      'Staging requires one complete Android backend profile file.',
    HermesBuildSettingsFailure.profileMismatch =>
      'The Android backend profile does not match Hermes staging.',
  };

  @override
  String toString() => safeMessage;
}

/// One fully checked set of Hermes build settings.
final class HermesBuildSettings {
  const HermesBuildSettings._({
    required this.environment,
    required this.backendProfile,
    required this.artifact,
    required this.relayOrigin,
    required this.flutterFlavor,
    required this.definesFilePath,
    required this.guestAdmission,
  });

  /// Resolves one artifact without accepting a caller-supplied relay URL.
  factory HermesBuildSettings.resolve({
    required HermesBuildEnvironment environment,
    required HermesArtifactClass artifact,
    BackendBuildProfile? backendProfile,
    String? definesFilePath,
    bool guestAdmission = false,
  }) {
    if (!isHermesEnvironmentAllowedForArtifact(
      environment: environment,
      artifact: artifact,
    )) {
      throw const HermesBuildSettingsException(
        HermesBuildSettingsFailure.environmentNotAllowed,
      );
    }

    final profile = backendProfile ?? BackendBuildProfile.selected;
    final path =
        definesFilePath ??
        (environment == HermesBuildEnvironment.staging
            ? 'config/staging.json'
            : 'config/production.json');
    final relayOrigin = environment == HermesBuildEnvironment.off
        ? null
        : profile.hermesRelayOrigin;
    if (environment != HermesBuildEnvironment.off &&
        (!profile.isConfigured || relayOrigin == null)) {
      throw const HermesBuildSettingsException(
        HermesBuildSettingsFailure.productionUnconfigured,
      );
    }
    if (relayOrigin != null && !_isExactHttpsOrigin(relayOrigin)) {
      throw const HermesBuildSettingsException(
        HermesBuildSettingsFailure.invalidPinnedOrigin,
      );
    }
    if (environment != HermesBuildEnvironment.off &&
            profile.hermesEnvironment != environment.value ||
        environment == HermesBuildEnvironment.staging &&
            !profile.isInternalStaging ||
        environment != HermesBuildEnvironment.staging &&
            profile.isInternalStaging) {
      throw const HermesBuildSettingsException(
        HermesBuildSettingsFailure.profileMismatch,
      );
    }

    return HermesBuildSettings._(
      environment: environment,
      backendProfile: profile,
      artifact: artifact,
      relayOrigin: relayOrigin,
      flutterFlavor: environment == HermesBuildEnvironment.staging
          ? BackendBuildProfile.internalStagingFlutterFlavor
          : BackendBuildProfile.publicFlutterFlavor,
      definesFilePath: path,
      guestAdmission: guestAdmission,
    );
  }

  /// Explicit build opt-in; never inherited from a profile file.
  final bool guestAdmission;

  final BackendBuildProfile backendProfile;
  final HermesBuildEnvironment environment;
  final HermesArtifactClass artifact;

  /// The exact pinned relay origin, or null when Hermes is off.
  final String? relayOrigin;

  /// The native flavor paired with this backend selection.
  final String flutterFlavor;

  /// The complete operator profile path; its values are never printed.
  final String? definesFilePath;

  /// Safe arguments for wrappers to pass directly to Flutter, one per line.
  List<String> get dartDefineArguments => List.unmodifiable([
    '--dart-define-from-file=$definesFilePath',
    if (guestAdmission) '--dart-define=UNBOUND_GUEST_ADMISSION=true',
    if (environment == HermesBuildEnvironment.off)
      '--dart-define=UNBOUND_DISABLE_HERMES=true',
  ]);

  /// Flutter arguments that bind native flavor and Dart service settings.
  List<String> get flutterArguments =>
      List.unmodifiable(['--flavor', flutterFlavor, ...dartDefineArguments]);
}

/// Whether an environment can ever be used for an artifact class.
///
/// Production still fails resolution while its pinned origin is unset.
bool isHermesEnvironmentAllowedForArtifact({
  required HermesBuildEnvironment environment,
  required HermesArtifactClass artifact,
}) => switch ((environment, artifact)) {
  (HermesBuildEnvironment.off, _) => true,
  (HermesBuildEnvironment.staging, HermesArtifactClass.development) => true,
  (HermesBuildEnvironment.staging, HermesArtifactClass.internal) => true,
  (HermesBuildEnvironment.production, HermesArtifactClass.development) => true,
  (HermesBuildEnvironment.production, HermesArtifactClass.store) => true,
  _ => false,
};

bool _isExactHttpsOrigin(String value) {
  if (value.isEmpty || value.trim() != value) return false;
  final uri = Uri.tryParse(value);
  return uri != null &&
      uri.scheme == 'https' &&
      uri.host.isNotEmpty &&
      uri.userInfo.isEmpty &&
      !uri.hasQuery &&
      !uri.hasFragment &&
      uri.path.isEmpty &&
      uri.toString() == value;
}

/// Extracts the one supported Guest opt-in, leaving platform flags untouched.
({bool enabled, List<String> arguments}) guestAdmissionBuildArguments(
  List<String> arguments,
) {
  bool? enabled;
  final remaining = <String>[];
  for (final argument in arguments) {
    if (!argument.startsWith('--guest-admission=')) {
      remaining.add(argument);
      continue;
    }
    final value = argument.substring('--guest-admission='.length);
    if (enabled != null || !const ['true', 'false'].contains(value)) {
      throw const FormatException('Use one --guest-admission=true|false.');
    }
    enabled = value == 'true';
  }
  return (enabled: enabled ?? false, arguments: remaining);
}
