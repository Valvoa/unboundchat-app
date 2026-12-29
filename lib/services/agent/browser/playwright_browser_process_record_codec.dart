part of 'playwright_browser_process.dart';

bool _ownerRecordClosed(_OwnerState state) =>
    state.released &&
    (!state.cgroupCreateIntent || state.cgroupRemoved) &&
    (!state.stageCreateIntent || state.stageRemoved) &&
    state.childEnded &&
    state.descriptors.isEmpty &&
    !state.closeUnknown;

Map<String, dynamic> _ownerRecord(_OwnerState state) => {
  'version': 2,
  'token': state.token,
  'slot': state.slot,
  'boot': state.boot,
  'parentPid': state.parentPid,
  'parentBirth': state.parentBirth,
  'root': _ownerIdentityRecord(state.ledgerIdentity),
  'cgroupPath': state.cgroupPath,
  'cgroup': _ownerIdentityRecord(state.cgroupIdentity),
  'stage': _ownerIdentityRecord(state.stageIdentity),
  'childPid': state.childBirth == null ? null : state.childPid,
  'childBirth': state.childBirth,
  'cgroupCreateIntent': state.cgroupCreateIntent,
  'stageCreateIntent': state.stageCreateIntent,
  'cgroupCreated': state.cgroupCreated,
  'stageCreated': state.stageCreated,
  'cgroupRemoved': state.cgroupRemoved,
  'stageRemoved': state.stageRemoved,
  'closed': _ownerRecordClosed(state),
};

Map<String, dynamic>? _ownerIdentityRecord(_OwnerIdentity? identity) =>
    identity == null
    ? null
    : {
        'device': identity.device,
        'inode': identity.inode,
        'mode': identity.mode,
        'uid': identity.uid,
        'birth': identity.birth,
      };

_OwnerIdentity? _ownerRecordedIdentity(Object? value) {
  if (value == null) return null;
  if (value is! Map ||
      value.length != 5 ||
      value['device'] is! int ||
      value['inode'] is! int ||
      value['mode'] is! int ||
      value['uid'] is! int ||
      (value['birth'] != null &&
          (value['birth'] is! String ||
              !RegExp(
                r'^-?[0-9]{1,20}:[0-9]{1,9}$',
              ).hasMatch(value['birth'] as String)))) {
    throw const FormatException('record_identity');
  }
  return _OwnerIdentity(
    value['device'] as int,
    value['inode'] as int,
    value['mode'] as int,
    value['uid'] as int,
    value['birth'] as String?,
  );
}

_OwnerState _ownerNewRecordState(_OwnerState current, int slot) =>
    _OwnerState(current.token)
      ..ledgerRoot = current.ledgerRoot
      ..ledgerIdentity = current.ledgerIdentity
      ..slot = slot
      ..boot = current.boot
      ..parentPid = current.parentPid
      ..parentBirth = current.parentBirth;

bool _ownerRecordIsCurrentParent(
  Map<String, dynamic> record,
  _OwnerState current,
) =>
    record['boot'] == current.boot &&
    record['parentPid'] == current.parentPid &&
    record['parentBirth'] == current.parentBirth;

_OwnerState _ownerRestoreRecord(
  _OwnerState current,
  int slot,
  Map<String, dynamic> record,
) {
  final legacy = record['version'] == 1;
  if ((legacy
          ? record.length != 17
          : record['version'] != 2 || record.length != 19) ||
      record['slot'] != slot ||
      record['token'] is! String ||
      !RegExp(r'^[a-f0-9]{32}$').hasMatch(record['token'] as String) ||
      record['boot'] is! String ||
      !RegExp(r'^[a-f0-9-]{36}$').hasMatch(record['boot'] as String) ||
      record['parentPid'] is! int ||
      (record['parentPid'] as int) <= 0 ||
      record['parentBirth'] is! String ||
      !RegExp(r'^[0-9]{1,20}$').hasMatch(record['parentBirth'] as String)) {
    throw const FormatException('record_envelope');
  }
  for (final key in [
    'cgroupCreated',
    'stageCreated',
    'cgroupRemoved',
    'stageRemoved',
    'closed',
  ]) {
    if (record[key] is! bool) throw const FormatException('record_flag');
  }
  if (!legacy &&
      (record['cgroupCreateIntent'] is! bool ||
          record['stageCreateIntent'] is! bool)) {
    throw const FormatException('record_creation_intent');
  }
  // Old ambiguous records, even marked closed, may still name the caller leaf while an unknown
  // resource exists under a selected ancestor. Never infer absence from that
  // obsolete locator or manufacture a reusable slot.
  if (legacy &&
      (record['cgroupCreated'] != true ||
          record['stageCreated'] != true ||
          record['cgroup'] == null ||
          record['stage'] == null)) {
    throw const FormatException('record_legacy_creation_unknown');
  }
  final state = _OwnerState(record['token'] as String)
    ..ledgerRoot = current.ledgerRoot
    ..ledgerIdentity = _ownerRecordedIdentity(record['root'])
    ..slot = slot
    ..boot = record['boot'] as String
    ..parentPid = record['parentPid'] as int
    ..parentBirth = record['parentBirth'] as String
    ..cgroupIdentity = _ownerRecordedIdentity(record['cgroup'])
    ..stageIdentity = _ownerRecordedIdentity(record['stage'])
    ..cgroupCreateIntent = legacy
        ? record['cgroupCreated'] as bool
        : record['cgroupCreateIntent'] as bool
    ..stageCreateIntent = legacy
        ? record['stageCreated'] as bool
        : record['stageCreateIntent'] as bool
    ..cgroupCreated = record['cgroupCreated'] as bool
    ..stageCreated = record['stageCreated'] as bool
    ..cgroupRemoved = record['cgroupRemoved'] as bool
    ..stageRemoved = record['stageRemoved'] as bool
    ..released = record['closed'] as bool;
  // Re-derive completion from the saved removal flags instead of trusting the
  // `closed` bit alone, so an inconsistent record keeps the strict restore.
  state.completedRecord = !legacy && _ownerRecordClosed(state);
  if (state.ledgerIdentity == null ||
      !current.ledgerIdentity!.matches(state.ledgerIdentity!)) {
    throw const FormatException('record_root');
  }
  final path = record['cgroupPath'];
  if (path != null &&
      (path is! String ||
          path.length > 4096 ||
          !path.startsWith('/sys/fs/cgroup/') ||
          !path.endsWith('/${state.cgroupName}') ||
          path.split('/').any((part) => part == '.' || part == '..'))) {
    throw const FormatException('record_cgroup_path');
  }
  state.cgroupPath = path as String?;
  state.stagePath = '${current.ledgerRoot}/${state.stageName}';
  final pid = record['childPid'];
  final birth = record['childBirth'];
  if ((pid == null) != (birth == null) ||
      (pid != null &&
          (pid is! int ||
              pid <= 0 ||
              birth is! String ||
              !RegExp(r'^[0-9]{1,20}$').hasMatch(birth)))) {
    throw const FormatException('record_child');
  }
  state.childPid = pid as int?;
  state.childBirth = birth as String?;
  if ((state.cgroupCreateIntent && state.cgroupPath == null) ||
      (state.cgroupCreated && !state.cgroupCreateIntent) ||
      (state.stageCreated && !state.stageCreateIntent) ||
      (state.stageCreateIntent && !state.cgroupCreated) ||
      (state.released &&
          ((state.cgroupCreateIntent && !state.cgroupRemoved) ||
              (state.stageCreateIntent && !state.stageRemoved))) ||
      (state.cgroupCreated &&
          (state.cgroupPath == null || state.cgroupIdentity == null)) ||
      (state.stageCreated &&
          (state.stageIdentity == null ||
              state.stageIdentity!.birth == null))) {
    throw const FormatException('record_resource');
  }
  return state;
}
