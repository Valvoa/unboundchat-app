// SPDX-License-Identifier: MIT
part of 'backup_run_ledger.dart';

/// Each entered invocation has a distinct admission token. A closed parent's
/// zone remains closed even while an already admitted child keeps the lock.
final class _BackupLockScope {
  _BackupLockScope(this.owner);
  final _BackupLockOwner owner;
  bool open = true;
}

final class _BackupLockOwner {
  _BackupLockOwner(this.identity, this.resourceKey, this.lock);

  final LocalDataIdentity identity;
  final String resourceKey;
  final OwnedFileLock lock;
  int _holds = 0;
  bool _accepting = true;
  Completer<void>? _idle;
  Future<void>? _closing;

  Future<T> run<T>(
    Future<T> Function() action, {
    _BackupLockScope? parent,
  }) async {
    if (!_accepting || parent?.open == false) {
      throw StateError('Backup ownership no longer admits work');
    }
    final ambient = Zone.current[BackupRunLedger._lockScopeKey];
    if (ambient is _BackupLockScope && !ambient.open) {
      throw StateError('Backup invocation has already returned');
    }
    // Reserve before any await: admitted children keep their own actual future
    // alive even if their ancestor returns without awaiting them.
    _holds++;
    final scope = _BackupLockScope(this);
    try {
      return await runZoned(
        action,
        zoneValues: {BackupRunLedger._lockScopeKey: scope},
      );
    } finally {
      scope.open = false;
      _holds--;
      if (_holds == 0) {
        _idle?.complete();
        _idle = null;
      }
    }
  }

  Future<void> stopAndDrain() async {
    _accepting = false;
    if (_holds != 0) await (_idle ??= Completer<void>()).future;
  }

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    await stopAndDrain();
    await lock.close();
  }
}
