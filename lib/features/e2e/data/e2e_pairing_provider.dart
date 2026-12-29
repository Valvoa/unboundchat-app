// SPDX-License-Identifier: MIT
import '../../../services/analytics/hermes_pairing_analytics.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/async/bounded.dart';
import '../../../core/config/interaction_budgets.dart';
import '../../../core/local_data/local_data_identity.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../../../services/e2e/protocol/protocol.dart';
import '../../../services/hermes/hermes_e2e_mailbox.dart';
import '../../../services/hermes/hermes_e2e_gateway_store.dart'
    show validateHermesMailboxUrl;
import '../../../services/hermes/hermes_relay_providers.dart'
    show hermesRelayBaseUriProvider;
import '../../../services/hermes/hermes_e2e_pairing_exchange.dart';
import '../application/pairing_controller.dart';
import '../application/boot_pairing_actions.dart';
import '../../../services/byoc/boot_pairing_coordinator.dart';
import '../../../services/byoc/provisioning_state.dart';
import '../application/protocol_pairing_actions.dart';
import 'e2e_gateway_providers.dart';
import 'e2e_relay_clock_provider.dart';
import 'manual_pairing_provider.dart' show readMailboxAccountBearer;

/// The production path validates TLS; tests substitute sealed loopback frames.
final e2ePairingMailboxConnectorProvider = Provider<HermesMailboxConnector>(
  (ref) => HermesE2eMailbox.connect,
);

/// Console pairing has no cloud-account dependency. Trusted-device additions
/// get their owner pin from the private versioned invite and verify its chain.
final _pairingActionsProvider = Provider.autoDispose
    .family<PairingActions, String?>((ref, legacySource) {
      final identity = ref.watch(localDataIdentityProvider);
      final installations = ref.watch(
        consolePairingInstallationJournalProvider,
      );
      var active = true;
      void requireCurrent() {
        if (!active ||
            !ref.mounted ||
            ref.read(localDataIdentityProvider) != identity ||
            ref.read(localDataPartitionAccessProvider) !=
                LocalDataPartitionAccess.ready) {
          throw StateError('Pairing owner unavailable');
        }
      }

      final actions = ProtocolPairingActions(
        authorityForQr: (offer) async {
          final invitation = offer.containsKey('body') ? offer : null;
          final mechanism = invitation == null ? 'manual_hosted' : 'invite';
          ref.read(hermesPairingAnalyticsProvider).started(mechanism);
          final qr = invitation == null
              ? offer
              : protocolMap(invitation['body']['qr']);
          requireCurrent();
          final binding = qr['binding'] as String;
          final state = SecureProtocolStore(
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
          final device = await keys.create(
            owner: invitation == null,
            admin: invitation == null || invitation['body']['admin'] == true,
          );
          final owner = invitation == null
              ? (await keys.ownerPublicKey())!
              : invitation['body']['owner_key'] as String;
          final mailboxUri = validateHermesMailboxUrl(qr['url'] as String);
          final hostedOrigin = ref.read(hermesRelayBaseUriProvider);
          final routing =
              hostedOrigin != null &&
                  mailboxUri.replace(scheme: 'https').origin ==
                      hostedOrigin.origin
              ? 'hosted'
              : 'embedded';
          trustedAddEvent(
            'bootstrap_routing',
            binding: binding,
            routing: routing,
          );
          final url = qr['url'] as String;
          final pairId = qr['pair_id'] as String;
          final connect = ref.read(e2ePairingMailboxConnectorProvider);
          final proveMember =
              invitation != null &&
              routing == 'hosted' &&
              !identity.isGuest &&
              connect == HermesE2eMailbox.connect;
          final memberConnect = withHermesMailboxAccountProof(
            connect,
            proveMember
                ? () => readMailboxAccountBearer(ref, identity, requireCurrent)
                : null,
          );
          Future<HermesMailboxSession> connection({
            required bool bootstrap,
          }) async {
            requireCurrent();
            final socket = await (bootstrap ? connect : memberConnect)(
              url: url,
              binding: binding,
              endpoint: device['id'] as String,
              sign: keys.sign,
              epoch: 1,
              routing: routing,
              pairId: bootstrap ? pairId : null,
            );
            return socket;
          }

          final mailbox = await connection(bootstrap: true);
          var transferred = false;
          try {
            requireCurrent();
            final session = PairingSession(
              store: state,
              sign: keys.sign,
              now: () => DateTime.now().millisecondsSinceEpoch,
            );
            final exchange = HermesE2ePairingExchange(
              mailbox: mailbox,
              reconnect: () => connection(bootstrap: true),
              memberConnection: () => connection(bootstrap: false),
              admitMember: proveMember
                  ? () async {
                      final member = await connection(bootstrap: false);
                      await member.close();
                      requireCurrent();
                    }
                  : null,
              onExpiry: session.expire,
              wire: PairingWire(
                qr: qr,
                device: device,
                owner: owner,
                store: state,
                recipient: await keys.recipient(),
                sign: keys.sign,
              ),
            );
            final authority = PairingAuthority(
              session: session,
              device: device,
              ownerKey: owner,
              exchange: exchange,
              ownerSign: invitation == null
                  ? (bytes) => keys.sign(bytes, owner: true)
                  : null,
              prepareTrustedAdd: exchange.prepareTrustedAdd,
              beforeConfirm: () async {
                requireCurrent();
                await installations.save(
                  binding: binding,
                  pairId: pairId,
                  url: url,
                  routing: routing,
                  legacySource: legacySource,
                );
                requireCurrent();
              },
              onPaired: () async {
                requireCurrent();
                await installations.recover(binding: binding);
                ref.read(hermesPairingAnalyticsProvider).paired(mechanism);
                requireCurrent();
                if (ref.mounted) ref.invalidate(hermesE2eGatewaysProvider);
              },
            );
            transferred = true;
            return authority;
          } finally {
            // The action adapter cannot close a socket it never received.
            // Preserve the construction error if secondary cleanup also fails.
            if (!transferred) {
              await boundedOr<void>(
                Future<void>.sync(mailbox.close),
                fallback: null,
                within: InteractionBudgets.network,
                onFailure: LogEvents.performanceBoundedOperationFailed,
                fields: {
                  'operation': LogValue.token('pairing_construction_cleanup'),
                },
              );
            }
          }
        },
      );
      ref.onDispose(() => active = false);
      return actions;
    });

final e2ePairingControllerProvider = NotifierProvider.autoDispose
    .family<PairingController, PairingState, String?>(
      (source) => PairingController(
        (ref) => ref.watch(_pairingActionsProvider(source)),
      ),
    );

/// BYOC has a distinct authority; it cannot turn on console consent for manual
/// pairing. The plan's stable operation ID locates its protected restart state.
final e2eBootPairingActionsProvider =
    Provider.family<BootPairingActions, ProvisioningPlan>((ref, plan) {
      final identity = ref.watch(localDataIdentityProvider);
      var active = true;
      ref.onDispose(() => active = false);
      void current() {
        if (!active ||
            !ref.mounted ||
            ref.read(localDataIdentityProvider) != identity ||
            ref.read(localDataPartitionAccessProvider) !=
                LocalDataPartitionAccess.ready) {
          throw StateError('BYOC pairing owner unavailable');
        }
      }

      final binding = 'gw-byoc-${plan.operationId}';
      final relayClock = ref.watch(e2eRelayClockProvider);
      return BootPairingActions(
        store: SecureProtocolStore(
          identity: identity,
          binding: binding,
          requireCurrent: current,
        ),
        keys: BindingKeys(
          SecureProtocolStore(
            identity: identity,
            binding: binding,
            record: ProtocolRecord.authority,
            requireCurrent: current,
          ),
        ),
        now: () => DateTime.now().millisecondsSinceEpoch,
        relayNow: relayClock.now,
      );
    });

/// Host supplies the admitted mailbox client and trusted release pins. No cloud
/// token or endpoint key is learned from an unauthenticated server status.
final e2eByocCoordinatorProvider =
    Provider.family<BootPairingCoordinator, BootMailboxRequest>((ref, mailbox) {
      final identity = ref.watch(localDataIdentityProvider);
      void current() {
        if (!ref.mounted ||
            ref.read(localDataIdentityProvider) != identity ||
            ref.read(localDataPartitionAccessProvider) !=
                LocalDataPartitionAccess.ready) {
          throw StateError('BYOC setup owner retired');
        }
      }

      final owners = <String, BootPairingActions>{};
      final coordinator = BootPairingCoordinator(
        ownerForPlan: (plan) {
          current();
          ref.read(hermesPairingAnalyticsProvider).started('byoc');
          final owner = ref.read(e2eBootPairingActionsProvider(plan));
          owners[owner.store.binding] = owner;
          return owner;
        },
        mailbox: diagnoseBootPolls(mailbox, (binding) => owners[binding]),
        onPaired: (plan, owner) async {
          current();
          final actions = owner as BootPairingActions;
          final b = await actions.pending();
          await ref
              .read(hermesE2eGatewayStoreProvider)
              .paired(
                actions.store,
                url: b['setup']['url'] as String,
                routing: 'hosted',
              );
          current();
          ref.read(hermesPairingAnalyticsProvider).paired('byoc');
          ref.invalidate(hermesE2eGatewaysProvider);
        },
      );
      ref.onDispose(coordinator.cancelPendingWait);
      return coordinator;
    });
