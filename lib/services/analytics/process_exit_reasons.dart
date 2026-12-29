// SPDX-License-Identifier: MIT
import 'package:flutter/services.dart';

/// Android process identity; equality survives engine and Activity recreation.
///
/// The boot counter keeps a reused PID/start time distinct after a reboot.
/// This value is private marker metadata and must never be logged.
final class ProcessFingerprint {
  const ProcessFingerprint({
    required this.pid,
    required this.startElapsedRealtimeMs,
    required this.bootCount,
  });

  final int pid;
  final int startElapsedRealtimeMs;
  final int bootCount;

  /// Accept only a full numeric identity; unusable marker fields return null.
  static ProcessFingerprint? fromMap(Object? raw) {
    if (raw == null) return null;
    if (raw is Map) {
      final pid = raw['pid'];
      final start = raw['startElapsedRealtimeMs'];
      final boot = raw['bootCount'];
      if (pid is int &&
          pid > 0 &&
          start is int &&
          start >= 0 &&
          boot is int &&
          boot >= 0) {
        return ProcessFingerprint(
          pid: pid,
          startElapsedRealtimeMs: start,
          bootCount: boot,
        );
      }
    }
    return null;
  }

  Map<String, int> toMap() => {
    'pid': pid,
    'startElapsedRealtimeMs': startElapsedRealtimeMs,
    'bootCount': bootCount,
  };

  @override
  bool operator ==(Object other) =>
      other is ProcessFingerprint &&
      pid == other.pid &&
      startElapsedRealtimeMs == other.startElapsedRealtimeMs &&
      bootCount == other.bootCount;

  @override
  int get hashCode => Object.hash(pid, startElapsedRealtimeMs, bootCount);
}

/// Optional capability; exit-reason-only sources keep their existing API.
abstract interface class ProcessFingerprintSource {
  /// Returns null on platforms that cannot identify the current process.
  Future<ProcessFingerprint?> currentProcessFingerprint();
}

/// One Android `ApplicationExitInfo` record, reduced to bounded diagnostics.
///
/// The platform `description` and trace streams are free text and are never
/// requested from the native side, so they cannot reach a log line.
final class ProcessExitRecord {
  const ProcessExitRecord({
    required this.reason,
    required this.importance,
    required this.status,
    required this.timestampMs,
    required this.pssKb,
    this.pid,
  });

  /// Token for the `ApplicationExitInfo.REASON_*` constant.
  final String reason;

  /// Token for the `RunningAppProcessInfo.IMPORTANCE_*` bucket at death.
  final String importance;

  /// Exit status or signal number.
  final int status;

  /// Wall-clock time of the death, epoch milliseconds.
  final int timestampMs;

  /// Last proportional set size in kilobytes; 0 when unknown.
  final int pssKb;

  /// OS process ID at death; absent on older native bridges.
  final int? pid;
}

/// Source of the process deaths the OS recorded since the last launch.
abstract interface class ProcessExitReasonSource {
  /// Records strictly newer than [sinceMs], newest first.
  ///
  /// Returns null when the platform cannot answer (Android below API 30).
  /// Throws when the query itself failed.
  Future<List<ProcessExitRecord>?> recentSince(int? sinceMs);
}

/// Reads `ActivityManager.getHistoricalProcessExitReasons` through
/// `MainActivity`'s process-exit channel.
final class MethodChannelProcessExitReasonSource
    implements ProcessExitReasonSource, ProcessFingerprintSource {
  const MethodChannelProcessExitReasonSource({
    MethodChannel channel = const MethodChannel(channelName),
  }) : _channel = channel;

  static const channelName = 'com.marko.unboundchat/process_exit_reasons';

  final MethodChannel _channel;

  @override
  Future<ProcessFingerprint?> currentProcessFingerprint() async {
    final raw = await _channel.invokeMethod<Object?>(
      'currentProcessFingerprint',
    );
    final fingerprint = ProcessFingerprint.fromMap(raw);
    if (raw != null && fingerprint == null) {
      throw const FormatException('Invalid process fingerprint reply');
    }
    return fingerprint;
  }

  @override
  Future<List<ProcessExitRecord>?> recentSince(int? sinceMs) async {
    final raw = await _channel.invokeMethod<Object?>('recentExitReasons', {
      'sinceMs': sinceMs ?? 0,
    });
    return parseProcessExitReasons(raw, sinceMs: sinceMs);
  }
}

/// Parses the native reply; only the allowlisted numeric fields are read.
List<ProcessExitRecord>? parseProcessExitReasons(Object? raw, {int? sinceMs}) {
  if (raw is! Map) {
    throw const FormatException('Invalid process exit reply');
  }
  if (raw['supported'] != true) return null;
  final records = raw['records'];
  if (records is! List) {
    throw const FormatException('Invalid process exit records');
  }
  final parsed = <ProcessExitRecord>[];
  for (final record in records) {
    if (record is! Map) continue;
    final reason = record['reason'];
    final importance = record['importance'];
    final status = record['status'];
    final timestampMs = record['timestampMs'];
    final pssKb = record['pssKb'];
    final pid = record['pid'];
    if (reason is! int || timestampMs is! int) continue;
    // The native side filters too; this keeps a record logged at most once
    // even if the stored watermark and the OS clock disagree.
    if (sinceMs != null && timestampMs <= sinceMs) continue;
    parsed.add(
      ProcessExitRecord(
        reason: processExitReasonToken(reason),
        importance: processImportanceToken(importance is int ? importance : -1),
        status: status is int ? status : 0,
        timestampMs: timestampMs,
        pssKb: pssKb is int && pssKb > 0 ? pssKb : 0,
        pid: pid is int && pid > 0 ? pid : null,
      ),
    );
  }
  parsed.sort((a, b) => b.timestampMs.compareTo(a.timestampMs));
  return parsed;
}

/// Maps `ApplicationExitInfo.REASON_*` values to their constant names.
String processExitReasonToken(int reason) => switch (reason) {
  0 => 'unknown',
  1 => 'exit_self',
  2 => 'signaled',
  3 => 'low_memory',
  4 => 'crash',
  5 => 'crash_native',
  6 => 'anr',
  7 => 'initialization_failure',
  8 => 'permission_change',
  9 => 'excessive_resource_usage',
  10 => 'user_requested',
  11 => 'user_stopped',
  12 => 'dependency_died',
  13 => 'other',
  14 => 'freezer',
  15 => 'package_state_change',
  16 => 'package_updated',
  _ => 'unrecognized',
};

/// Whether the OS recorded a crash or ANR, the evidence of a real failure.
bool isProcessExitCrash(String? reason) =>
    const {'crash', 'crash_native', 'anr'}.contains(reason);

/// Whether the process was stopped on request rather than failing.
///
/// A force stop (`am force-stop`, Settings, a swipe from Recents or the task
/// manager), a runtime permission revoke, a component state change and an
/// app update all end the process deliberately. OS-initiated kills such as
/// `low_memory`, `signaled` or `other`, and our own `exit_self`, are not
/// requests: in the foreground they can still mean a user-visible failure.
bool isRequestedProcessStop(String? reason) => const {
  'user_requested',
  'user_stopped',
  'permission_change',
  'package_state_change',
  'package_updated',
}.contains(reason);

/// Maps `RunningAppProcessInfo.IMPORTANCE_*` values to their constant names.
String processImportanceToken(int importance) => switch (importance) {
  100 => 'foreground',
  125 => 'foreground_service',
  130 || 230 => 'perceptible',
  150 || 325 => 'top_sleeping',
  200 => 'visible',
  300 => 'service',
  350 => 'cant_save_state',
  400 => 'cached',
  1000 => 'gone',
  _ => 'unrecognized',
};

/// Collapses a PSS reading into a coarse bucket so it cannot fingerprint.
String processPssBucket(int pssKb) {
  const mb = 1024;
  if (pssKb <= 0) return 'unknown';
  if (pssKb < 100 * mb) return 'lt_100mb';
  if (pssKb < 250 * mb) return 'lt_250mb';
  if (pssKb < 500 * mb) return 'lt_500mb';
  if (pssKb < 1024 * mb) return 'lt_1gb';
  return 'gte_1gb';
}
