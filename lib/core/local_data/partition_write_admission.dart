// SPDX-License-Identifier: MIT
import 'dart:async';

import 'local_data_identity.dart';
import 'local_data_partition_controller.dart';

/// Captured writer authority retained through row commit and owned side effects.
/// Unbound instances are for explicit isolated test databases only.
final class PartitionWriteAdmission {
  PartitionWriteAdmission({required this.identity, required this.barrier})
    : generation = barrier?.graphGeneration;

  final LocalDataIdentity identity;
  final LocalDataWorkAdmissionBarrier? barrier;
  final int? generation;
  static final _zoneKey = Object();

  Future<T> run<T>(Future<T> Function() action) async {
    final gate = barrier;
    if (gate == null) return action();
    final inherited = Zone.current[_zoneKey] as _WriteScope?;
    if (inherited != null && !inherited.active) {
      throw const LocalDataWorkAdmissionException();
    }
    late final _WriteOwners owners;
    if (inherited != null && identical(inherited.owner, this)) {
      owners = inherited.owners;
    } else {
      gate.requireGeneration(identity, generation!);
      owners = _WriteOwners(gate.acquire(identity));
    }
    owners.count++;
    final scope = _WriteScope(this, owners);
    try {
      return await runZoned(action, zoneValues: {_zoneKey: scope});
    } finally {
      scope.active = false;
      owners.count--;
      if (owners.count == 0) owners.lease.release();
    }
  }
}

final class _WriteScope {
  _WriteScope(this.owner, this.owners);
  final PartitionWriteAdmission owner;
  final _WriteOwners owners;
  bool active = true;
}

final class _WriteOwners {
  _WriteOwners(this.lease);
  final LocalDataWorkAdmissionLease lease;
  int count = 0;
}
