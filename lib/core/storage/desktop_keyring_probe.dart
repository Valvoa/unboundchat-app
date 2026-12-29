// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../../services/logging/app_logger.dart';
import '../../services/logging/failure_diagnosis.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_fields.dart';
import '../async/bounded.dart';
import '../config/interaction_budgets.dart';
import '../errors/exceptions.dart';
import 'shared_secure_storage.dart';

/// What the startup keyring probe learned about the desktop Secret Service.
///
/// Every value except [available] keeps startup on the recovery screen.
/// Only the plugin's typed error codes are read, never its message.
enum DesktopKeyringProbeOutcome {
  available,
  timedOut,
  serviceUnavailable,
  locked,
  backendFailed,
  pluginMissing,
  platformChannelError,
  unexpected,
}

/// What the startup keyring probe returned, and what its read did afterwards.
final class DesktopKeyringProbeResult {
  DesktopKeyringProbeResult(this.outcome, {Future<bool>? lateAvailable})
    : lateAvailable = lateAvailable ?? Future<bool>.value(false);

  /// The stand-in for platforms that have no desktop keyring to probe.
  DesktopKeyringProbeResult.available()
    : this(DesktopKeyringProbeOutcome.available);

  final DesktopKeyringProbeOutcome outcome;

  /// Completes true when a read that outlived its budget succeeds after all,
  /// for example once the person answers the desktop's unlock prompt.
  ///
  /// It is false for a late failure and for every [outcome] other than
  /// [DesktopKeyringProbeOutcome.timedOut], and stays pending while the read
  /// itself never returns.
  final Future<bool> lateAvailable;
}

/// Read-only Linux startup probe of the desktop keyring.
///
/// It never creates a key or an insecure fallback. Callers run it on Linux
/// only. A failure logs exactly one `storage.keyring_probe.*` event; a
/// healthy read is already logged as `storage.secure_storage_read.ok`.
///
/// A locked collection whose unlock call itself errors reaches Dart as
/// `StorageError` or as a time-out: the native adapter has no code of its own
/// for it, so it is reported as [DesktopKeyringProbeOutcome.backendFailed]
/// or [DesktopKeyringProbeOutcome.timedOut].
///
/// The time-out bounds only how long startup waits: the read keeps running,
/// because the desktop's unlock prompt may still be open. Its late end is
/// [DesktopKeyringProbeResult.lateAvailable]; a late success logs
/// `storage.keyring_probe_late_available.ok`, a late failure nothing more.
///
/// [environment] and [pathExists] are test seams for the session-bus hint;
/// they default to the process environment and the file system.
Future<DesktopKeyringProbeResult> probeDesktopKeyring({
  FlutterSecureStorage storage = SharedSecureStorage.standard,
  Duration within = InteractionBudgets.storage,
  Map<String, String>? environment,
  bool Function(String path)? pathExists,
}) async {
  DesktopKeyringProbeOutcome? failure;
  final sinceStart = Stopwatch()..start();
  final read = Future<String?>.sync(
    () => storage.read(key: 'unboundchat_keyring_availability_probe'),
  );
  try {
    await bounded(
      read,
      within: within,
      onTimeout: LogEvents.storageKeyringProbeTimedOut,
      // The probe's own event is the single terminal report for this step.
      reportError: (error, elapsed) {
        final outcome = _classify(error);
        failure = outcome;
        _reportProbeFailure(
          outcome,
          error,
          elapsed,
          sessionBus: _sessionBus(
            environment ?? Platform.environment,
            pathExists ?? _pathExists,
          ),
        );
      },
    );
    return DesktopKeyringProbeResult.available();
    // log-hygiene: ignore reportError above logs storage.keyring_probe.*.
  } on Object {
    // The gate stays closed for every failure.
    final outcome = failure ?? DesktopKeyringProbeOutcome.unexpected;
    if (outcome != DesktopKeyringProbeOutcome.timedOut) {
      return DesktopKeyringProbeResult(outcome);
    }
    return DesktopKeyringProbeResult(
      outcome,
      lateAvailable: _observeLateRead(read, sinceStart),
    );
  }
}

/// Follows a read that outlived the probe's budget to its real end.
Future<bool> _observeLateRead(
  Future<String?> read,
  Stopwatch sinceStart,
) async {
  try {
    await read;
    // log-hygiene: ignore storage.keyring_probe.timed_out reported this read.
  } on Object {
    // The gate stays closed, as the time-out already reported.
    return false;
  }
  AppLogger.instance.event(
    LogEvents.storageKeyringProbeLateAvailable,
    fields: {'elapsedMs': LogValue.elapsed(sinceStart.elapsed)},
    releaseVisible: true,
  );
  return true;
}

/// The startup receipt for a start that shows the recovery screen. That start
/// reaches `performance.startup.observed` only when the keyring opens late.
void observeStartupBlockedBySecureStorage(
  DesktopKeyringProbeOutcome outcome, {
  required Map<String, Duration> loggerSteps,
  required Duration total,
}) {
  assert(outcome != DesktopKeyringProbeOutcome.available);
  final keyring = loggerSteps['keyring'];
  AppLogger.instance.event(
    LogEvents.performanceStartupBlocked,
    fields: {
      'blocker': LogValue.token('secure_storage'),
      'reason': LogValue.token(_reason(outcome)),
      'platform': LogValue.token(Platform.operatingSystem),
      if (keyring != null)
        'keyringBucket': LogValue.token(_durationBucket(keyring)),
      'totalBucket': LogValue.token(_durationBucket(total)),
    },
    releaseVisible: true,
  );
}

DesktopKeyringProbeOutcome _classify(Object error) {
  if (failureIsTimedOut(error)) return DesktopKeyringProbeOutcome.timedOut;
  return switch (error) {
    PlatformException(code: 'KeyringUnavailable') =>
      DesktopKeyringProbeOutcome.serviceUnavailable,
    PlatformException(code: 'KeyringLocked') =>
      DesktopKeyringProbeOutcome.locked,
    PlatformException(code: 'StorageError') =>
      DesktopKeyringProbeOutcome.backendFailed,
    PlatformException() => DesktopKeyringProbeOutcome.platformChannelError,
    MissingPluginException() => DesktopKeyringProbeOutcome.pluginMissing,
    _ => DesktopKeyringProbeOutcome.unexpected,
  };
}

void _reportProbeFailure(
  DesktopKeyringProbeOutcome outcome,
  Object error,
  Duration elapsed, {
  required String sessionBus,
}) {
  final timedOut = outcome == DesktopKeyringProbeOutcome.timedOut;
  // The error object stays out of the event: only typed tokens leave here.
  AppLogger.instance.event(
    switch (outcome) {
      DesktopKeyringProbeOutcome.timedOut =>
        LogEvents.storageKeyringProbeTimedOut,
      DesktopKeyringProbeOutcome.serviceUnavailable ||
      DesktopKeyringProbeOutcome.locked => LogEvents.storageKeyringProbeBlocked,
      _ => LogEvents.storageKeyringProbeFailed,
    },
    fields: {
      'reason': LogValue.token(_reason(outcome)),
      'phase': LogValue.token(switch (outcome) {
        DesktopKeyringProbeOutcome.timedOut => 'no_reply',
        DesktopKeyringProbeOutcome.pluginMissing => 'dispatch',
        DesktopKeyringProbeOutcome.unexpected ||
        DesktopKeyringProbeOutcome.available => 'unknown',
        _ => 'reply',
      }),
      'durationBucket': LogValue.token(_durationBucket(elapsed)),
      'platform': LogValue.token(Platform.operatingSystem),
      'sessionBus': LogValue.token(sessionBus),
      'errorCode': LogValue.errorCode(
        timedOut
            ? AppErrorCode.secureStorageReadTimedOut
            : AppErrorCode.secureStorageReadFailed,
      ),
      'errorRuntimeType': LogValue.errorType(error),
    },
    releaseVisible: true,
  );
}

/// The same reason vocabulary as the sync-auth platform failure mapping.
String _reason(DesktopKeyringProbeOutcome outcome) => switch (outcome) {
  DesktopKeyringProbeOutcome.available => 'available',
  DesktopKeyringProbeOutcome.timedOut => 'timed_out',
  DesktopKeyringProbeOutcome.serviceUnavailable => 'secret_service_unavailable',
  DesktopKeyringProbeOutcome.locked => 'keyring_locked',
  DesktopKeyringProbeOutcome.backendFailed => 'secure_storage_failed',
  DesktopKeyringProbeOutcome.pluginMissing => 'platform_plugin_missing',
  DesktopKeyringProbeOutcome.platformChannelError => 'platform_channel_error',
  DesktopKeyringProbeOutcome.unexpected => 'unexpected',
};

/// Presence only: the address and the runtime path never leave this function.
/// `none` is a hint, not proof that no bus exists.
String _sessionBus(
  Map<String, String> environment,
  bool Function(String path) pathExists,
) {
  if (environment['DBUS_SESSION_BUS_ADDRESS']?.isNotEmpty ?? false) {
    return 'address';
  }
  final runtimeDir = environment['XDG_RUNTIME_DIR'];
  if (runtimeDir == null || runtimeDir.isEmpty) return 'none';
  return pathExists('$runtimeDir/bus') ? 'runtime_socket' : 'none';
}

bool _pathExists(String path) =>
    FileSystemEntity.typeSync(path) != FileSystemEntityType.notFound;

String _durationBucket(Duration elapsed) {
  final ms = elapsed.inMilliseconds;
  if (ms < 1000) return 'lt_1s';
  if (ms < 2000) return 'lt_2s';
  if (ms < 4000) return 'lt_4s';
  if (ms < 8000) return 'lt_8s';
  return 'gte_8s';
}
