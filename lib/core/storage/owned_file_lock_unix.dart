// SPDX-License-Identifier: MIT
part of 'owned_file_lock.dart';

/// Native errors contain only the failed operation and OS error code.
FileSystemException _failure(String operation, int errno) =>
    FileSystemException(
      'Ownership lock $operation failed',
      null,
      OSError('Native ownership lock error', errno),
    );

// LOCK_EX | LOCK_NB: never waits for another owner.
const _lockExclusiveNonBlocking = 2 | 4;

final class _UnixLockApi {
  _UnixLockApi(DynamicLibrary library, this.openFlags, this.busyError)
    : open = library
          .lookupFunction<
            Int Function(Pointer<Utf8>, Int),
            int Function(Pointer<Utf8>, int)
          >('open'),
      // flock, open and close stay non-leaf: on a network or FUSE file system
      // they can stall, and a stalled leaf call blocks garbage collection for
      // the whole isolate group, the UI isolate included.
      flock = library
          .lookupFunction<Int Function(Int, Int), int Function(int, int)>(
            'flock',
          ),
      close = library.lookupFunction<Int Function(Int), int Function(int)>(
        'close',
      ),
      errnoLocation = lookupErrnoLocation(library, Abi.current());

  final int openFlags;
  final int busyError;
  final int Function(Pointer<Utf8>, int) open;
  final int Function(int, int) flock;
  final int Function(int) close;
  final Pointer<Int> Function() errnoLocation;

  static final _UnixLockApi instance = _load();

  static _UnixLockApi _load() {
    if (Platform.isLinux || Platform.isAndroid) {
      return _UnixLockApi(
        DynamicLibrary.open(Platform.isAndroid ? 'libc.so' : 'libc.so.6'),
        // O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK. No O_CREAT: open's
        // variadic mode argument is never passed through an incorrect ABI.
        linuxOwnershipLockOpenFlags(Abi.current()),
        11,
      );
    }
    if (Platform.isMacOS || Platform.isIOS) {
      return _UnixLockApi(
        DynamicLibrary.process(),
        2 | 0x100 | 0x1000000 | 0x4,
        35,
      );
    }
    throw UnsupportedError('No qualified ownership lock platform backend');
  }
}

/// Replaces one native result in tests. [attempt] is 0 for the first flock
/// and 1 for the warm retry.
typedef _NativeResultSeam = int Function(int attempt, int result);

/// A worker's admission result, handed back to the caller isolate.
///
/// [descriptor] is the new, owned descriptor; null with no [failure] is
/// LOCK_NB contention. [readings] is set only when the warm retry's reading
/// differed from the first one.
typedef _UnixLockAttempt = ({
  int? descriptor,
  FileSystemException? failure,
  ({int first, int second})? readings,
});

/// Only OwnedFileLock may retain or publish the returned native handle.
///
/// The first errno reading after a failed flock decides busy or error. A
/// reading that is not "busy" is checked once by a warm retry of the same
/// flock on the same descriptor, and the retry's outcome is used.
///
/// Invariant: the retry runs only when the first reading is not busy. It can
/// turn "error" into "busy", or into "acquired" only through `flock() == 0`.
/// A busy reading is never retried, so no misread turns "busy" into
/// "acquired" and two owners never hold the lock at once.
_UnixLockAttempt _tryOpenUnixOwnershipLock(
  String path, {
  _NativeResultSeam? errnoSeam,
  _NativeResultSeam? flockSeam,
}) {
  final api = _UnixLockApi.instance;
  // Fetched before any native call it explains; binding also warms the load.
  final errno = NativeErrno.bind(api.errnoLocation);
  final encoded = path.toNativeUtf8();
  late final int descriptor;
  var openError = 0;
  try {
    descriptor = api.open(encoded, api.openFlags);
    if (descriptor < 0) openError = errno.value;
  } finally {
    calloc.free(encoded);
  }
  if (descriptor < 0) {
    return (
      descriptor: null,
      failure: _failure('open', openError),
      readings: null,
    );
  }
  // Each successful open has an independent file description. errno is loaded
  // as the very next statement after each flock, before any branch or seam.
  var locked = api.flock(descriptor, _lockExclusiveNonBlocking);
  var reading = errno.value;
  if (flockSeam != null) locked = flockSeam(0, locked);
  if (errnoSeam != null) reading = errnoSeam(0, reading);
  if (locked == 0) {
    return (descriptor: descriptor, failure: null, readings: null);
  }
  final first = reading;
  ({int first, int second})? readings;
  if (first != api.busyError) {
    // Warm retry: every native path is compiled by now, and a failed flock
    // changes nothing. A non-busy first reading may be a misread.
    locked = api.flock(descriptor, _lockExclusiveNonBlocking);
    reading = errno.value;
    if (flockSeam != null) locked = flockSeam(1, locked);
    if (errnoSeam != null) reading = errnoSeam(1, reading);
    // 0 records that the retry acquired: there is no errno to read.
    final second = locked == 0 ? 0 : reading;
    if (second != first) readings = (first: first, second: second);
    if (locked == 0) {
      return (descriptor: descriptor, failure: null, readings: readings);
    }
  }
  // Labels only: this close's errno never decides busy or error.
  if (api.close(descriptor) != 0) {
    return (
      descriptor: null,
      failure: OwnedFileLockSettlementUnknown(errno.value),
      readings: readings,
    );
  }
  return (
    descriptor: null,
    failure: reading == api.busyError ? null : _failure('acquire', reading),
    readings: readings,
  );
}

/// A failed close must never be retried: the descriptor may already be reused.
void _closeUnixOwnershipLock(int descriptor) {
  final api = _UnixLockApi.instance;
  final errno = NativeErrno.bind(api.errnoLocation);
  if (api.close(descriptor) != 0) {
    throw OwnedFileLockSettlementUnknown(errno.value);
  }
}
