// SPDX-License-Identifier: MIT
// `DriftRemoteException` is only exported from this library, and identifying
// it is the whole point of [SyncLog.unwrapCause]: a release build renames the
// class, so there is no name to match on at runtime. Matching the type is the
// only reliable option.
// ignore: experimental_member_use
import 'package:drift/remote.dart';

import '../../core/utils/log_ref.dart';

/// Privacy-safe helpers for sync diagnostics.
///
/// Sync logs need stable correlation across push/pull phases, but raw sync IDs,
/// user IDs, file names, paths, and encrypted-row identifiers are not necessary
/// for debugging. Hash remote identifiers before logging them.
class SyncLog {
  SyncLog._();

  // Keep this salt unchanged: changing it would invalidate correlation against
  // every support report already on file.
  static const String _refSalt = 'unboundchat-sync-log:';

  static String newRunId() {
    return DateTime.now().microsecondsSinceEpoch.toRadixString(36);
  }

  static LogRef runRef(String? runId) => LogRef.syncRun(runId);

  static String prefix(String? runId) {
    return runId == null || runId.isEmpty ? 'Sync' : 'Sync[$runId]';
  }

  static String message(String? runId, String text) {
    return '${prefix(runId)}: $text';
  }

  static String ref(Object? value) {
    if (value == null) return 'none';
    final raw = value.toString();
    if (raw.isEmpty) return 'empty';
    return logRefDigest(raw, salt: _refSalt);
  }

  static String syncRef(Object? syncId) => 'syncRef=${ref(syncId)}';

  static String parentRef(Object? syncId) => 'parentRef=${ref(syncId)}';

  static String entity(String entityType, int entityId, {Object? syncId}) {
    final parts = <String>['$entityType#$entityId'];
    if (syncId != null) parts.add(syncRef(syncId));
    return parts.join(' ');
  }

  static String remoteEntity(String entityType, Object? syncId) {
    return '$entityType ${syncRef(syncId)}';
  }

  static String boolFlag(String name, bool value) {
    return '$name=${value ? 'yes' : 'no'}';
  }

  /// Unwraps a database failure to the cause worth reporting.
  ///
  /// The local database runs on a background isolate
  /// (`NativeDatabase.createInBackground`), so every error thrown inside a
  /// transaction reaches the caller wrapped in [DriftRemoteException]. That
  /// wrapper is what a release build obfuscates into an opaque two-letter
  /// symbol, and it describes only the transport: its `toString()` is just the
  /// remote cause. Unwrap it so the reported type, result code and message
  /// describe the statement that actually failed.
  static Object unwrapCause(Object error) {
    var current = error;
    // Bounded: drift wraps once, but a malformed cause chain must not spin.
    for (var depth = 0; depth < 4; depth++) {
      if (current is! DriftRemoteException) break;
      current = current.remoteCause;
    }
    return current;
  }

  static String errorSummary(Object error) {
    final cause = unwrapCause(error);
    final raw = cause.toString().toLowerCase();
    final parts = <String>['type=${cause.runtimeType}'];
    if (!identical(cause, error)) {
      // The wrapper is worth naming: it tells a reader the failure happened
      // inside a database transaction rather than against the server.
      parts.add('wrapped=drift_remote');
    }

    final pgCode = RegExp(r'\b[0-9]{5}\b').firstMatch(raw)?.group(0);
    if (pgCode != null) {
      parts.add('pg=$pgCode');
    }

    // SQLite extended result codes are four digits or fewer, so the Postgres
    // pattern above never sees them. They are the most precise privacy-safe
    // signal a local failure carries: 2067 is a unique-constraint violation,
    // 787 a foreign-key one.
    final sqliteCode = RegExp(
      r'sqliteexception\((\d+)\)',
    ).firstMatch(raw)?.group(1);
    if (sqliteCode != null) {
      parts.add('sqlite=$sqliteCode');
    }

    final httpStatus = RegExp(
      r'(?:http[_ ]?status|statuscode|status)[=: ]+([1-5][0-9]{2})\b',
    ).firstMatch(raw)?.group(1);
    if (httpStatus != null) {
      parts.add('http=$httpStatus');
    }

    if (_looksNetworkError(raw)) {
      parts.add('category=network');
    } else if (raw.contains('decrypt') ||
        raw.contains('secretboxauthentication')) {
      parts.add('category=decrypt');
    } else if (raw.contains('permission') ||
        raw.contains('row-level security') ||
        raw.contains('insufficient_privilege')) {
      parts.add('category=permission');
    } else if (raw.contains('constraint')) {
      // Split out of `schema`: a local uniqueness or foreign-key violation is
      // a data-state problem on this device, whereas `schema` reads as a
      // server contract mismatch. Collapsing them sent the 1.5.71 sync
      // investigation to the wrong side of the network.
      parts.add('category=constraint');
    } else if (raw.contains('no such column') ||
        raw.contains('no such table') ||
        raw.contains('has no column')) {
      parts.add('category=missing_column');
    } else if (raw.contains('schema') ||
        raw.contains('column') ||
        raw.contains('relation') ||
        raw.contains('does not exist')) {
      parts.add('category=schema');
    } else if (raw.contains('timeout')) {
      parts.add('category=timeout');
    }

    return parts.join(' ');
  }

  /// Whether [error] is a transient connectivity failure (offline, DNS
  /// lookup failure, connection reset). Callers downgrade these below ERROR:
  /// they are expected while offline, self-heal on reconnect, and should not
  /// spam stack traces into the log (or the analytics remote sink).
  static bool isNetworkError(Object error) =>
      _looksNetworkError(error.toString().toLowerCase());

  static bool _looksNetworkError(String raw) {
    return raw.contains('socketexception') ||
        raw.contains('failed host lookup') ||
        raw.contains('connection refused') ||
        raw.contains('connection timed out') ||
        raw.contains('network is unreachable') ||
        raw.contains('no address associated') ||
        raw.contains('connection reset') ||
        raw.contains('clientexception');
  }
}
