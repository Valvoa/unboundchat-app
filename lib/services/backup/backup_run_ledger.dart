// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:shared_preferences/shared_preferences.dart';

import '../../core/local_data/local_data_identity.dart';
import '../../core/storage/owned_file_lock.dart';
import '../../core/utils/app_directories.dart';
import 'backup_models.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

part 'backup_run_lock.dart';

/// The state of one account, destination and scheduled window.
enum BackupRunState {
  scheduled,
  attempted,
  verified,
  deferred,
  failed,
  unknown,
}

/// Stable, displayable reasons. No exception text or key material is stored.
enum BackupRunReason {
  keyLocked,
  encryptionDisabled,
  entitlementInactive,
  networkUnavailable,
  destinationUnavailable,
  claimBusy,
  leaseExpired,
  alreadySatisfied,
  backupFailed,
  uploadOutcomeUnknown,
}

/// A stable calendar bucket shared by timer and foreground execution.
String backupRunWindow(ScheduledBackupSettings settings, DateTime now) {
  final date = DateTime.utc(now.year, now.month, now.day);
  return switch (settings.frequency) {
    BackupFrequency.daily => 'day_${date.toIso8601String().substring(0, 10)}',
    BackupFrequency.weekly =>
      'week_${date.difference(DateTime.utc(1970)).inDays ~/ 7}',
    BackupFrequency.monthly => 'month_${now.year}_${now.month}',
  };
}

/// The latest recorded state of one scheduled run (target and window), with
/// a typed reason when it was deferred or failed. Holds no key material.
final class BackupRunOutcome {
  const BackupRunOutcome({
    required this.target,
    required this.window,
    required this.state,
    required this.updatedAt,
    this.reason,
    this.leaseUntil,
    this.failureCount = 0,
    this.retryAt,
  });

  final BackupTarget target;
  final String window;
  final BackupRunState state;
  final BackupRunReason? reason;
  final DateTime updatedAt;
  final DateTime? leaseUntil;
  final int failureCount;
  final DateTime? retryAt;

  Map<String, Object?> toJson() => {
    'target': target.name,
    'window': window,
    'state': state.name,
    'reason': reason?.name,
    'updatedAt': updatedAt.toUtc().toIso8601String(),
    'leaseUntil': leaseUntil?.toUtc().toIso8601String(),
    'failureCount': failureCount,
    'retryAt': retryAt?.toUtc().toIso8601String(),
  };

  static BackupRunOutcome fromJson(String raw) {
    final map = jsonDecode(raw) as Map<String, dynamic>;
    final target = BackupTarget.values.byName(map['target'] as String);
    final state = BackupRunState.values.byName(map['state'] as String);
    final reasonName = map['reason'] as String?;
    return BackupRunOutcome(
      target: target,
      window: map['window'] as String,
      state: state,
      reason: reasonName == null
          ? null
          : BackupRunReason.values.byName(reasonName),
      updatedAt: DateTime.parse(map['updatedAt'] as String),
      failureCount: map['failureCount'] as int? ?? 0,
      retryAt: map['retryAt'] == null
          ? null
          : DateTime.parse(map['retryAt'] as String),
      leaseUntil: map['leaseUntil'] == null
          ? null
          : DateTime.parse(map['leaseUntil'] as String),
    );
  }
}

/// Nonblocking contention is a deferred run, not a completed or failed backup.
final class BackupRunLockBusy implements Exception {
  const BackupRunLockBusy();

  @override
  String toString() => 'Another backup operation owns this account';
}

/// One held lock and all admitted archive invocation lifetimes.
final class BackupRunClaim {
  BackupRunClaim._(
    this._ledger,
    this._owner,
    this.identity,
    this.window,
    this.targets,
  );

  final BackupRunLedger _ledger;
  final _BackupLockOwner _owner;
  final LocalDataIdentity identity;
  final String window;
  final Set<BackupTarget> targets;
  bool _closed = false;
  Future<void>? _settlement;

  Future<void> finish(BackupRunState state, {BackupRunReason? reason}) {
    if (_closed) throw StateError('Backup claim already closed');
    _requireOutsideWork();
    _closed = true;
    return _settlement = _finish(state, reason);
  }

  Future<void> _finish(BackupRunState state, BackupRunReason? reason) async {
    await _owner.stopAndDrain();
    try {
      await _ledger._writeAll(identity, window, targets, state, reason);
    } finally {
      await _owner.close();
    }
  }

  Future<void> close() {
    final pending = _settlement;
    if (pending != null) return pending;
    _requireOutsideWork();
    _closed = true;
    return _settlement = _owner.close();
  }

  void _requireOutsideWork() {
    final current = Zone.current[BackupRunLedger._lockScopeKey];
    if (current is _BackupLockScope &&
        current.open &&
        identical(current.owner, _owner)) {
      throw StateError('Settle a backup claim after its invocation returns');
    }
  }
}

/// Durable scheduler state shared by WorkManager, the timer and foreground work.
/// The lock inode stays outside account roots, so partition cleanup cannot
/// replace an inode while another isolate holds it.
final class BackupRunLedger {
  static final Object _lockScopeKey = Object();
  BackupRunLedger({
    this.leaseDuration = const Duration(minutes: 30),
    DateTime Function()? clock,
    Future<Directory> Function()? rootDirectory,
  }) : _clock = clock ?? DateTime.now,
       _rootDirectory = rootDirectory ?? AppDirectories.getAppDataDirectory;

  final Duration leaseDuration;
  final DateTime Function() _clock;
  final Future<Directory> Function() _rootDirectory;

  /// Runs archive work under an admitted scheduled claim. Nested facade calls
  /// use the same lock rather than trying to acquire it a second time.
  Future<T> runClaimed<T>(
    BackupRunClaim claim,
    Future<T> Function() action,
  ) async {
    if (!identical(claim._ledger, this) || claim._closed) {
      throw StateError('No active backup claim');
    }
    return claim._owner.run(action);
  }

  /// Manual archive entry points can share the account lock with scheduled
  /// work. The scope also covers nested create calls in composite operations.
  Future<T> runManualExclusive<T>(
    LocalDataIdentity identity,
    Future<T> Function() action,
  ) async {
    final current = Zone.current[_lockScopeKey];
    if (current is _BackupLockScope && !current.open) {
      throw StateError('Backup invocation has already returned');
    }
    if (current is _BackupLockScope) {
      // Register this invocation before even resolving its resource. A parent
      // may return while that lookup is pending; the admitted child owns its
      // own scope and keeps the original descriptor held through settlement.
      return current.owner.run(() async {
        final path = await _lockPath(identity);
        if (current.owner.resourceKey == path &&
            current.owner.identity == identity) {
          return action();
        }
        return _runNewExclusive(identity, path, action);
      }, parent: current);
    }
    final path = await _lockPath(identity);
    return _runNewExclusive(identity, path, action);
  }

  Future<T> _runNewExclusive<T>(
    LocalDataIdentity identity,
    String path,
    Future<T> Function() action,
  ) async {
    final owner = await _lock(identity, path: path);
    try {
      return await owner.run(action);
    } finally {
      await owner.close();
    }
  }

  String _key(LocalDataIdentity identity, BackupTarget target, String window) =>
      localDataPreferenceKey(
        identity,
        'scheduled_backup_run_v1_${target.name}_$window',
      );

  Future<String> _lockPath(LocalDataIdentity identity) async {
    final root = await _rootDirectory();
    final directory = Directory('${root.path}/backup_run_locks');
    await directory.create(recursive: true);
    final canonical = await directory.resolveSymbolicLinks();
    final namespace = identity.namespace ?? 'guest';
    return '$canonical/$namespace.lock';
  }

  Future<_BackupLockOwner> _lock(
    LocalDataIdentity identity, {
    String? path,
  }) async {
    final resource = path ?? await _lockPath(identity);
    final lock = await OwnedFileLock.tryAcquire(File(resource));
    if (lock == null) throw const BackupRunLockBusy();
    return _BackupLockOwner(identity, resource, lock);
  }

  Future<BackupRunClaim?> claim({
    required LocalDataIdentity identity,
    required String window,
    required Set<BackupTarget> targets,
  }) async {
    if (targets.isEmpty) throw ArgumentError.value(targets, 'targets');
    final owner = await _lock(identity);
    var retained = false;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      final now = _clock().toUtc();
      for (final target in targets) {
        final raw = prefs.getString(_key(identity, target, window));
        final previous = raw == null ? null : BackupRunOutcome.fromJson(raw);
        if (previous == null) continue;
        if (previous.state == BackupRunState.verified ||
            previous.state == BackupRunState.unknown) {
          return null;
        }
        final retryAt =
            previous.retryAt ??
            (previous.state == BackupRunState.failed
                ? previous.updatedAt.add(const Duration(minutes: 5))
                : null);
        if (retryAt != null && retryAt.isAfter(now)) {
          AppLogger.instance.event(
            LogEvents.backupPendingCheckObserved,
            fields: {
              'phase': LogValue.token('retry_backoff'),
              'attemptCount': LogValue.count(previous.failureCount),
              'elapsedMs': LogValue.elapsed(retryAt.difference(now)),
            },
          );
          return null;
        }
        if (previous.state == BackupRunState.attempted &&
            (previous.leaseUntil?.isAfter(now) ?? true)) {
          return null;
        }
      }
      await _writeAll(
        identity,
        window,
        targets,
        BackupRunState.attempted,
        null,
        leaseUntil: now.add(leaseDuration),
      );
      retained = true;
      return BackupRunClaim._(this, owner, identity, window, targets);
    } finally {
      if (!retained) {
        await owner.close();
      }
    }
  }

  Future<void> record({
    required LocalDataIdentity identity,
    required String window,
    required Set<BackupTarget> targets,
    required BackupRunState state,
    BackupRunReason? reason,
  }) async {
    final owner = await _lock(identity);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      for (final target in targets) {
        final raw = prefs.getString(_key(identity, target, window));
        final previous = raw == null ? null : BackupRunOutcome.fromJson(raw);
        if (state == BackupRunState.scheduled && previous != null) return;
        if (previous?.state == BackupRunState.verified ||
            previous?.state == BackupRunState.unknown) {
          return;
        }
      }
      await _writeAll(identity, window, targets, state, reason);
    } finally {
      await owner.close();
    }
  }

  Future<void> _writeAll(
    LocalDataIdentity identity,
    String window,
    Set<BackupTarget> targets,
    BackupRunState state,
    BackupRunReason? reason, {
    DateTime? leaseUntil,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    for (final target in targets) {
      final raw = prefs.getString(_key(identity, target, window));
      final previous = raw == null ? null : BackupRunOutcome.fromJson(raw);
      var failureCount = previous?.failureCount ?? 0;
      var retryAt =
          previous?.retryAt ??
          (previous?.state == BackupRunState.failed
              ? previous!.updatedAt.add(const Duration(minutes: 5))
              : null);
      if (state == BackupRunState.failed) {
        // Bound the retry rate rather than abandoning a retained monthly
        // intent. Saturating the counter also bounds persisted arithmetic.
        failureCount = (failureCount + 1).clamp(1, 10);
        final minutes = (5 * (1 << (failureCount - 1))).clamp(5, 1440);
        retryAt = _clock().toUtc().add(Duration(minutes: minutes));
      } else if (state == BackupRunState.attempted ||
          state == BackupRunState.verified) {
        retryAt = null;
      }
      final saved = await prefs.setString(
        _key(identity, target, window),
        jsonEncode(
          BackupRunOutcome(
            target: target,
            window: window,
            state: state,
            reason: reason,
            updatedAt: _clock().toUtc(),
            leaseUntil: leaseUntil,
            failureCount: failureCount,
            retryAt: retryAt,
          ).toJson(),
        ),
      );
      if (!saved) throw StateError('Backup run state was not persisted');
    }
  }

  Future<List<BackupRunOutcome>> outcomes(LocalDataIdentity identity) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final prefix = localDataPreferenceKey(identity, 'scheduled_backup_run_v1_');
    final records = <BackupRunOutcome>[];
    for (final key in prefs.getKeys()) {
      if (!key.startsWith(prefix)) continue;
      final raw = prefs.getString(key);
      if (raw == null) continue;
      records.add(BackupRunOutcome.fromJson(raw));
    }
    records.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return records;
  }
}
