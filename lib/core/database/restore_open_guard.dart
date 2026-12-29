// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart' show kDebugMode;

import '../../services/logging/app_logger.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_fields.dart';
import '../../services/storage/secure_storage_service.dart';
import '../local_data/local_data_identity.dart';
import '../local_data/local_data_partition_controller.dart';
import 'database.dart';
import 'database_open_outcome.dart';

/// An account's database connection. It refuses to open while an interrupted
/// backup restore still owes a decision about that database. The person's own
/// data may then exist only as the rollback copy; opening the restored one
/// deletes that copy and changes the bytes recovery compares.
///
/// A refusal opens nothing, so closing stays harmless and the next query asks
/// again: the same connection works as soon as backup recovery has decided.
final class RestoreGuard extends LazyDatabase {
  RestoreGuard(this._identity, LazyDatabase connection)
    : super(connection.opener);

  final LocalDataIdentity _identity;
  bool _admitted = false;
  final _closed = Completer<void>();
  bool _refusalLogged = false;
  bool _waitLogged = false;

  @override
  Future<bool> ensureOpen(QueryExecutorUser user) async {
    if (!_admitted || _hold != null) {
      await _requireFinishedRestore();
      // Closing does not wait for this check, so nothing may open after it.
      if (_closed.isCompleted) {
        throw const LocalDataWorkAdmissionException(
          LocalDataWorkAdmissionReason.closed,
        );
      }
      _admitted = true;
    }
    return user is DatabaseOpenOutcome
        ? user.recordOpen(super.ensureOpen(user))
        : super.ensureOpen(user);
  }

  @override
  Future<void> close() {
    if (!_closed.isCompleted) _closed.complete();
    return super.close();
  }

  /// Accounts whose restore runs in this process and uses its own database.
  static final restoring = <LocalDataIdentity>{};

  static final _holds = <LocalDataIdentity, List<Completer<bool>>>{};
  static final Object _pass = Object();
  static final Object _inside = Object();

  /// Keeps an account's just installed database closed while [action] checks
  /// its file. SQLite refuses the first open's writes during such a check, and
  /// any write in between makes the file fail the next one.
  ///
  /// Queries wait, without a time limit: every way out of [action] lets them go
  /// on or refuses them, and closing their connection ends their wait at once.
  /// So [action] never waits for a query unless [pass] lets it through. One
  /// that forgot its pass is refused after [_ownStepLimit] and fails [action];
  /// it would otherwise wait for its own end. The limit cannot see a step that
  /// awaits somebody else's query, one started outside this [action]: never do.
  static Future<void> hold(
    LocalDataIdentity identity,
    Future<void> Function() action,
  ) async {
    final hold = Completer<bool>();
    final holds = _holds.putIfAbsent(identity, () => [])..add(hold);
    var passed = false;
    try {
      await runZoned(action, zoneValues: {_inside: hold});
      passed = true;
    } finally {
      holds.remove(hold);
      if (holds.isEmpty) _holds.remove(identity);
      hold.complete(passed);
    }
  }

  /// Lets one [query] of the restore itself through every hold. The pass ends
  /// with that query. Start no service in it: that one would pass meanwhile.
  static Future<T> pass<T>(Future<T> Function() query) async {
    final answered = Completer<void>();
    try {
      return await runZoned(query, zoneValues: {_pass: answered});
    } finally {
      answered.complete();
    }
  }

  static final Object _discard = Object();

  /// Runs the [close] after which a failed restore puts the previous database
  /// back over the one it installed. No other close ends with that file gone.
  static Future<void> discard(Future<void> Function() close) =>
      runZoned(close, zoneValues: {_discard: true});

  static bool get discards => Zone.current[_discard] == true;

  Completer<bool>? get _hold {
    final pass = Zone.current[_pass] as Completer<void>?;
    if (pass != null && !pass.isCompleted) return null;
    return _holds[_identity]?.first;
  }

  // A service that the restore started, but nobody awaits, also waits under this
  // limit. People get a long one: checking a big database may outlast seconds.
  static const _ownStepLimit = kDebugMode
      ? Duration(seconds: 10)
      : Duration(minutes: 2);

  Future<void> _waitForHolds() async {
    final inside = Zone.current[_inside] as Completer<bool>?;
    final forgotPass = Completer<void>();
    final limit = inside == null || inside.isCompleted
        ? null
        : Timer(_ownStepLimit, () {
            if (!inside.isCompleted) forgotPass.complete();
          });
    try {
      for (var hold = _hold; hold != null; hold = _hold) {
        if (!_waitLogged) {
          _waitLogged = true;
          _log('database_open_waiting');
        }
        await Future.any([hold.future, _closed.future, forgotPass.future]);
        if (_closed.isCompleted) return;
        if (forgotPass.isCompleted) {
          _log('database_open_without_pass');
          // Services know this refusal and may ask again after the restore.
          throw const LocalDataWorkAdmissionException(
            LocalDataWorkAdmissionReason.restoreUnfinished,
          );
        }
        if (await hold.future) continue;
        throw const LocalDataWorkAdmissionException(
          LocalDataWorkAdmissionReason.restoreUnfinished,
        );
      }
    } finally {
      limit?.cancel();
    }
  }

  static void _log(String phase) => AppLogger.instance.event(
    LogEvents.backupRestoreProgress,
    fields: {'phase': LogValue.token(phase)},
  );

  /// A journal in the key store means recovery is not done, even when the
  /// restore files are already gone. What it says is recovery's to judge.
  Future<void> _requireFinishedRestore() async {
    final file = await AppDatabase.getDatabaseFile(identity: _identity);
    if (restoring.contains(_identity) ||
        AppDatabase.hasInProcessInstalledRestore(file)) {
      return _waitForHolds();
    }
    if (_admitted) return;
    final journal = await SecureStorageService(
      localDataIdentity: _identity,
    ).readPendingBackupRestoreTransaction();
    if (journal == null) return;
    if (!_refusalLogged) {
      _refusalLogged = true;
      _log('database_open_refused');
    }
    throw const LocalDataWorkAdmissionException(
      LocalDataWorkAdmissionReason.restoreUnfinished,
    );
  }
}
