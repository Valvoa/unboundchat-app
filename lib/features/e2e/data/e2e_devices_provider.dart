// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/local_data/local_data_identity.dart';
import '../../../core/local_data/local_data_partition_controller.dart';
import '../../../core/errors/exceptions.dart';
import '../../../services/e2e/protocol/protocol.dart';
import '../../../services/hermes/hermes_e2e_devices.dart';
import '../../../services/hermes/hermes_e2e_runtime.dart';
import '../application/devices_controller.dart';
import 'e2e_runtime_provider.dart';
import 'e2e_gateway_providers.dart';
import 'add_code_availability_provider.dart';

/// Protected reads belong to the partition, including reads already admitted
/// when a Devices route leaves. Screen disposal must not revoke their stores.
final e2eDeviceReadOwnerProvider = Provider.family<HermesE2eDevices, String>((
  ref,
  binding,
) {
  final identity = ref.watch(localDataIdentityProvider);
  var active = true;
  void requireCurrent() {
    if (!active ||
        !ref.mounted ||
        ref.read(localDataIdentityProvider) != identity ||
        ref.read(localDataPartitionAccessProvider) !=
            LocalDataPartitionAccess.ready) {
      throw const HermesRuntimeNotReadyException(
        LocalDataWorkAdmissionException(),
      );
    }
  }

  final store = SecureProtocolStore(
    identity: identity,
    binding: binding,
    requireCurrent: requireCurrent,
  );
  final keys = BindingKeys(
    SecureProtocolStore(
      identity: identity,
      binding: binding,
      record: ProtocolRecord.authority,
      requireCurrent: requireCurrent,
    ),
  );
  ref.onDispose(() => active = false);
  final local = HermesE2eDevices(
    store: store,
    keys: keys,
    gateway: () async {
      requireCurrent();
      final runtime = await ref.read(hermesE2eRuntimeProvider.future);
      requireCurrent();
      return runtime.gateway(binding);
    },
    commitAndReconnect: (body) async => (await ref.read(
      hermesE2eRuntimeProvider.future,
    )).commitMembership(binding, body),
  );
  // A replacement enrollment advances the protected generation. Ordinary
  // route refreshes/reopens keep these admitted read handles alive.
  ref.listen(hermesE2eGatewaysProvider, (_, _) {
    if (!local.store.isCurrentGeneration) ref.invalidateSelf();
  });
  return local;
});

/// Signed membership remains readable when display metadata is unavailable.
final _deviceActionsProvider = Provider.family<E2eDeviceActions, String>((
  ref,
  binding,
) {
  final identity = ref.watch(localDataIdentityProvider);
  final local = ref.watch(e2eDeviceReadOwnerProvider(binding));
  void requireCurrent() {
    if (!ref.mounted ||
        ref.read(localDataIdentityProvider) != identity ||
        ref.read(localDataPartitionAccessProvider) !=
            LocalDataPartitionAccess.ready) {
      throw const HermesRuntimeNotReadyException(
        LocalDataWorkAdmissionException(),
      );
    }
  }

  return _RuntimeDeviceActions(local, () async {
    requireCurrent();
    final runtime = await ref.read(hermesE2eRuntimeProvider.future);
    requireCurrent();
    // Once admitted, mutation/cleanup belongs to the foreground runtime,
    // not the screen's disposable secure-store handles.
    return runtime.devices(binding);
  });
});

final e2eDevicesControllerProvider =
    NotifierProvider.family<E2eDevicesController, E2eDevicesState, String>(
      (binding) => E2eDevicesController(
        (ref) => ref.watch(_deviceActionsProvider(binding)),
        onAuthorityChanged: (ref) {
          if (ref.mounted) {
            refreshAddCodeAvailability(ref, binding, authorityChanged: true);
          }
        },
        onRefreshAvailability: (ref) {
          if (ref.mounted) refreshAddCodeAvailability(ref, binding);
        },
      ),
    );

final class _RuntimeDeviceActions
    implements
        E2eDeviceActions,
        E2eTrustedDeviceActions,
        E2eDeviceProfileActions {
  _RuntimeDeviceActions(this.local, this.runtime);
  final HermesE2eDevices local;
  final Future<E2eDeviceActions> Function() runtime;

  @override
  Future<E2eAddAuthority> authority() => local.authority();
  @override
  Stream<void> get authorityChanges => local.authorityChanges;

  @override
  Future<List<E2eDeviceRow>> load() => local.load();
  @override
  Future<void> refreshProfiles() => local.refreshProfiles();
  @override
  Future<bool> cancellationPending() => local.cancellationPending();
  @override
  Future<E2eDeviceChange> revoke(String endpoint) async =>
      (await runtime()).revoke(endpoint);
  @override
  Future<bool> closeOffer() async =>
      ((await runtime()) as E2eTrustedDeviceActions).closeOffer();
}
