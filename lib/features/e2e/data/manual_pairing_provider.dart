// SPDX-License-Identifier: MIT
import '../../../services/analytics/hermes_pairing_analytics.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/config/supabase_providers.dart';
import '../../../core/local_data/local_data_identity.dart';
import '../../../services/byoc/boot_admission_providers.dart';
import '../../../services/byoc/boot_pairing_log.dart';
import '../../../services/byoc/byoc_models.dart';
import '../../../services/e2e/manual_pairing_clock.dart';
import '../../../services/e2e/protocol/protocol.dart';
import '../../../services/hermes/hermes_relay_providers.dart';
import '../../../services/sync/sync_providers.dart';
import '../../byoc/data/byoc_setup_providers.dart';
import '../application/boot_pairing_actions.dart';
import '../application/manual_pairing_controller.dart';
import '../application/manual_pairing_checkpoint.dart';
import 'e2e_gateway_providers.dart';
import 'e2e_relay_clock_provider.dart';
import 'hermes_migration_store.dart';

final manualPairingClockFactoryProvider =
    Provider<ManualPairingClock Function()>((ref) => ManualPairingClock.new);

/// Reads a fresh bearer only while the matching signed-in partition owns work.
Future<String?> readMailboxAccountBearer(
  Ref ref,
  LocalDataIdentity identity,
  void Function() requireCurrent,
) async {
  requireCurrent();
  if (identity.isGuest) return null;
  final auth = ref.read(syncAuthProvider);
  if (!await auth.ensureValidToken()) return null;
  requireCurrent();
  final session = ref.read(supabaseClientProvider).auth.currentSession;
  return session?.user.id == identity.userId ? session?.accessToken : null;
}

/// Partition-owned manual delivery, retained across route and lifecycle exits.
/// The existing QR/SAS controller and embedded routing stay independent.
final manualPairingControllerProvider =
    Provider.family<ManualPairingController, String?>((ref, legacySource) {
      final identity = ref.watch(localDataIdentityProvider);
      final migrationStore = legacySource == null
          ? null
          : ref.watch(hermesMigrationStoreProvider);
      ref.watch(localDataPartitionAccessProvider);
      final origin = ref.watch(hermesRelayBaseUriProvider);
      final guestAdmissionEnabled = ref.watch(guestAdmissionEnabledProvider);
      var active = true;
      // Manual setup generates a capability; it never accepts a pasted token.
      // These refusals describe account/device admission, not code syntax.
      void current() {
        if (identity.isGuest && !guestAdmissionEnabled) {
          throw const ByocException(
            ByocFailure.unknown,
            relayError: BootRelayError.guestAdmissionDisabled,
          );
        }
        if (!active ||
            !ref.mounted ||
            ref.read(localDataIdentityProvider) != identity ||
            ref.read(localDataPartitionAccessProvider) !=
                LocalDataPartitionAccess.ready) {
          throw const ByocException.conflict(
            ByocConflict.manualPartitionRetired,
          );
        }
      }

      final admission = identity.isGuest && guestAdmissionEnabled
          ? ref.watch(bootAdmissionProvider)
          : null;
      final mailbox = ref.watch(bootMailboxFactoryProvider)(() async {
        current();
        if (identity.isGuest) {
          if (!await ref.read(bootAdmissionKeyAvailableProvider.future)) {
            throw const ByocException(
              ByocFailure.unknown,
              relayError: BootRelayError.bootProofInvalid,
            );
          }
          current();
          return null;
        }
        final bearer = await readMailboxAccountBearer(ref, identity, current);
        if (bearer == null) {
          throw const ByocException(
            ByocFailure.unknown,
            relayError: BootRelayError.unauthenticated,
          );
        }
        return bearer;
      }, admission);
      final relayClock = ref.watch(e2eRelayClockProvider);
      final createClock = ref.watch(manualPairingClockFactoryProvider);
      final owners = <String, BootPairingActions>{};
      final clocks = <String, ManualPairingClock>{};
      late ManualPairingClock clock;
      final controller = ManualPairingController(
        now: () => DateTime.fromMillisecondsSinceEpoch(clock.now()),
        checkpoint: ManualPairingCheckpoint(
          SecureProtocolStore(
            identity: identity,
            binding: 'gw-manual-pairing-local',
            requireCurrent: current,
          ),
          legacySource ?? 'new',
        ),
        connectorVersion: ref.watch(byocReleasePinsProvider)?.connectorVersion,
        mailboxUrl: origin?.replace(path: '/e2e/v1').toString() ?? '',
        mailbox: diagnoseBootPolls(
          mailbox.request,
          (binding) => owners[binding],
        ),
        ownerForOperation: (operationId) {
          ref.read(hermesPairingAnalyticsProvider).started('manual_hosted');
          current();
          final binding = 'gw-byoc-$operationId';
          // Retries of a live operation keep its elapsed deadline. A new
          // provider graph rechecks persisted expiry against the wall epoch.
          clock = clocks.putIfAbsent(binding, createClock);
          SecureProtocolStore store(ProtocolRecord record) =>
              SecureProtocolStore(
                identity: identity,
                binding: binding,
                record: record,
                requireCurrent: current,
              );
          return owners[binding] = BootPairingActions(
            store: store(ProtocolRecord.state),
            keys: BindingKeys(store(ProtocolRecord.authority)),
            now: clock.now,
            clock: clock,
            relayNow: relayClock.now,
          );
        },
        onPaired: (owner) async {
          current();
          final actions = owner as BootPairingActions;
          final pending = await actions.pending();
          await ref
              .read(hermesE2eGatewayStoreProvider)
              .paired(
                actions.store,
                url: pending['setup']['url'] as String,
                routing: 'hosted',
                legacySource: legacySource,
              );
          current();
          if (legacySource != null) {
            await migrationStore!.record(legacySource, actions.store.binding);
          }
          current();
          ref.read(hermesPairingAnalyticsProvider).paired('manual_hosted');
          ref.invalidate(hermesE2eGatewaysProvider);
        },
      );
      ref.onDispose(() {
        controller.dispose();
        mailbox.retire();
        active = false;
        bootPairingLog('manual_owner', 'detached');
      });
      return controller;
    });
