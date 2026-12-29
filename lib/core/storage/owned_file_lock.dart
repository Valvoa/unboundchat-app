// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

import '../errors/exceptions.dart';
import 'native_errno.dart';
import 'owned_file_lock_flags.dart';

part 'owned_file_lock_unix.dart';

/// Cancellation before ownership publication. No protected action was admitted.
final class OwnedFileLockCancelled implements Exception {
  const OwnedFileLockCancelled();

  @override
  String toString() => 'File ownership admission was cancelled';
}

/// Contention alone cannot prove that a previous engine is gone.
/// Keep the lock and ask the user to restart the process if it persists.
final class OwnedFileLockBusy extends StateError with LoggableError {
  OwnedFileLockBusy() : super('Another file lifetime owner is active');

  @override
  String get errorCode => AppErrorCode.mediaOwnerBusy;
}

/// Close failed without a safely repeatable handle. Callers keep their drain
/// obligation and require process restart rather than claiming availability.
final class OwnedFileLockSettlementUnknown extends FileSystemException {
  OwnedFileLockSettlementUnknown(int error)
    : super(
        'Ownership lock close outcome is unknown',
        null,
        OSError('Native ownership lock error', error),
      );
}

// Each attempt retains its original flag across a same-engine reattach.
// Reopening admission must not revive an interrupted acquisition.
final class _EngineAdmission {
  bool detached = false;
}

/// Identifies the owner in detach-close diagnostics without exposing paths.
enum OwnedFileLockPurpose { other, hermesMedia, workspacePublication }

/// The platform whose native lock produced an errno reading.
enum OwnedFileLockPlatform { linux, android, macos, ios }

/// How the running Dart code was compiled: `dart run`, tests and Flutter
/// debug are JIT; Flutter profile/release and `dart compile exe` are AOT.
enum OwnedFileLockRuntime { jit, aot }

/// Content-free evidence that a failed lock's two errno readings differed.
///
/// [firstErrno] is the reading right after the first failed flock;
/// [secondErrno] is the warm retry's reading, or 0 when the retry acquired.
/// It carries no path, file name or descriptor.
final class OwnedFileLockErrnoReadings {
  const OwnedFileLockErrnoReadings({
    required this.firstErrno,
    required this.secondErrno,
    required this.platform,
    required this.runtime,
  });

  final int firstErrno;
  final int secondErrno;
  final OwnedFileLockPlatform platform;
  final OwnedFileLockRuntime runtime;
}

/// One descriptor-owned, nonblocking exclusive lock on a permanent inode.
///
/// The caller owns the private parent directory and must never replace or
/// remove the lock inode, including during account erasure. These are advisory
/// locks: every participant must use this protocol. A mixed old fcntl/new flock
/// application must be restarted before relying on cross-engine exclusion.
///
/// Unix uses BSD flock, so another descriptor or isolate cannot release this
/// owner. Windows uses its handle-associated Dart lock. Explicit close or
/// process death releases ownership; killing a single Unix isolate is not a
/// qualified close boundary. No timeout or finalizer advertises settlement.
final class OwnedFileLock {
  OwnedFileLock._unix(this._descriptor) : _windowsHandle = null;
  OwnedFileLock._windows(this._windowsHandle) : _descriptor = null;

  final int? _descriptor;
  final RandomAccessFile? _windowsHandle;
  Future<void>? _closing;
  bool _closed = false;
  OwnedFileLockSettlementUnknown? _settlementUnknown;
  bool Function()? _canCloseOnDetach;
  bool _detached = false;
  OwnedFileLockPurpose _purpose = OwnedFileLockPurpose.other;
  static _EngineAdmission _engineAdmission = _EngineAdmission();
  static final Set<OwnedFileLock> _engineLocks = {};

  /// Captures admission before a caller's own async directory setup.
  static bool Function() engineAdmissionFence() {
    final admission = _engineAdmission;
    return () => !admission.detached;
  }

  static bool get isEngineDetached => _engineAdmission.detached;

  /// Whether an engine-scoped owner still holds its descriptor. After
  /// [detachEngine], true means admitted work has not released yet, and
  /// destroying the engine now would strand the lock until process exit.
  static bool get hasOpenEngineLocks => _engineLocks.isNotEmpty;

  /// A surviving engine can admit fresh work again. Existing detached locks
  /// remain retired until their original work settles; they are never revived.
  static void reattachEngine() {
    if (_engineAdmission.detached) _engineAdmission = _EngineAdmission();
  }

  /// Stops pending engine admissions and closes only positively idle owners.
  /// Busy or uncertain descriptors remain held until actual settlement or exit.
  static List<
    ({OwnedFileLockSettlementUnknown error, OwnedFileLockPurpose purpose})
  >
  detachEngine() {
    _engineAdmission.detached = true;
    final failures =
        <
          ({OwnedFileLockSettlementUnknown error, OwnedFileLockPurpose purpose})
        >[];
    for (final lock in _engineLocks.toList()) {
      lock._detached = true;
      try {
        lock.closeDetachedIfIdle();
        // log-hygiene: ignore AppLifecycleService logs each returned detach close failure
      } on OwnedFileLockSettlementUnknown catch (error) {
        failures.add((error: error, purpose: lock._purpose));
      }
    }
    return failures;
  }

  /// Unix close is synchronous so engine death cannot strand an idle fd.
  /// Windows retains its existing joined handle close; no sync proof is claimed.
  void closeDetachedIfIdle() {
    if (!_detached || _canCloseOnDetach?.call() != true || isClosed) return;
    if (_windowsHandle != null || _closing != null) return;
    // An uncertain close was already reported at detach; later idle checks
    // must not resurface it as every media operation's error.
    if (_settlementUnknown != null) return;
    _closeUnixNow();
  }

  /// Observes each Unix descriptor close that runs on the calling isolate.
  @visibleForTesting
  static void Function()? onCallerIsolateCloseForTesting;

  /// Replaces the errno reading after a failed flock in tests. The worker
  /// receives this value when admission starts; attempt 0 is the first flock,
  /// attempt 1 the warm retry.
  @visibleForTesting
  static int Function(int attempt, int reading)? errnoReadingForTesting;

  /// Replaces a flock result in tests, by attempt like [errnoReadingForTesting].
  @visibleForTesting
  static int Function(int attempt, int result)? flockResultForTesting;

  /// Receives, on the acquiring isolate, each acquisition whose two errno
  /// readings differed: at most once per [tryAcquire]. This library stays
  /// free of the app logger (release tooling runs it as plain Dart), so the
  /// owner of the diagnostics log installs it. Unset, the evidence is dropped;
  /// the acquisition outcome is unchanged either way.
  static void Function(OwnedFileLockErrnoReadings readings)?
  errnoReadingsReporter;

  void _closeUnixNow() {
    if (_closed) return;
    if (_settlementUnknown case final error?) throw error;
    try {
      onCallerIsolateCloseForTesting?.call();
      _closeUnixOwnershipLock(_descriptor!);
      _closed = true;
      _engineLocks.remove(this);
    } on OwnedFileLockSettlementUnknown catch (error) {
      _settlementUnknown = error;
      rethrow;
    }
  }

  bool get isClosed => _closed;

  /// A detached or uncertain owner cannot admit another caller, even if its
  /// descriptor remains held for already admitted native work.
  bool get admissionClosed =>
      _detached || _closing != null || _settlementUnknown != null || _closed;

  /// Returns null only for actual lock contention. Path, OS and cancellation
  /// failures remain errors. The returned handle exposes no raw descriptor.
  ///
  /// [isCurrent] fences admission before and after every asynchronous setup
  /// boundary. Setup is awaited to settlement even when cancellation occurs;
  /// the caller retains its drain obligation until this future completes.
  static Future<OwnedFileLock?> tryAcquire(
    File lockFile, {
    bool Function()? isCurrent,
    bool Function()? canCloseOnDetach,
    OwnedFileLockPurpose purpose = OwnedFileLockPurpose.other,
  }) async {
    final engineCurrent = engineAdmissionFence();
    void check() {
      if (isCurrent?.call() == false ||
          (canCloseOnDetach != null && !engineCurrent())) {
        throw const OwnedFileLockCancelled();
      }
    }

    check();
    final path = p.normalize(p.absolute(lockFile.path));
    if (path.contains('\u0000')) {
      throw const FormatException('Invalid ownership lock path');
    }
    final parent = Directory(p.dirname(path));
    if (await parent.resolveSymbolicLinks() != parent.path) {
      throw const FileSystemException('Ownership lock parent is not canonical');
    }
    check();
    var type = await FileSystemEntity.type(path, followLinks: false);
    check();
    if (type == FileSystemEntityType.notFound) {
      // Never truncate or replace a retained inode. The parent is private;
      // containment against hostile directory replacement needs native I/O
      // qualification and is not supplied by these path checks.
      await File(path).create();
      check();
      type = await FileSystemEntity.type(path, followLinks: false);
      check();
    }
    if (type != FileSystemEntityType.file) {
      throw const FileSystemException('Ownership lock is not a regular file');
    }

    OwnedFileLock? owner;
    try {
      if (Platform.isWindows) {
        final handle = await File(path).open(mode: FileMode.append);
        owner = OwnedFileLock._windows(handle);
        check();
        try {
          await handle.lock(FileLock.exclusive);
        } on FileSystemException catch (error) {
          if (error.osError?.errorCode != 33) rethrow;
          await owner.close();
          owner = null;
          return null;
        }
      } else {
        // Native open may encounter slow storage. Keep it off the UI isolate;
        // LOCK_NB never waits for another lock owner. The worker does not own
        // the operation: its result is awaited and the descriptor is handed
        // to this explicit lease before publication.
        final attempt = await _openOffThread(path);
        // Held before reporting, so a throwing reporter cannot strand it.
        if (attempt.descriptor case final descriptor?) {
          owner = OwnedFileLock._unix(descriptor);
        }
        if (attempt.readings case final readings?) {
          errnoReadingsReporter?.call(
            OwnedFileLockErrnoReadings(
              firstErrno: readings.first,
              secondErrno: readings.second,
              platform: _currentPlatform(),
              runtime: _currentRuntime,
            ),
          );
        }
        if (attempt.failure case final failure?) throw failure;
        if (owner == null) {
          check();
          return null;
        }
      }
      check();
      owner._canCloseOnDetach = canCloseOnDetach;
      owner._purpose = purpose;
      if (canCloseOnDetach != null) _engineLocks.add(owner);
      final published = owner;
      owner = null;
      return published;
    } finally {
      await owner?.close();
    }
  }

  /// Closes once. An uncertain close is retained as the same failed future;
  /// retrying a numeric descriptor could close an unrelated, reused handle.
  ///
  /// By default a Unix release completes on the calling isolate before this
  /// returns. [offIsolate] runs it on a worker instead, so a stalled native
  /// close cannot stop the caller's timers; process exit paths use it, where
  /// the process end frees a lock whose worker never returns.
  Future<void> close({bool offIsolate = false}) =>
      _closing ??= _close(offIsolate);

  Future<void> _close(bool offIsolate) async {
    final handle = _windowsHandle;
    if (handle != null) {
      // Closing the owned handle also releases its whole-file lock. Keeping
      // release and close one operation avoids exposing a live unlocked handle.
      try {
        await handle.close();
      } on FileSystemException catch (error) {
        throw OwnedFileLockSettlementUnknown(error.osError?.errorCode ?? -1);
      }
    } else if (offIsolate && !_closed && _settlementUnknown == null) {
      // Only a still-open descriptor goes to a worker: a detach-time close may
      // have settled or failed it, and a number is never closed twice. While
      // the worker runs, detach skips this owner because _closing is set.
      try {
        await _closeOffThread(_descriptor!);
      } on OwnedFileLockSettlementUnknown catch (error) {
        _settlementUnknown = error;
        rethrow;
      }
    } else {
      _closeUnixNow();
    }
    _closed = true;
    _engineLocks.remove(this);
  }
}

// Separate closure scopes prevent an isolate message from accidentally
// capturing a caller's provider graph or the Windows RandomAccessFile owner.
// Test seams are read here, on the caller, and sent with the request.
Future<_UnixLockAttempt> _openOffThread(String path) {
  final errnoSeam = OwnedFileLock.errnoReadingForTesting;
  final flockSeam = OwnedFileLock.flockResultForTesting;
  return Isolate.run(
    () => _tryOpenUnixOwnershipLock(
      path,
      errnoSeam: errnoSeam,
      flockSeam: flockSeam,
    ),
  );
}

OwnedFileLockPlatform _currentPlatform() => Platform.isAndroid
    ? OwnedFileLockPlatform.android
    : Platform.isIOS
    ? OwnedFileLockPlatform.ios
    : Platform.isMacOS
    ? OwnedFileLockPlatform.macos
    : OwnedFileLockPlatform.linux;

const _currentRuntime =
    bool.fromEnvironment('dart.vm.product') ||
        bool.fromEnvironment('dart.vm.profile')
    ? OwnedFileLockRuntime.aot
    : OwnedFileLockRuntime.jit;

Future<void> _closeOffThread(int descriptor) =>
    Isolate.run(() => _closeUnixOwnershipLock(descriptor));
