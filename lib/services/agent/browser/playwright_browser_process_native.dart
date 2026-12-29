part of 'playwright_browser_process.dart';

String _ownerResourceParent(String current, _OwnerState state) {
  // A populated app leaf cannot enable domain controllers. Select an already
  // delegated, user-owned ancestor; only our UUID child is ever changed.
  for (var depth = 0; depth < 16 && current != '/'; depth++) {
    final path = '/sys/fs/cgroup$current';
    final directory = _ownerOpenDirectory(path, state);
    if (_ownerStat(state.api, directory, '').uid != state.api.geteuid()) break;
    final controls = _ownerReadPath(
      '$path/cgroup.subtree_control',
      state,
    ).trim().split(RegExp(r'\s+'));
    if (controls.contains('memory') && controls.contains('pids')) {
      return current;
    }
    final slash = current.lastIndexOf('/');
    current = slash == 0 ? '/' : current.substring(0, slash);
  }
  throw const FormatException('resource_delegation_required');
}

void _ownerCheckStage(_OwnerState state) {
  final identity = state.stageIdentity;
  if (identity == null ||
      state.stageDescriptor == null ||
      !identity.matches(_ownerStat(state.api, state.stageDescriptor!, '')) ||
      !identity.matches(
        _ownerStat(state.api, state.stageParent!, state.stageName),
      )) {
    throw const FormatException('stage_identity');
  }
}

void _ownerCheckCgroup(_OwnerState state) {
  final identity = state.cgroupIdentity;
  if (identity == null ||
      state.cgroupDescriptor == null ||
      !identity.matches(_ownerStat(state.api, state.cgroupDescriptor!, '')) ||
      !identity.matches(
        _ownerStat(state.api, state.cgroupParent!, state.cgroupName),
      )) {
    throw const FormatException('cgroup_identity');
  }
}

void _ownerCheck(_OwnerState state) {
  _ownerCheckCgroup(state);
  if (state.stageCreated && !state.stageRemoved) _ownerCheckStage(state);
}

bool _ownerEmpty(_OwnerState state) {
  final lines = _ownerReadControl(state, 'cgroup.events').split('\n');
  if (lines.contains('populated 0')) return true;
  if (lines.contains('populated 1')) return false;
  throw const FormatException('populated_receipt');
}

String _ownerBirth(int pid, _OwnerState state) {
  final stat = _ownerReadPath('/proc/$pid/stat', state);
  final end = stat.lastIndexOf(')');
  final fields = stat.substring(end + 2).trim().split(' ');
  if (end < 0 || fields.length < 20 || fields[0] == 'Z') {
    throw const FormatException('child_exited');
  }
  return fields[19];
}

String _ownerReadPath(String path, _OwnerState state) => _ownerScoped(
  state,
  () {
    final api = state.api;
    final encoded = path.toNativeUtf8();
    int fd;
    try {
      fd = api.openat(-100, encoded, 0x20000 | 0x80000);
    } finally {
      calloc.free(encoded);
    }
    if (fd < 0) {
      throw FileSystemException(
        'Browser process evidence open failed',
        null,
        OSError('Native evidence open', api.errno().value),
      );
    }
    state.descriptors.add(fd);
    final buffer = calloc<Uint8>(8193);
    try {
      final count = api.read(fd, buffer, 8193);
      if (count < 0 || count > 8192) throw const FormatException('read_limit');
      return utf8.decode(buffer.asTypedList(count));
    } finally {
      calloc.free(buffer);
    }
  },
);

int _ownerOpenDirectory(String path, _OwnerState state) {
  if (!path.startsWith('/') || path.contains('\u0000')) {
    throw const FormatException('path');
  }
  final components = path.split('/').where((part) => part.isNotEmpty).toList();
  if (components.length > 32 ||
      components.any((part) => part == '.' || part == '..')) {
    throw const FormatException('path');
  }
  var fd = _ownerOpenAtDirectory(-100, '/', state);
  for (final component in components) {
    fd = _ownerOpenAtDirectory(fd, component, state);
  }
  return fd;
}

int _ownerOpenAtDirectory(int parent, String name, _OwnerState state) {
  final encoded = name.toNativeUtf8();
  try {
    final fd = state.api.openat(parent, encoded, 0x10000 | 0x20000 | 0x80000);
    if (fd < 0) {
      throw FileSystemException(
        'Browser directory open failed',
        null,
        OSError('Native directory open', state.api.errno().value),
      );
    }
    state.descriptors.add(fd);
    final identity = _ownerStat(state.api, fd, '');
    if ((identity.mode & 0xf000) != 0x4000) {
      throw const FormatException('directory_type');
    }
    return fd;
  } finally {
    calloc.free(encoded);
  }
}

void _ownerMkdir(_OwnerApi api, int parent, String name) {
  final encoded = name.toNativeUtf8();
  try {
    if (api.mkdirat(parent, encoded, 0x1c0) != 0) {
      throw const FormatException('directory_create');
    }
  } finally {
    calloc.free(encoded);
  }
}

void _ownerUnlink(_OwnerApi api, int parent, String name, int flags) {
  final encoded = name.toNativeUtf8();
  try {
    if (api.unlinkat(parent, encoded, flags) != 0) {
      throw const FormatException('directory_remove');
    }
  } finally {
    calloc.free(encoded);
  }
}

_OwnerIdentity _ownerStat(_OwnerApi api, int parent, String name) {
  // Fixed Linux UAPI struct statx: 256 bytes, independent of libc stat ABI.
  // TYPE/MODE at 28; INO at 32; device major/minor at 136/140.
  final buffer = calloc<Uint8>(256);
  final encoded = name.toNativeUtf8();
  try {
    if (api.statx(
          parent,
          encoded,
          0x100 | (name.isEmpty ? 0x1000 : 0),
          0x90b,
          buffer,
        ) !=
        0) {
      throw FileSystemException(
        'Browser identity failed',
        null,
        OSError('Native identity', api.errno().value),
      );
    }
    final bytes = ByteData.sublistView(buffer.asTypedList(256));
    if ((bytes.getUint32(0, Endian.host) & 0x103) != 0x103) {
      throw const FormatException('identity_mask');
    }
    final major = bytes.getUint32(136, Endian.host);
    final minor = bytes.getUint32(140, Endian.host);
    final device =
        ((major & 0xfff) << 8) |
        (minor & 0xff) |
        ((minor & ~0xff) << 12) |
        ((major & ~0xfff) << 32);
    return _OwnerIdentity(
      device,
      bytes.getUint64(32, Endian.host),
      bytes.getUint16(28, Endian.host),
      bytes.getUint32(20, Endian.host),
      (bytes.getUint32(0, Endian.host) & 0x800) == 0
          ? null
          : '${bytes.getInt64(80, Endian.host)}:${bytes.getUint32(88, Endian.host)}',
    );
  } finally {
    calloc.free(encoded);
    calloc.free(buffer);
  }
}

String _ownerReadControl(_OwnerState state, String name) =>
    _ownerControl(state, name, null)!;
void _ownerWriteControl(_OwnerState state, String name, String value) =>
    _ownerControl(state, name, value);

String? _ownerControl(_OwnerState state, String name, String? value) {
  _ownerCheckCgroup(state);
  final api = state.api;
  final encoded = name.toNativeUtf8();
  final buffer = calloc<Uint8>(8193);
  var fd = -1;
  String? result;
  Object? primary;
  StackTrace? stack;
  try {
    fd = api.openat(
      state.cgroupDescriptor!,
      encoded,
      0x20000 | 0x80000 | (value == null ? 0 : 1),
    );
    if (fd < 0) throw const FormatException('control_open');
    if (value != null) {
      final bytes = utf8.encode(value);
      buffer.asTypedList(bytes.length).setAll(0, bytes);
      if (api.write(fd, buffer, bytes.length) != bytes.length) {
        throw const FormatException('control_write');
      }
    } else {
      final count = api.read(fd, buffer, 8193);
      if (count < 0 || count > 8192) {
        throw const FormatException('control_read');
      }
      result = utf8.decode(buffer.asTypedList(count));
    }
    // log-hygiene: ignore _run reports the original content-free error after the control descriptor settles and this owner rethrows it.
  } catch (error, trace) {
    primary = error;
    stack = trace;
  } finally {
    if (fd >= 0 && api.close(fd) != 0) {
      state.closeUnknown = true;
      const error = FormatException('control_close_unknown');
      _reportOwnerRecordFailure('control_close', error);
      primary ??= error;
      stack ??= StackTrace.current;
    }
    calloc.free(encoded);
    calloc.free(buffer);
  }
  if (primary != null) Error.throwWithStackTrace(primary, stack!);
  return result;
}

// A failed restore retains its exact native descriptors. Reconstruct only the
// missing resources on retry; a closed/unknown numeric field is not authority.
bool _ownerTracksDescriptor(_OwnerState state, int? descriptor) =>
    descriptor != null && state.descriptors.contains(descriptor);

_OwnerIdentity? _ownerStatOrAbsent(_OwnerApi api, int parent, String name) {
  try {
    return _ownerStat(api, parent, name);
  } on FileSystemException catch (error) {
    if (error.osError?.errorCode == 2) return null;
    rethrow;
  }
}

void _ownerKill(_OwnerState state) {
  Object? primary;
  StackTrace? trace;
  try {
    _ownerKillChild(state);
    // log-hygiene: ignore _ownerKill rethrows after cgroup cleanup; _run reports the content-free diagnostic.
  } catch (error, stack) {
    primary = error;
    trace = stack;
  }
  try {
    if (!state.cgroupCreated || state.cgroupRemoved) {
      state.empty = _ownerChildEnded(state);
    } else {
      _ownerCheckCgroup(state);
      _ownerWriteControl(state, 'cgroup.kill', '1');
      state.empty = _ownerEmpty(state) && _ownerChildEnded(state);
    }
    // log-hygiene: ignore _ownerKill reports a secondary failure or rethrows it for _run to report.
  } catch (error, stack) {
    if (primary != null) _reportOwnerRecordFailure('cgroup_kill', error);
    primary ??= error;
    trace ??= stack;
  }
  if (primary != null) Error.throwWithStackTrace(primary, trace!);
}

/// Linux x64 glibc dirent layout is pinned to bits/dirent.h: two 8-byte
/// inode/offset fields, reclen at 16, type at 18, name at 19. Read only the
/// actual record length, including its bounded NUL, never sizeof(dirent).
List<String> _ownerStageNames(_OwnerState state) => _ownerScoped(state, () {
  if (state.closeUnknown) {
    throw const FormatException('descriptor_close_unknown');
  }
  final api = state.api;
  // F_DUPFD_CLOEXEC: the DIR stream owns this duplicate, never the stage FD.
  final duplicate = api.fcntl(state.stageDescriptor!, 1030, 0);
  if (duplicate < 0) throw const FormatException('stage_directory_duplicate');
  state.descriptors.add(duplicate);
  final directory = api.fdopendir(duplicate);
  if (directory == nullptr) {
    throw const FormatException('stage_directory_open');
  }
  state.descriptors.removeLast(); // Ownership moved to this exact DIR stream.
  final names = <String>[];
  Object? primary;
  StackTrace? stack;
  try {
    // dup shares the directory offset. Every retained-owner retry starts at the
    // beginning, rather than reusing a prior overflow/refusal's advanced cursor.
    api.rewinddir(directory);
    while (true) {
      api.errno().value = 0;
      final entry = api.readdir(directory);
      if (entry == nullptr) {
        if (api.errno().value != 0) {
          throw const FormatException('stage_directory_read');
        }
        break;
      }
      final length = (entry + 16).cast<Uint16>().value;
      if (length < 20 || length > 280) {
        throw const FormatException('stage_directory_record');
      }
      final maximum = min(length - 19, 256);
      final bytes = (entry + 19).asTypedList(maximum);
      final end = bytes.indexOf(0);
      if (end < 0) throw const FormatException('stage_directory_name');
      if ((end == 1 && bytes[0] == 46) ||
          (end == 2 && bytes[0] == 46 && bytes[1] == 46)) {
        continue;
      }
      if (end != 36 ||
          bytes
              .take(end)
              .any(
                (byte) =>
                    byte != 45 &&
                    !(byte >= 48 && byte <= 57) &&
                    !(byte >= 97 && byte <= 102),
              )) {
        throw const FormatException('stage_entries');
      }
      final name = String.fromCharCodes(bytes.take(end));
      if ((_ownerStat(state.api, state.stageDescriptor!, name).mode & 0xf000) !=
          0x8000) {
        throw const FormatException('stage_entries');
      }
      names.add(name);
      if (names.length > 32) throw const FormatException('stage_entries');
    }
    // log-hygiene: ignore _run reports the original content-free error after this owner joins closedir and rethrows it.
  } catch (error, trace) {
    primary = error;
    stack = trace;
  }
  if (api.closedir(directory) != 0) {
    state.closeUnknown = true;
    const error = FormatException('stage_directory_close_unknown');
    _reportOwnerRecordFailure('stage_directory_close', error);
    primary ??= error;
    stack ??= StackTrace.current;
  }
  if (primary != null) Error.throwWithStackTrace(primary, stack!);
  return names;
});

final class _OwnerApi {
  _OwnerApi(DynamicLibrary library)
    : openat = library
          .lookupFunction<
            Int Function(Int, Pointer<Utf8>, Int),
            int Function(int, Pointer<Utf8>, int)
          >('openat'),
      mkdirat = library
          .lookupFunction<
            Int Function(Int, Pointer<Utf8>, Uint32),
            int Function(int, Pointer<Utf8>, int)
          >('mkdirat'),
      unlinkat = library
          .lookupFunction<
            Int Function(Int, Pointer<Utf8>, Int),
            int Function(int, Pointer<Utf8>, int)
          >('unlinkat'),
      statx = library
          .lookupFunction<
            Int Function(Int, Pointer<Utf8>, Int, Uint32, Pointer<Uint8>),
            int Function(int, Pointer<Utf8>, int, int, Pointer<Uint8>)
          >('statx'),
      read = library
          .lookupFunction<
            IntPtr Function(Int, Pointer<Uint8>, UintPtr),
            int Function(int, Pointer<Uint8>, int)
          >('read'),
      write = library
          .lookupFunction<
            IntPtr Function(Int, Pointer<Uint8>, UintPtr),
            int Function(int, Pointer<Uint8>, int)
          >('write'),
      openatCreate = library
          .lookupFunction<
            Int Function(Int, Pointer<Utf8>, Int, Uint32),
            int Function(int, Pointer<Utf8>, int, int)
          >('openat'),
      renameat = library
          .lookupFunction<
            Int Function(Int, Pointer<Utf8>, Int, Pointer<Utf8>),
            int Function(int, Pointer<Utf8>, int, Pointer<Utf8>)
          >('renameat'),
      fsync = library.lookupFunction<Int Function(Int), int Function(int)>(
        'fsync',
      ),
      geteuid = library.lookupFunction<Uint32 Function(), int Function()>(
        'geteuid',
      ),
      errno = library
          .lookupFunction<Pointer<Int> Function(), Pointer<Int> Function()>(
            '__errno_location',
          ),
      pidfdOpen = library
          .lookupFunction<
            IntPtr Function(IntPtr, Int, Uint32),
            int Function(int, int, int)
          >('syscall'),
      pidfdSignal = library
          .lookupFunction<
            IntPtr Function(IntPtr, Int, Int, Pointer<Void>, Uint32),
            int Function(int, int, int, Pointer<Void>, int)
          >('syscall'),
      poll = library
          .lookupFunction<
            Int Function(Pointer<Uint8>, UintPtr, Int),
            int Function(Pointer<Uint8>, int, int)
          >('poll'),
      fcntl = library
          .lookupFunction<
            Int Function(Int, Int, Int),
            int Function(int, int, int)
          >('fcntl'),
      fdopendir = library
          .lookupFunction<
            Pointer<Void> Function(Int),
            Pointer<Void> Function(int)
          >('fdopendir'),
      readdir = library
          .lookupFunction<
            Pointer<Uint8> Function(Pointer<Void>),
            Pointer<Uint8> Function(Pointer<Void>)
          >('readdir'),
      rewinddir = library
          .lookupFunction<
            Void Function(Pointer<Void>),
            void Function(Pointer<Void>)
          >('rewinddir'),
      closedir = library
          .lookupFunction<
            Int Function(Pointer<Void>),
            int Function(Pointer<Void>)
          >('closedir'),
      close = library.lookupFunction<Int Function(Int), int Function(int)>(
        'close',
      );
  final int Function(int, Pointer<Utf8>, int) openat;
  final int Function(int, Pointer<Utf8>, int, int) openatCreate;
  final int Function(int, Pointer<Utf8>, int, Pointer<Utf8>) renameat;
  final int Function(int) fsync;
  final int Function() geteuid;
  final Pointer<Int> Function() errno;
  final int Function(int, int, int) pidfdOpen;
  final int Function(int, int, int, Pointer<Void>, int) pidfdSignal;
  final int Function(Pointer<Uint8>, int, int) poll;
  final int Function(int, Pointer<Utf8>, int) mkdirat;
  final int Function(int, Pointer<Utf8>, int) unlinkat;
  final int Function(int, Pointer<Utf8>, int, int, Pointer<Uint8>) statx;
  final int Function(int, Pointer<Uint8>, int) read;
  final int Function(int, Pointer<Uint8>, int) write;
  final int Function(int, int, int) fcntl;
  final Pointer<Void> Function(int) fdopendir;
  final Pointer<Uint8> Function(Pointer<Void>) readdir;
  final void Function(Pointer<Void>) rewinddir;
  final int Function(Pointer<Void>) closedir;
  final int Function(int) close;
}
