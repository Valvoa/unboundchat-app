// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/database/database.dart';
import '../../core/database/database_provider.dart';
import '../../core/database/tables.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../features/e2e/data/e2e_gateway_providers.dart';
import '../../features/e2e/data/e2e_runtime_provider.dart';
import 'e2e_binding_removal.dart';
import 'e2e_departure.dart';
import 'e2e_binding_removal_mailbox.dart';
import 'e2e_push_registration.dart';
import 'protocol/protocol.dart';
import '../hermes/hermes_e2e_mailbox.dart';

/// One removal owner per local partition, shared by Delete and future device UI.
final e2eBindingRemovalProvider = Provider<E2eBindingRemoval>((ref) {
  final identity = ref.watch(localDataIdentityProvider);
  final store = ref.watch(hermesE2eGatewayStoreProvider);
  final db = ref.watch(databaseProvider);
  var active = true;
  ref.onDispose(() => active = false);
  void current() {
    if (!active ||
        !ref.mounted ||
        ref.read(localDataIdentityProvider) != identity ||
        ref.read(localDataPartitionAccessProvider) !=
            LocalDataPartitionAccess.ready) {
      throw StateError('Binding removal owner unavailable');
    }
  }

  final departure = E2eDeparture(
    journal: SecureProtocolStore.departures(
      identity: identity,
      requireCurrent: current,
    ),
    storeFor: (binding) => SecureProtocolStore(
      identity: identity,
      binding: binding,
      requireCurrent: current,
    ),
    connect:
        ({
          required url,
          required binding,
          required endpoint,
          required sign,
          required epoch,
          required routing,
          pairId,
          now,
        }) => ref.read(hermesE2eMailboxConnectorProvider)(
          url: url,
          binding: binding,
          endpoint: endpoint,
          sign: sign,
          epoch: epoch,
          routing: routing,
        ),
    eraseLocal: store.removeBinding,
  );
  ref.onDispose(departure.close);
  return E2eBindingRemoval(
    departure: departure,
    store: store,
    protocolStoreFor: (binding) => SecureProtocolStore(
      identity: identity,
      binding: binding,
      requireCurrent: current,
    ),
    requireCurrent: current,
    stopBinding: (binding) async {
      final runtime = ref.read(hermesE2eRuntimeOwnerProvider);
      current();
      await runtime.stopBinding(binding);
      current();
      // As in legacy revoke, retain conversations and transcripts but refuse
      // sends. Persist this before erasure so a crash cannot leave a sendable
      // saved row whose protected binding is already gone.
      await (db.update(
        db.hermesGatewayAccounts,
      )..where((g) => g.gatewayId.equals(binding))).write(
        const HermesGatewayAccountsCompanion(
          availability: Value(HermesGatewayAvailability.unavailable),
        ),
      );
    },
    deleteHostedMailbox: (binding) async {
      current();
      final route = protocolMap((await store.gateways())[binding]);
      if (route['routing'] != 'hosted') return false;
      final state = SecureProtocolStore(
        identity: identity,
        binding: binding,
        requireCurrent: current,
      );
      final keys = BindingKeys(
        SecureProtocolStore(
          identity: identity,
          binding: binding,
          record: ProtocolRecord.authority,
          requireCurrent: current,
        ),
      );
      return E2eBindingMailboxDeletion(
        store: state,
        keys: keys,
        requireCurrent: current,
        connect: () async {
          current();
          final snapshot = await state.readSnapshot();
          final list = protocolMap(snapshot['list']);
          await keys.activate(list, snapshot['owner'] as String);
          final device = await keys.publicDevice();
          current();
          return ref.read(hermesE2eMailboxConnectorProvider)(
            url: route['url'] as String,
            binding: binding,
            endpoint: device['id'] as String,
            sign: keys.sign,
            epoch: list['body']['epoch'] as int,
            routing: route['routing'] as String,
          );
        },
      ).delete();
    },
    clearPushTarget: (binding) async {
      Future<HermesMailboxSession> connect() async {
        current();
        final route = protocolMap((await store.gateways())[binding]);
        final state = await SecureProtocolStore(
          identity: identity,
          binding: binding,
          requireCurrent: current,
        ).readSnapshot();
        final keys = BindingKeys(
          SecureProtocolStore(
            identity: identity,
            binding: binding,
            record: ProtocolRecord.authority,
            requireCurrent: current,
          ),
        );
        final list = protocolMap(state['list']);
        await keys.activate(list, state['owner'] as String);
        final device = await keys.publicDevice();
        current();
        return ref.read(hermesE2eMailboxConnectorProvider)(
          url: route['url'] as String,
          binding: binding,
          endpoint: device['id'] as String,
          sign: keys.sign,
          epoch: list['body']['epoch'] as int,
          routing: route['routing'] as String,
        );
      }

      final push = ref.read(e2ePushRegistrationProvider);
      if (push != null) {
        await push.removeBinding(binding, connect: connect);
      } else {
        await E2ePushRegistration.clearDeviceTarget(
          binding,
          connect,
          protocolStore: SecureProtocolStore(
            identity: identity,
            binding: binding,
            requireCurrent: current,
          ),
        );
      }
    },
    publishRemoval: () async {
      current();
      // Join publication so callers observe the removed catalog immediately.
      ref.invalidate(hermesE2eGatewaysProvider);
      await ref.read(hermesE2eGatewaysProvider.future);
      current();
    },
  );
});
