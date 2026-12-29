part of 'playwright_browser_process.dart';

/// Linux-only native ownership stays in this existing process boundary. Every
/// operation runs off the UI isolate and returns even its partially created
/// state. Losing a failed setup's descriptors would lose its cleanup authority.
final class _LinuxProcessOwner {
  _LinuxProcessOwner(Future<Directory> Function() directory) {
    _records = _LinuxOwnerRecords(this, directory);
  }
  late final _LinuxOwnerRecords _records;
  _OwnerState _state = _OwnerState(
    List.generate(
      16,
      (_) => Random.secure().nextInt(256),
    ).map((byte) => byte.toRadixString(16).padLeft(2, '0')).join(),
  );
  Future<void>? _operation;
  Future<void>? _reconciling;

  String get token => _state.token;
  Map<String, String> get environment => {
    'UNBOUND_BROWSER_OWNER': token,
    'UNBOUND_BROWSER_CGROUP': _state.cgroupPath!,
    'UNBOUND_BROWSER_CGROUP_DEV': '${_state.cgroupIdentity!.device}',
    'UNBOUND_BROWSER_CGROUP_INO': '${_state.cgroupIdentity!.inode}',
  };
  Map<String, String> get stageAcknowledgment => {
    'ownerAck': token,
    'stage': _state.stagePath!,
    'stageDev': '${_state.stageIdentity!.device}',
    'stageIno': '${_state.stageIdentity!.inode}',
  };

  Future<void> _run(String operation, [Object? argument]) async {
    final previous = _operation;
    final settled = Completer<void>();
    _operation = settled.future;
    try {
      await previous;
      final result = await _native(operation, argument);
      // Persist admitted identity before the caller can launch or ACK stage
      // access. A failure retains both the exact owner and the older record.
      try {
        if (operation != 'empty' || _state.empty) await _records.write(_state);
      } catch (error) {
        _reportOwnerRecordFailure('record_persist', error);
        if (result.$2 == null) rethrow;
      }
      if (result.$2 case final String error) {
        AppLogger.instance.event(
          LogEvents.agentBrowserSessionCleanupDegraded,
          fields: {
            'operation': LogValue.token('linux_native_ownership'),
            'reason': LogValue.errorCode(error),
          },
        );
        throw FileSystemException('Browser ownership $error failed');
      }
    } finally {
      settled.complete();
    }
  }

  Future<(_OwnerState, String?)> _native(
    String operation, [
    Object? argument,
  ]) async {
    final result = await _runOwnerIsolate(_state, operation, argument);
    _state = result.$1;
    // _run owns ordinary operation diagnostics; ledger setup has its own owner.
    if (operation.endsWith('Record') || operation.endsWith('Ledger')) {
      if (result.$2 != null) {
        throw FileSystemException('Browser record ${result.$2} failed');
      }
    }
    return result;
  }

  Future<void> recoverOnly() {
    final pending = _reconciling;
    if (pending != null) return pending;
    final attempt = _recoverOnly();
    _reconciling = attempt;
    unawaited(
      attempt.then<void>(
        (_) {
          _reconciling = null;
        },
        onError: (Object error) {
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.agentBrowserObservationTimedOut
                : LogEvents.agentBrowserObservationDegraded,
            fields: asyncFailureFields(
              error,
              source: 'playwright_browser_process_owner',
              operation: 'recover_only',
              category: 'agent',
            ),
          );

          _reconciling = null;
        },
      ),
    );
    return attempt;
  }

  Future<void> _recoverOnly() async {
    if (_records._slots.isNotEmpty) await _records.release();
    await _records.admit(reserve: false);
    await _run('release');
    await _records.release();
  }

  Future<void> create() async {
    await _records.admit();
    await _run('create');
  }

  Future<void> captureChild(int pid) => _run('capture', pid);
  Future<void> validateChild(Map<String, dynamic> receipt, int pid) =>
      _run('validate', (receipt, pid));
  Future<void> validateStage(Map<String, dynamic> receipt, int pid) =>
      _run('validateStage', (receipt, pid));

  Future<void> killAndJoin(Process? process) async {
    if (_state.released && _state.childEnded) {
      if (process != null) await process.exitCode;
      return;
    }
    await _run('kill');
    // A deadline bounds this attempt; it never releases an unsettled owner.
    final elapsed = Stopwatch()..start();
    while (!_state.empty) {
      await _run('empty');
      if (_state.empty) break;
      if (elapsed.elapsed >= const Duration(seconds: 5)) {
        throw const BrowserSessionException.timedOut();
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    if (process != null) {
      await process.exitCode.timeout(const Duration(seconds: 5));
    }
  }

  Future<void> release() async {
    if (_state.released && _records._slots.isEmpty) return;
    await _run('release');
    await _records.release();
  }
}

final class _OwnerIdentity {
  const _OwnerIdentity(
    this.device,
    this.inode,
    this.mode,
    this.uid,
    this.birth,
  );
  final int device;
  final int inode;
  final int mode;
  final int uid;
  final String? birth;
  bool matches(_OwnerIdentity other) =>
      device == other.device &&
      inode == other.inode &&
      (birth == null || birth == other.birth);
}

final class _OwnerState {
  _OwnerState(this.token);
  final String token;
  // One immutable table per native operation; it never crosses isolate messages.
  _OwnerApi? _api;
  _OwnerApi get api => _api ??= _OwnerApi(DynamicLibrary.open('libc.so.6'));
  String? ledgerRoot;
  _OwnerIdentity? ledgerIdentity;
  int? slot;
  String? boot;
  int? parentPid;
  String? parentBirth;
  Map<String, dynamic>? recordRead;
  int? childDescriptor;
  bool released = false;
  bool completedRecord = false;
  bool childPinned = false;
  bool childEnded = true;
  final descriptors = <int>[];
  int? cgroupParent;
  int? cgroupDescriptor;
  int? stageParent;
  int? stageDescriptor;
  _OwnerIdentity? cgroupIdentity;
  _OwnerIdentity? stageIdentity;
  String? cgroupPath;
  String? stagePath;
  String? childBirth;
  int? childPid;
  bool cgroupCreateIntent = false;
  bool stageCreateIntent = false;
  bool cgroupCreated = false;
  bool stageCreated = false;
  bool cgroupRemoved = false;
  bool stageRemoved = false;
  bool empty = false;
  bool closeUnknown = false;
  String get cgroupName => 'unbound-browser-$token';
  String get stageName => 'unbound-browser-stage-$token';
}

// The closure's scope contains only sendable operation data, never the live
// channel's subscriptions, Future queue, or the parent isolate's completers.
Future<(_OwnerState, String?)> _runOwnerIsolate(
  _OwnerState state,
  String operation,
  Object? argument,
) => Isolate.run(() => _operateOwner(state, operation, argument));

(_OwnerState, String?) _operateOwner(
  _OwnerState state,
  String operation,
  Object? argument,
) {
  try {
    if (!Platform.isLinux || Abi.current() != Abi.linuxX64) {
      throw const FormatException('unsupported');
    }
    if (state.closeUnknown &&
        operation != 'kill' &&
        operation != 'empty' &&
        operation != 'release') {
      throw const FormatException('descriptor_unknown');
    }
    switch (operation) {
      case 'prepareLedger':
        _ownerPrepareLedger(state, argument! as String);
      case 'checkLedger':
        _ownerCheckLedger(state);
      case 'readRecord':
        state.recordRead = _ownerReadRecord(state, argument! as int);
      case 'writeRecord':
        final (slot, record) = argument! as (int, Map<String, dynamic>);
        _ownerWriteRecord(state, slot, record);
      case 'detachRecord':
        // Recovery creates no resources. Its durable identity remains the
        // authority for a later attempt; dropping handles grants no deletion.
        while (state.descriptors.isNotEmpty) {
          if (state.api.close(state.descriptors.removeLast()) != 0) {
            state.closeUnknown = true;
          }
        }
        if (state.closeUnknown) {
          throw const FormatException('descriptor_close_unknown');
        }
      case 'restore':
        _ownerRestoreNative(state, argument! as String);
      case 'create':
        final membership = _ownerReadPath('/proc/self/cgroup', state).trim();
        if (!membership.startsWith('0::/') || membership.contains('\n')) {
          throw const FormatException('membership');
        }
        final current = _ownerResourceParent(membership.substring(3), state);
        state.cgroupParent = _ownerOpenDirectory(
          '/sys/fs/cgroup$current',
          state,
        );
        // The final selected ancestor and incomplete creation intent must be
        // durable before mkdir. A path alone never authorizes restart cleanup.
        state.cgroupPath = '/sys/fs/cgroup$current/${state.cgroupName}';
        state.cgroupCreateIntent = true;
        _ownerWriteRecord(state, state.slot!, _ownerRecord(state));
        _ownerMkdir(state.api, state.cgroupParent!, state.cgroupName);
        state.cgroupCreated = true;
        state.cgroupIdentity = _ownerStat(
          state.api,
          state.cgroupParent!,
          state.cgroupName,
        );
        _ownerWriteRecord(state, state.slot!, _ownerRecord(state));
        state.cgroupDescriptor = _ownerOpenAtDirectory(
          state.cgroupParent!,
          state.cgroupName,
          state,
        );
        // Private tmpfs, Chromium buffers and descendants share a hard budget.
        // Eight tabs, sixteen isolated frames and a live download measured
        // 379 tasks (threads count too); 512 leaves 133 tasks of hard-bounded room.
        // Missing delegated controllers refuse startup; never alter the
        // surrounding app/operator cgroup or rely on RSS sampling as a cap.
        for (final control in const {
          'memory.max': '2147483648',
          'memory.swap.max': '0',
          'memory.oom.group': '1',
          'pids.max': '512',
        }.entries) {
          _ownerWriteControl(state, control.key, control.value);
          if (_ownerReadControl(state, control.key).trim() != control.value) {
            throw const FormatException('resource_limit_receipt');
          }
        }
        final stageRoot = state.ledgerRoot!;
        state.stageParent = _ownerOpenDirectory(stageRoot, state);
        state.stageCreateIntent = true;
        _ownerWriteRecord(state, state.slot!, _ownerRecord(state));
        _ownerMkdir(state.api, state.stageParent!, state.stageName);
        state.stageCreated = true;
        state.stageIdentity = _ownerStat(
          state.api,
          state.stageParent!,
          state.stageName,
        );
        if (state.stageIdentity!.birth == null) {
          throw const FormatException('stage_birth_unsupported');
        }
        _ownerWriteRecord(state, state.slot!, _ownerRecord(state));
        state.stageDescriptor = _ownerOpenAtDirectory(
          state.stageParent!,
          state.stageName,
          state,
        );
        state.stagePath = '$stageRoot/${state.stageName}';
        _ownerCheck(state);
        if (!_ownerEmpty(state)) throw const FormatException('not_empty');
        // Test the real required kernel control before a helper can start.
        _ownerWriteControl(state, 'cgroup.kill', '1');
        state.empty = true;
      case 'capture':
        final pid = argument! as int;
        state.childPid = pid;
        final before = _ownerBirth(pid, state);
        final fd = state.api.pidfdOpen(434, pid, 0);
        if (fd < 0) throw const FormatException('pidfd_open');
        state.childDescriptor = fd;
        state.descriptors.add(fd);
        state.childBirth = _ownerBirth(pid, state);
        if (state.childBirth != before) {
          throw const FormatException('child_replaced');
        }
        state.childPinned = true;
        state.childEnded = false;
      case 'validate':
        _ownerCheck(state);
        final (receipt, pid) = argument! as (Map<String, dynamic>, int);
        if (receipt.length != 5 ||
            receipt['event'] != 'owner_ready' ||
            receipt['token'] != state.token ||
            receipt['pid'] != pid ||
            receipt['cgroupDev'] != '${state.cgroupIdentity!.device}' ||
            receipt['cgroupIno'] != '${state.cgroupIdentity!.inode}' ||
            state.childPid != pid ||
            state.childBirth != _ownerBirth(pid, state) ||
            _ownerReadPath('/proc/$pid/cgroup', state).trim() !=
                '0::${state.cgroupPath!.substring('/sys/fs/cgroup'.length)}') {
          throw const FormatException('child_identity');
        }
        final members = _ownerReadControl(
          state,
          'cgroup.procs',
        ).split('\n').where((value) => value.isNotEmpty).toList();
        if (!members.contains('$pid')) {
          throw const FormatException('child_member');
        }
        state.empty = false;
      case 'validateStage':
        _ownerCheck(state);
        final (receipt, pid) = argument! as (Map<String, dynamic>, int);
        if (receipt.length != 5 ||
            receipt['event'] != 'owner_stage_ready' ||
            receipt['token'] != state.token ||
            receipt['pid'] != pid ||
            receipt['stageDev'] != '${state.stageIdentity!.device}' ||
            receipt['stageIno'] != '${state.stageIdentity!.inode}' ||
            state.childBirth != _ownerBirth(pid, state) ||
            _ownerReadPath('/proc/$pid/cgroup', state).trim() !=
                '0::${state.cgroupPath!.substring('/sys/fs/cgroup'.length)}') {
          throw const FormatException('stage_receipt');
        }
      case 'kill':
        _ownerResolveIncompleteCreation(state);
        _ownerKill(state);
      case 'empty':
        _ownerResolveIncompleteCreation(state);
        state.empty =
            (!state.cgroupCreated ||
                state.cgroupRemoved ||
                _ownerEmpty(state)) &&
            _ownerChildEnded(state);
      case 'release':
        _ownerResolveIncompleteCreation(state);
        if (!_ownerChildEnded(state)) {
          throw const FormatException('child_unsettled');
        }
        if (state.cgroupCreated && !state.cgroupRemoved) {
          _ownerCheckCgroup(state);
          if (!state.empty || !_ownerEmpty(state)) {
            throw const FormatException('not_empty');
          }
        }
        // Removing the empty group first closes delayed enrollment before any
        // data-stage cleanup. A late outside helper can never gain authority.
        if (state.cgroupCreated && !state.cgroupRemoved) {
          _ownerUnlink(state.api, state.cgroupParent!, state.cgroupName, 0x200);
          state.cgroupRemoved = true;
        }
        if (state.stageCreated && !state.stageRemoved) {
          _ownerCheckStage(state);
          final names = _ownerStageNames(state);
          for (final name in names) {
            _ownerUnlink(state.api, state.stageDescriptor!, name, 0);
          }
          _ownerUnlink(state.api, state.stageParent!, state.stageName, 0x200);
          state.stageRemoved = true;
        }
        while (state.descriptors.isNotEmpty) {
          final fd = state.descriptors.removeLast();
          if (state.api.close(fd) != 0) {
            // Linux close errors do not permit retrying a recycled fd number.
            state.closeUnknown = true;
          }
        }
        state.childDescriptor = null;
        state.childEnded = true;
        if (state.closeUnknown) {
          throw const FormatException('descriptor_close_unknown');
        }
        state.released = true;
      default:
        throw const FormatException('operation');
    }
    return (state, null);
    // log-hygiene: ignore _run reports this content-free diagnostic, throws, and retains every partial descriptor owner.
  } catch (error) {
    // Return the partial owner and a content-free native diagnostic to the
    // caller. Never expose OS message text, directory, URL, or page content.
    final detail = error is FormatException
        ? error.message
        : error is FileSystemException
        ? 'io_${error.osError?.errorCode ?? 0}'
        : 'native_setup';
    return (state, '${operation}_$detail');
  } finally {
    // Both success and partial failure return only sendable ownership evidence.
    state._api = null;
  }
}

void _ownerRestoreNative(_OwnerState state, String currentBoot) {
  final closed = state.released;
  if (!closed && state.boot == currentBoot && _ownerParentLive(state)) {
    throw const FormatException('foreign_live_owner');
  }
  _ownerCheckLedger(state);
  // Only the validated v2 completion proof permits this path. Never inspect
  // old resource names: a replacement at those names belongs to someone else.
  if (state.completedRecord) return;
  final cgroupPath = state.cgroupPath;
  if (state.boot != currentBoot) {
    // Reboot is positive old-process termination, never permission to kill a
    // same-path replacement in the new boot. Stage identity is still checked.
    state.cgroupRemoved = true;
    state.childEnded = true;
  } else if (cgroupPath != null) {
    final slash = cgroupPath.lastIndexOf('/');
    _OwnerIdentity? actual;
    try {
      if (!_ownerTracksDescriptor(state, state.cgroupParent)) {
        state.cgroupParent = _ownerOpenDirectory(
          cgroupPath.substring(0, slash),
          state,
        );
      }
      actual = _ownerStatOrAbsent(
        state.api,
        state.cgroupParent!,
        state.cgroupName,
      );
    } on FileSystemException catch (error) {
      if (error.osError?.errorCode != 2) rethrow;
    }
    if (actual == null) {
      state.cgroupRemoved = true;
    } else if (closed ||
        state.cgroupRemoved ||
        state.cgroupIdentity == null ||
        !state.cgroupIdentity!.matches(actual)) {
      throw const FormatException('cgroup_replacement');
    } else {
      if (!_ownerTracksDescriptor(state, state.cgroupDescriptor)) {
        state.cgroupDescriptor = _ownerOpenAtDirectory(
          state.cgroupParent!,
          state.cgroupName,
          state,
        );
      }
    }
    if (state.childPid != null &&
        !closed &&
        !_ownerTracksDescriptor(state, state.childDescriptor)) {
      String? birth;
      try {
        birth = _ownerProcessBirth(state.childPid!, state);
      } on FileSystemException catch (error) {
        if (error.osError?.errorCode != 2) rethrow;
      }
      if (birth == state.childBirth) {
        final fd = state.api.pidfdOpen(434, state.childPid!, 0);
        if (fd < 0 && state.api.errno().value != 3) {
          throw const FormatException('recovery_pidfd');
        }
        if (fd >= 0) {
          state.descriptors.add(fd);
          state.childDescriptor = fd;
          if (_ownerProcessBirth(state.childPid!, state) != birth) {
            throw const FormatException('recovery_child_replaced');
          }
          state.childPinned = true;
          state.childEnded = false;
        }
      }
    }
  }
  if (!_ownerTracksDescriptor(state, state.stageParent)) {
    state.stageParent = _ownerOpenDirectory(state.ledgerRoot!, state);
  }
  final actualStage = _ownerStatOrAbsent(
    state.api,
    state.stageParent!,
    state.stageName,
  );
  if (actualStage == null) {
    state.stageRemoved = true;
  } else if (closed ||
      state.stageRemoved ||
      state.stageIdentity == null ||
      !state.stageIdentity!.matches(actualStage)) {
    throw const FormatException('stage_replacement');
  } else {
    if (!_ownerTracksDescriptor(state, state.stageDescriptor)) {
      state.stageDescriptor = _ownerOpenAtDirectory(
        state.stageParent!,
        state.stageName,
        state,
      );
    }
  }
  state.released = false;
}

// A failed mkdir/stat/persist never permits closing a slot around an unknown
// same-path resource. Absence can settle the intent; presence needs the actual
// identity already captured by the original creator, never pathname adoption.
void _ownerResolveIncompleteCreation(_OwnerState state) {
  if (state.cgroupCreateIntent &&
      !state.cgroupCreated &&
      !state.cgroupRemoved) {
    final path = state.cgroupPath!;
    state.cgroupParent ??= _ownerOpenDirectory(
      path.substring(0, path.lastIndexOf('/')),
      state,
    );
    if (_ownerStatOrAbsent(state.api, state.cgroupParent!, state.cgroupName) !=
        null) {
      throw const FormatException('cgroup_creation_identity_unknown');
    }
    state.cgroupRemoved = true;
  }
  if (state.stageCreateIntent && !state.stageCreated && !state.stageRemoved) {
    state.stageParent ??= _ownerOpenDirectory(state.ledgerRoot!, state);
    if (_ownerStatOrAbsent(state.api, state.stageParent!, state.stageName) !=
        null) {
      throw const FormatException('stage_creation_identity_unknown');
    }
    state.stageRemoved = true;
  }
}
