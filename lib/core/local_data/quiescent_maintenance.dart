// SPDX-License-Identifier: MIT
part of 'local_data_partition_controller.dart';

/// Reports committed state truthfully; maintenance never claims that a later
/// cleanup or rebuild failure rolled back an already committed mutation.
final class LocalDataMaintenanceResult {
  const LocalDataMaintenanceResult({
    required this.success,
    required this.committed,
    required this.rebuilt,
    this.errorCode,
  });
  final bool success;
  final bool committed;
  final bool rebuilt;
  final String? errorCode;
}

final class _MaintenanceProgress {
  bool quiesced = false;
  bool committed = false;
  bool closed = false;
  bool rebuilt = false;
  bool finalized = false;
}

Future<void> _executeQuiescentMaintenance({
  required _MaintenanceProgress progress,
  required void Function() requireCurrent,
  required Future<void> Function() quiesce,
  required Future<void> Function() mutate,
  required Future<void> Function() close,
  required Future<void> Function() rebuild,
  required Future<void> Function() finalize,
}) async {
  if (!progress.quiesced) {
    await quiesce();
    progress.quiesced = true;
    requireCurrent();
  }
  if (!progress.committed) {
    await mutate();
    progress.committed = true;
    requireCurrent();
  }
  if (!progress.closed) {
    await close();
    progress.closed = true;
    requireCurrent();
  }
  if (!progress.rebuilt) {
    await rebuild();
    progress.rebuilt = true;
    requireCurrent();
  }
  if (!progress.finalized) {
    await finalize();
    progress.finalized = true;
    requireCurrent();
  }
}

final _maintenanceZoneKey = Object();

final class _MaintenanceAuthority {
  _MaintenanceAuthority(this.identity, this.requireCurrent);
  final LocalDataIdentity identity;
  final void Function() requireCurrent;
  bool active = true;
}

/// Only callbacks owned by the serialized closed-partition operation may
/// finish its secure-store/byte phases. An unrelated caller cannot borrow the
/// switching state as write authority.
bool isQuiescentMaintenanceOwned(LocalDataIdentity identity) {
  final owner = Zone.current[_maintenanceZoneKey] as _MaintenanceAuthority?;
  if (owner == null || !owner.active || owner.identity != identity) {
    return false;
  }
  owner.requireCurrent();
  return true;
}

Future<T> _withQuiescentMaintenanceAuthority<T>(
  LocalDataIdentity identity,
  void Function() requireCurrent,
  Future<T> Function() action,
) async {
  final owner = _MaintenanceAuthority(identity, requireCurrent);
  try {
    return await runZoned(action, zoneValues: {_maintenanceZoneKey: owner});
  } finally {
    owner.active = false;
  }
}
