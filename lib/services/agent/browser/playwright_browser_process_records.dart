part of 'playwright_browser_process.dart';

/// Permanent guard and slot inodes live outside the erasable browser profile.
/// Each acquired slot owns at most one bounded durable record. A failed close
/// keeps its exact lease here; an expired wait never manufactures availability.
final class _LinuxOwnerRecords {
  _LinuxOwnerRecords(this.owner, this.directory);
  final _LinuxProcessOwner owner;
  final Future<Directory> Function() directory;
  final _slots = <int, (_OwnerState, OwnedFileLock)>{};
  final _unusedSlots = <int>{};
  OwnedFileLock? _guard;
  bool _guardUnknown = false;
  static final _unknownRoots = <String>{};
  Future<OwnedFileLock?> _tryLock(File file) async {
    try {
      return await OwnedFileLock.tryAcquire(file);
    } on OwnedFileLockSettlementUnknown {
      _unknownRoots.add(owner._state.ledgerRoot!);
      rethrow;
    }
  }

  Future<void> _closeSlot(int slot) async {
    try {
      await _slots[slot]!.$2.close();
    } catch (error) {
      _unknownRoots.add(owner._state.ledgerRoot!);
      _reportOwnerRecordFailure('slot_close', error);
      rethrow;
    }
    _slots.remove(slot);
    _unusedSlots.remove(slot);
  }

  Future<T> _guarded<T>(Future<T> Function() body) async {
    if (_guardUnknown || _unknownRoots.contains(owner._state.ledgerRoot)) {
      throw const FormatException('guard_close_unknown');
    }
    final root = owner._state.ledgerRoot!;
    final elapsed = Stopwatch()..start();
    while (_guard == null) {
      _guard = await _tryLock(File('$root/admission.lock'));
      if (_guard != null) break;
      if (elapsed.elapsed >= const Duration(seconds: 5)) {
        throw const BrowserSessionException.timedOut();
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    Object? primary;
    StackTrace? primaryStack;
    T? result;
    try {
      await owner._native('checkLedger');
      result = await body();
      // log-hygiene: ignore _guarded rethrows after joining guard close; its caller reports the record failure.
    } catch (error, stack) {
      primary = error;
      primaryStack = stack;
    }
    try {
      await _guard!.close();
      _guard = null;
      // log-hygiene: ignore _reportOwnerRecordFailure reports guard_close below; _guarded also rethrows.
    } catch (error, stack) {
      _guardUnknown = true;
      _unknownRoots.add(root);
      _reportOwnerRecordFailure('guard_close', error);
      primary ??= error;
      primaryStack ??= stack;
    }
    if (primary != null) Error.throwWithStackTrace(primary, primaryStack!);
    return result as T;
  }

  Future<void> _initialize() async {
    if (owner._state.ledgerRoot != null) return;
    final requested = await directory();
    final parent = requested.absolute.parent;
    await parent.create(recursive: true);
    final canonical = await parent.resolveSymbolicLinks();
    final name = requested.absolute.path.split('/').last;
    if (!RegExp(r'^[a-zA-Z0-9_.-]{1,100}$').hasMatch(name) ||
        name == '.' ||
        name == '..') {
      throw const FormatException('ledger_name');
    }
    await owner._native('prepareLedger', '$canonical/$name');
  }

  Future<Map<String, dynamic>?> _read(int slot) async {
    await owner._native('readRecord', slot);
    final result = owner._state.recordRead;
    owner._state.recordRead = null;
    return result;
  }

  Future<void> _write(_OwnerState state) async {
    if (state.slot == null) return;
    final lease = _slots[state.slot];
    if (lease == null || lease.$1.token != state.token || lease.$2.isClosed) {
      if (_ownerRecordClosed(state)) return;
      throw const FormatException('record_lease');
    }
    await owner._native('writeRecord', (state.slot!, _ownerRecord(state)));
  }

  Future<void> write(_OwnerState state) async {
    if (state.slot == null) return;
    await _guarded(() => _write(state));
  }

  Future<void> admit({bool reserve = true}) async {
    await _initialize();
    await _guarded(() async {
      int? selected;
      for (var slot = 0; slot < 4; slot++) {
        final lock = await _tryLock(
          File('${owner._state.ledgerRoot}/slot-$slot.lock'),
        );
        if (lock != null) {
          _slots[slot] = (_ownerNewRecordState(owner._state, slot), lock);
        }
        var decoded = false;
        try {
          final record = await _read(slot);
          if (lock != null && record == null) _unusedSlots.add(slot);
          if (lock == null) {
            if (record == null ||
                !_ownerRecordIsCurrentParent(record, owner._state)) {
              throw const FormatException('foreign_live_owner');
            }
            continue;
          }
          final state = record == null
              ? _ownerNewRecordState(owner._state, slot)
              : _ownerRestoreRecord(owner._state, slot, record);
          // Publish every acquired lock before an awaited operation can fail.
          _slots[slot] = (state, lock);
          decoded = true;
          if (record != null) await _recover(slot);
        } catch (error) {
          _reportOwnerRecordFailure('slot_quarantined', error);
          // An unreadable record cannot prove that shared-profile writers
          // are gone. Keep the existing refusal for that unknown state.
          if (!reserve || lock == null || !decoded) rethrow;
          final liveOwner =
              error is FileSystemException &&
              error.message ==
                  'Browser record restore_foreign_live_owner failed';
          final state = _slots[slot]!.$1;
          // A failed kernel join is still a live-writer debt, not a stale
          // slot. Keep its exact handles and refuse shared-profile access.
          // Before stage identity is saved no helper can have been launched.
          if (!state.childEnded ||
              (!state.empty &&
                  state.cgroupCreated &&
                  !state.cgroupRemoved &&
                  (state.stageCreated || state.childPid != null))) {
            rethrow;
          }
          final detached = await _runOwnerIsolate(state, 'detachRecord', null);
          _slots[slot] = (detached.$1, lock);
          if (detached.$2 != null || owner._state.closeUnknown) {
            _unknownRoots.add(owner._state.ledgerRoot!);
            throw const FormatException('quarantine_close_unknown');
          }
          await _closeSlot(slot);
          // Another live app can still own a shared browser profile. Refuse
          // admission, not just this slot, before the caller can touch it.
          if (liveOwner) rethrow;
          continue;
        }
        selected ??= slot;
      }
      if (reserve) {
        if (selected == null) {
          AppLogger.instance.event(
            LogEvents.agentBrowserSessionCleanupDegraded,
            fields: {
              'operation': LogValue.token('linux_helper_admission'),
              'reason': LogValue.token('owner_slots_unusable'),
            },
          );
          throw const FormatException('owner_slots_unusable');
        }
        final lock = _slots[selected]!.$2;
        owner._state.slot = selected;
        _slots[selected] = (owner._state, lock);
        _unusedSlots.remove(selected);
        await _write(owner._state);
      }
      for (final slot in _slots.keys.toList()) {
        if (reserve && slot == selected) continue;
        await _closeSlot(slot);
      }
    });
  }

  Future<void> _recover(int slot) async {
    var (state, lock) = _slots[slot]!;
    if (state.completedRecord) {
      await owner._native('checkLedger');
      return;
    }
    String? primary;
    Future<void> operation(String name, [Object? argument]) async {
      final result = await _runOwnerIsolate(state, name, argument);
      state = result.$1;
      _slots[slot] = (state, lock);
      if (result.$2 != null) {
        primary ??= result.$2;
        _reportOwnerRecordFailure(
          'record_recovery',
          FileSystemException('Browser record ${result.$2} failed'),
        );
      }
    }

    await operation('restore', owner._state.boot);
    // A live foreign app never delegates its resources to this reconstruction.
    if (primary == 'restore_foreign_live_owner') {
      throw FileSystemException('Browser record $primary failed');
    }
    // Stage validation/refusal does not strand an independently proven native
    // owner. Keep the first error while attempting only its exact pidfd/cgroup.
    await operation('kill');
    await operation('empty');
    final elapsed = Stopwatch()..start();
    while (!state.empty && primary == null) {
      if (elapsed.elapsed >= const Duration(seconds: 5)) {
        primary = 'native_join_deadline';
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await operation('empty');
    }
    if (state.empty) await operation('release');
    try {
      await _write(state);
    } catch (error) {
      _reportOwnerRecordFailure('recovery_record_persist', error);
      if (primary == null) rethrow;
    }
    if (primary != null) {
      throw FileSystemException('Browser record $primary failed');
    }
  }

  Future<void> release() async {
    if (owner._state.ledgerRoot == null || _slots.isEmpty) return;
    await _guarded(() async {
      for (final slot in _slots.keys.toList()) {
        if (_unusedSlots.contains(slot)) {
          await _closeSlot(slot);
          continue;
        }
        final state = _slots[slot]!.$1;
        if (state.token == owner._state.token && slot == owner._state.slot) {
          if (!_ownerRecordClosed(owner._state)) {
            throw const FormatException('native_owner_unsettled');
          }
          await _write(owner._state);
        } else {
          await _recover(slot);
        }
        await _closeSlot(slot);
      }
    });
  }
}

void _reportOwnerRecordFailure(String operation, Object error) {
  AppLogger.instance.event(
    LogEvents.agentBrowserSessionCleanupDegraded,
    fields: {
      'operation': LogValue.token(operation),
      'failureType': LogValue.errorType(error),
    },
  );
}

final _retiredRecordOwners = <String, _LinuxProcessOwner>{};

/// Failed recovery keeps the exact native descriptors and locks reachable.
Future<void> _recoverRetiredBrowserOwners(Directory directory) async {
  final key = directory.absolute.path;
  if (!_retiredRecordOwners.containsKey(key) &&
      _retiredRecordOwners.length >= 4) {
    throw PlaywrightBrowserProcess._unavailable;
  }
  final owner = _retiredRecordOwners.putIfAbsent(
    key,
    () => _LinuxProcessOwner(() async => directory),
  );
  try {
    await owner.recoverOnly();
    if (identical(_retiredRecordOwners[key], owner)) {
      _retiredRecordOwners.remove(key);
    }
  } catch (error) {
    _reportOwnerRecordFailure('retired_native_recovery', error);
    rethrow;
  }
}
