part of 'playwright_browser_process.dart';

void _ownerKillChild(_OwnerState state) {
  if (!state.childPinned || state.childDescriptor == null || state.childEnded) {
    return;
  }
  final api = state.api;
  // Linux x64 UAPI: __NR_pidfd_send_signal=424. The retained descriptor, not a
  // recyclable PID or process group, identifies an unenrolled startup child.
  if (api.pidfdSignal(424, state.childDescriptor!, 9, nullptr, 0) != 0 &&
      api.errno().value != 3) {
    throw const FormatException('pidfd_signal');
  }
  state.childEnded = _ownerChildEnded(state);
}

bool _ownerChildEnded(_OwnerState state) {
  if (state.childEnded || !state.childPinned) return true;
  final buffer = calloc<Uint8>(8);
  try {
    final data = ByteData.sublistView(buffer.asTypedList(8));
    data.setInt32(0, state.childDescriptor!, Endian.host);
    data.setInt16(4, 1, Endian.host); // POLLIN: actual task termination.
    final count = _ownerPollPidfd(state.api, buffer);
    if (count < 0 || (data.getInt16(6, Endian.host) & 0x28) != 0) {
      throw const FormatException('pidfd_poll');
    }
    state.childEnded = count > 0 && (data.getInt16(6, Endian.host) & 0x11) != 0;
    return state.childEnded;
  } finally {
    calloc.free(buffer);
  }
}

bool _ownerParentLive(_OwnerState state) => _ownerScoped(state, () {
  final api = state.api;
  final parent = state.parentPid!;
  String before;
  try {
    before = _ownerProcessBirth(parent, state);
  } on FileSystemException catch (error) {
    if (error.osError?.errorCode == 2) return false;
    rethrow;
  }
  if (before != state.parentBirth) return false;
  final fd = api.pidfdOpen(434, parent, 0);
  if (fd < 0) {
    if (api.errno().value == 3) return false;
    throw const FormatException('parent_pidfd');
  }
  state.descriptors.add(fd);
  final after = _ownerProcessBirth(parent, state);
  if (after != before) throw const FormatException('parent_replaced');
  final buffer = calloc<Uint8>(8);
  try {
    final data = ByteData.sublistView(buffer.asTypedList(8));
    data.setInt32(0, fd, Endian.host);
    data.setInt16(4, 1, Endian.host);
    final count = _ownerPollPidfd(api, buffer);
    if (count < 0 || (data.getInt16(6, Endian.host) & 0x28) != 0) {
      throw const FormatException('parent_poll');
    }
    return count == 0 || (data.getInt16(6, Endian.host) & 0x11) == 0;
  } finally {
    calloc.free(buffer);
  }
});

// Even a zero-timeout poll can be interrupted by the VM's sampling signal.
// Retry only EINTR against the same retained descriptor. The fixed attempt
// limit keeps a signal storm bounded; other failures still retain ownership.
int _ownerPollPidfd(_OwnerApi api, Pointer<Uint8> buffer) {
  for (var attempt = 0; attempt < 8; attempt++) {
    final count = api.poll(buffer, 1, 0);
    if (count >= 0 || api.errno().value != 4) return count;
  }
  return -1;
}

String _ownerProcessBirth(int target, _OwnerState state) {
  final stat = _ownerReadPath('/proc/$target/stat', state);
  final end = stat.lastIndexOf(')');
  if (end < 0) throw const FormatException('process_stat');
  final fields = stat.substring(end + 2).trim().split(' ');
  if (fields.length < 20 || !RegExp(r'^[0-9]{1,20}$').hasMatch(fields[19])) {
    throw const FormatException('process_birth');
  }
  return fields[19];
}
