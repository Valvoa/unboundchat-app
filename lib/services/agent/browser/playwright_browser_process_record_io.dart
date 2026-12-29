part of 'playwright_browser_process.dart';

T _ownerScoped<T>(_OwnerState state, T Function() body) {
  final initial = state.descriptors.length;
  Object? primary;
  StackTrace? stack;
  T? result;
  try {
    result = body();
    // log-hygiene: ignore _ownerScoped rethrows after closing temporary descriptors; _run or _guarded reports it.
  } catch (error, trace) {
    primary = error;
    stack = trace;
  }
  while (state.descriptors.length > initial) {
    final fd = state.descriptors.removeLast();
    if (state.api.close(fd) != 0) {
      state.closeUnknown = true;
      primary ??= const FormatException('descriptor_close_unknown');
      stack ??= StackTrace.current;
    }
  }
  if (primary != null) Error.throwWithStackTrace(primary, stack!);
  return result as T;
}

int _ownerLedgerFd(_OwnerState state) {
  final fd = _ownerOpenDirectory(state.ledgerRoot!, state);
  final identity = _ownerStat(state.api, fd, '');
  if (!state.ledgerIdentity!.matches(identity) ||
      (identity.mode & 0xfff) != 0x1c0 ||
      identity.uid != state.api.geteuid()) {
    throw const FormatException('ledger_identity');
  }
  return fd;
}

void _ownerPrepareLedger(_OwnerState state, String root) =>
    _ownerScoped(state, () {
      final slash = root.lastIndexOf('/');
      final parent = _ownerOpenDirectory(root.substring(0, slash), state);
      final name = root.substring(slash + 1);
      final encoded = name.toNativeUtf8();
      try {
        if (state.api.mkdirat(parent, encoded, 0x1c0) != 0 &&
            state.api.errno().value != 17) {
          throw const FormatException('ledger_create');
        }
      } finally {
        calloc.free(encoded);
      }
      final fd = _ownerOpenAtDirectory(parent, name, state);
      final identity = _ownerStat(state.api, fd, '');
      if ((identity.mode & 0xfff) != 0x1c0 ||
          identity.uid != state.api.geteuid() ||
          identity.birth == null) {
        throw const FormatException('ledger_private_identity');
      }
      state.ledgerRoot = root;
      state.ledgerIdentity = identity;
      state.boot = _ownerReadPath(
        '/proc/sys/kernel/random/boot_id',
        state,
      ).trim();
      state.parentPid = pid;
      state.parentBirth = _ownerBirth(pid, state);
      final membership = _ownerReadPath('/proc/self/cgroup', state).trim();
      if (!membership.startsWith('0::/') || membership.contains('\n')) {
        throw const FormatException('membership');
      }
      // Resource selection belongs to create, immediately before durable
      // intent. The initial caller leaf is never a recovery locator.
      state.cgroupPath = null;
      state.stagePath = '$root/${state.stageName}';
      if (state.api.fsync(parent) != 0) {
        throw const FormatException('ledger_sync');
      }
    });

void _ownerCheckLedger(_OwnerState state) => _ownerScoped(state, () {
  _ownerLedgerFd(state);
});

Map<String, dynamic>? _ownerReadRecord(_OwnerState state, int slot) =>
    _ownerScoped(state, () {
      final root = _ownerLedgerFd(state);
      final encoded = 'slot-$slot.json'.toNativeUtf8();
      int fd;
      try {
        fd = state.api.openat(root, encoded, 0x20000 | 0x80000);
      } finally {
        calloc.free(encoded);
      }
      if (fd < 0) {
        if (state.api.errno().value == 2) return null;
        throw const FormatException('record_open');
      }
      state.descriptors.add(fd);
      final identity = _ownerStat(state.api, fd, '');
      if ((identity.mode & 0xf000) != 0x8000 ||
          (identity.mode & 0xfff) != 0x180 ||
          identity.uid != state.api.geteuid()) {
        throw const FormatException('record_type');
      }
      final buffer = calloc<Uint8>(8193);
      try {
        final count = state.api.read(fd, buffer, 8193);
        if (count <= 0 || count > 8192) {
          throw const FormatException('record_size');
        }
        Object? decoded;
        try {
          decoded = jsonDecode(utf8.decode(buffer.asTypedList(count)));
        } on FormatException {
          throw const FormatException('record_format');
        }
        if (decoded is! Map<String, dynamic>) {
          throw const FormatException('record_type');
        }
        // Validate even contended records before using their parent evidence.
        _ownerRestoreRecord(state, slot, decoded);
        return decoded;
      } finally {
        calloc.free(buffer);
      }
    });

void _ownerWriteRecord(
  _OwnerState state,
  int slot,
  Map<String, dynamic> record,
) => _ownerScoped(state, () {
  final bytes = utf8.encode(jsonEncode(record));
  if (bytes.length > 8192) throw const FormatException('record_size');
  final root = _ownerLedgerFd(state);
  final pending = 'slot-$slot.pending'.toNativeUtf8();
  final target = 'slot-$slot.json'.toNativeUtf8();
  final buffer = calloc<Uint8>(bytes.length);
  try {
    final fd = state.api.openatCreate(
      root,
      pending,
      1 | 0x40 | 0x200 | 0x20000 | 0x80000,
      0x180,
    );
    if (fd < 0) throw const FormatException('record_stage_open');
    state.descriptors.add(fd);
    final identity = _ownerStat(state.api, fd, '');
    if ((identity.mode & 0xf000) != 0x8000 ||
        (identity.mode & 0xfff) != 0x180 ||
        identity.uid != state.api.geteuid()) {
      throw const FormatException('record_stage_type');
    }
    buffer.asTypedList(bytes.length).setAll(0, bytes);
    var offset = 0;
    while (offset < bytes.length) {
      final count = state.api.write(fd, buffer + offset, bytes.length - offset);
      if (count <= 0) throw const FormatException('record_write');
      offset += count;
    }
    if (state.api.fsync(fd) != 0 ||
        state.api.renameat(root, pending, root, target) != 0 ||
        state.api.fsync(root) != 0) {
      throw const FormatException('record_sync');
    }
  } finally {
    calloc.free(pending);
    calloc.free(target);
    calloc.free(buffer);
  }
});
