// SPDX-License-Identifier: MIT
import '../../core/config/backend_build_profile.dart';

/// Optional crash reporting configured by the selected deployment profile.
/// Set UNBOUND_SENTRY_DSN and UNBOUND_SENTRY_ENABLED together in that file.
class SentryConfig {
  static String get dsn => BackendBuildProfile.selected.sentryDsn;

  /// Check if Sentry is configured
  static bool get isConfigured =>
      BackendBuildProfile.selected.sentryEnabled &&
      dsn.isNotEmpty &&
      !dsn.contains('YOUR_SENTRY_DSN');

  /// Sample rate for error events (1.0 = 100%)
  static const double sampleRate = 1.0;

  /// Environment tag
  static const String environment = 'production';

  /// Compile-time escape hatch for release-build verification on emulators.
  ///
  /// Sentry normally skips initialization on non-physical devices so Play
  /// pre-launch test farms don't pollute crash data. That also makes it
  /// impossible to verify the event pipeline end-to-end from an emulator
  /// before a staged rollout. Verification builds pass
  /// `--dart-define=SENTRY_ALLOW_EMULATOR=true`; store builds never set it,
  /// so the constant is false and the emulator skip is unchanged.
  static const bool allowEmulatorSessions = bool.fromEnvironment(
    'SENTRY_ALLOW_EMULATOR',
  );
}
