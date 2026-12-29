// SPDX-License-Identifier: MIT
/// Compile-time configuration for verification-build crash probes.
///
/// Store builds never set `CRASH_PROBE`, so the const gate lets the compiler
/// tree-shake the probe UI. Verification builds use it to prove Sentry
/// symbolication on obfuscated builds.
class CrashProbeConfig {
  CrashProbeConfig._();

  static const bool isEnabled = bool.fromEnvironment(
    'CRASH_PROBE',
    defaultValue: false,
  );
}

/// Deliberate coded failure used by the verification-build crash probe.
class CrashProbeCodedException implements Exception {
  const CrashProbeCodedException();

  static const String message =
      'Crash probe: deliberate coded error (crash_probe.coded.triggered)';

  @override
  String toString() => message;
}
