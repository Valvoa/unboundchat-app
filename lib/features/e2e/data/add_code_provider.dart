// SPDX-License-Identifier: MIT
import '../../../services/analytics/hermes_pairing_analytics.dart';
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/widgets.dart';

import '../../../core/local_data/local_data_identity.dart';
import '../../../core/async/bounded.dart';
import '../../../core/config/interaction_budgets.dart';
import '../../../services/platform/screen_awake.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../../../services/e2e/add_code_joiner.dart';
import '../../../services/e2e/add_code_deadline.dart';
import '../../../services/e2e/add_code_refresh.dart';
import '../../../services/e2e/add_code_diagnostics.dart';
import '../../../services/e2e/add_code_owner.dart';
import '../../../services/e2e/trusted_add_auto_owner.dart';
import '../../../services/e2e/trusted_add_auto_joiner.dart';
import '../../../services/e2e/trusted_add_auto_dispatch.dart';
import '../../../services/e2e/trusted_add_auto_relay.dart';
import '../../../services/e2e/e2e_binding_removal_provider.dart';
import '../../../services/e2e/protocol/protocol.dart';
import '../../../services/hermes/hermes_e2e_devices.dart';
import '../../../services/hermes/hermes_e2e_gateway.dart';
import '../../../services/hermes/hermes_e2e_mailbox.dart';
import '../../../services/hermes/hermes_e2e_runtime.dart';
import '../../../services/hermes/hermes_relay_providers.dart'
    show hermesRelayBaseUriProvider;
import '../application/add_code_controller.dart';
import '../application/devices_controller.dart';
import 'add_code_availability_provider.dart';
import 'agent_profile_provider.dart';
import 'e2e_gateway_providers.dart';
import 'e2e_devices_provider.dart';
import 'e2e_pairing_provider.dart';
import 'e2e_runtime_provider.dart';

/// One native flag shared by the visible add-device routes in this scope.
final addCodeScreenAwakeProvider = Provider<ScreenAwake>(
  (ref) => ScreenAwake(),
);

/// Partition lifetime, so an A page Close keeps receipt reconciliation alive.
final _addCodeActionsProvider = Provider.family<AddCodeActions, String?>((
  ref,
  binding,
) {
  final identity = ref.watch(localDataIdentityProvider);
  var active = true;
  void current() {
    if (!active ||
        !ref.mounted ||
        ref.read(localDataIdentityProvider) != identity ||
        ref.read(localDataPartitionAccessProvider) !=
            LocalDataPartitionAccess.ready) {
      protocolFail('recovery_blocked');
    }
  }

  SecureProtocolStore store(
    String id, [
    ProtocolRecord record = ProtocolRecord.state,
  ]) => SecureProtocolStore(
    identity: identity,
    binding: id,
    record: record,
    requireCurrent: current,
  );
  BindingKeys keys(String id) =>
      BindingKeys(store(id, ProtocolRecord.authority));
  final origin = ref.watch(hermesRelayBaseUriProvider);
  Future<void> install(
    SecureProtocolStore state,
    BindingKeys provisional,
    String url,
  ) async {
    current();
    await state.requireAddCodeAdmission(await state.readSnapshot());
    final source = await provisional.store.readSnapshot();
    await keys(state.binding).store.transaction((target) async {
      if (target['signing'] != null && target['signing'] != source['signing']) {
        protocolFail('pair_used');
      }
      target.addAll(source);
    });
    await state.requireAddCodeAdmission(await state.readSnapshot());
    await ref
        .read(hermesE2eGatewayStoreProvider)
        .paired(state, url: url, routing: 'hosted');
    current();
    ref.read(hermesPairingAnalyticsProvider).paired('add_code');
    ref.invalidate(hermesE2eGatewaysProvider);
    final activateRuntime = ref.read(addCodeEnrollmentRuntimeProvider);
    unawaited(
      openAddCodeEnrollment(() {
        current();
        return activateRuntime(state.binding);
      }),
    );
  }

  Future<HermesMailboxSession> connect(
    Map<String, dynamic> qr,
    BindingKeys authority,
  ) async {
    current();
    ref.read(hermesPairingAnalyticsProvider).started('add_code');
    return ref.read(e2ePairingMailboxConnectorProvider)(
      url: qr['url'],
      binding: qr['binding'],
      endpoint: (await authority.publicDevice())['id'],
      sign: authority.sign,
      epoch: 1,
      routing: 'hosted',
      pairId: qr['pair_id'],
    );
  }

  late final AddCodeActions actions;
  if (binding == null) {
    if (origin == null) protocolFail('unavailable');
    final legacy = AddCodeJoiner(
      local: store('gw-add-code-local'),
      storeFor: store,
      keysFor: keys,
      journalFor: (id) => store(id, ProtocolRecord.addCodeRejection),
      relay: ref.watch(addCodeRelayProvider(origin)),
      removeRevokedBinding: (id) =>
          ref.read(e2eBindingRemovalProvider).removeBinding(id),
      connect: connect,
      install: install,
    );
    final local = store('gw-add-code-local');
    final autoRelay = ref.watch(trustedAddAutoRelayProvider(origin));
    actions = TrustedAddAutoDispatch(
      legacy: legacy,
      owner: false,
      makeAuto: () => TrustedAddAutoJoiner(
        local: local,
        storeFor: store,
        keysFor: keys,
        relay: autoRelay,
        connect: connect,
        install: install,
        removeRevokedBinding: (id) =>
            ref.read(e2eBindingRemovalProvider).removeBinding(id),
      ),
      savedAuto: () async =>
          (await local.readRecord()).snapshot?['r7Joining'] != null,
      savedLegacy: () async =>
          (await local.readRecord()).snapshot?['joining'] != null,
      // Adapter section 2.2 gives fetch its own exact fallback classification.
      // The availability hint adds no authority and need not precede lookup.
      available: () async => autoRelay.enabled,
    );
  } else {
    final protocol = store(binding);
    HermesE2eGateway? previousGateway;
    Future<HermesE2eGateway> gateway() async {
      final actor = await (await ref.read(
        hermesE2eRuntimeProvider.future,
      )).gateway(binding);
      final reconnected =
          previousGateway != null && !identical(previousGateway, actor);
      previousGateway = actor;
      if (reconnected) {
        final op = (await protocol.readRecord()).snapshot?['addAuto'];
        if (op?['owner'] == true) {
          AddCodeDelivery.reconnected(binding, op['group']);
        }
      }
      return actor;
    }

    final authority = keys(binding);
    final devices = HermesE2eDevices(
      store: protocol,
      keys: authority,
      gateway: gateway,
      commitAndReconnect: (body) async => (await ref.read(
        hermesE2eRuntimeProvider.future,
      )).commitMembership(binding, body),
    );
    AddCodeOwner makeLegacy() => AddCodeOwner(
      store: protocol,
      keys: authority,
      journal: store(binding, ProtocolRecord.addCodeRejection),
      origin: origin?.origin ?? '',
      port: _OwnerPort(
        gateway: gateway,
        devices: devices,
        available: () => ref.read(addCodeAvailabilityProvider(binding).future),
      ),
    );
    final legacy = makeLegacy();
    actions = TrustedAddAutoDispatch(
      legacy: legacy,
      owner: true,
      savedAuto: () async =>
          (await protocol.readRecord()).snapshot?['addAuto'] != null,
      savedLegacy: () async =>
          (await protocol.readRecord()).snapshot?['addCodeOwner'] != null,
      available: () async =>
          trustedAddAutoEnabled &&
          (await freshAddCodeConnectorCapabilities(
            ref,
            binding,
          )).contains(trustedAddAutoCapability),
      makeAuto: () => TrustedAddAutoOwner(
        legacy: makeLegacy(),
        store: protocol,
        keys: authority,
        relay: ref.read(
          trustedAddAutoRelayProvider(
            origin ?? (throw const FormatException('unavailable')),
          ),
        ),
        eligible: () async {
          if (!trustedAddAutoEnabled) return false;
          await gateway();
          final state = await protocol.readSnapshot();
          final negotiated = state['r7Negotiated'];
          final who = await authority.publicDevice();
          return negotiated != null &&
              negotiated['list_hash'] == state['listHash'] &&
              negotiated['endpoint'] == who['id'] &&
              negotiated['sign_key'] == who['sign_key'];
        },
        history: () async => (await gateway()).addAutoHistory(),
        request: (operation, body, id) async =>
            (await gateway()).request(operation, body, requestId: id),
        frame: (body) async => (await gateway()).addAutoFrame(body),
        rotate: (pair, device, authorize) async {
          await devices.addCode(pair, device, authorize);
        },
      ),
    );
  }
  ref.onDispose(() => active = false);
  return actions;
});

final addCodeControllerProvider =
    NotifierProvider.family<AddCodeController, AddCodeState, String?>(
      (binding) => AddCodeController(
        (ref) => ref.watch(_addCodeActionsProvider(binding)),
        onChanged: (ref, previousPhase, next) {
          final phase = next.view.phase;
          if (binding != null &&
              previousPhase != phase &&
              {
                AddCodePhase.added,
                AddCodePhase.addedBeforeCancel,
              }.contains(phase)) {
            unawaited(
              ref
                  .read(e2eDevicesControllerProvider(binding).notifier)
                  .refresh(),
            );
          }
          if (binding == null && phase == AddCodePhase.rejected) {
            ref.invalidate(hermesE2eGatewaysProvider);
          }
        },
      ),
    );

final class _OwnerPort implements AddCodeOwnerPort, AddCodeOwnerPushPort {
  _OwnerPort({
    required this.gateway,
    required this.devices,
    required this.available,
  });
  final Future<HermesE2eGateway> Function() gateway;
  final HermesE2eDevices devices;
  final Future<bool> Function() available;
  @override
  bool get ownerPassSupported => _actor?.addCodeOwnerPassSupported == true;

  @override
  Future<void> queueApproval(Map<String, dynamic> approval) async =>
      (await gateway()).queueAddCodeApproval(approval);
  HermesE2eGateway? _actor;
  @override
  Future<E2eAddAuthority> authority() async =>
      await available() ? devices.authority() : E2eAddAuthority.busy;
  @override
  Future<Map<String, dynamic>> offer(Map<String, dynamic> request) async {
    final actor = await gateway();
    _actor = actor;
    return actor.pairOffer(
      request['request']['clientActionId'],
      codeRequest: request,
    );
  }

  @override
  Future<Map<String, dynamic>> request(
    String operation,
    Map<String, dynamic> body,
  ) async => (await gateway()).request(operation, body);
  @override
  Future<Map<String, dynamic>> frame(Map<String, dynamic> frame) async =>
      (await gateway()).addCodeFrame(frame);
  @override
  Future<E2eDeviceChange> continueMembership(
    String pairId,
    Map<String, dynamic> device,
    Future<void> Function() authorize,
  ) async {
    return devices.addCode(pairId, device, authorize);
  }
}

/// Restore known operations independently of their former navigation routes.
final addCodeRecoveryProvider = Provider<void>((ref) {
  final lifecycle = _DeadlineLifecycle();
  WidgetsBinding.instance.addObserver(lifecycle);
  ref.onDispose(() => WidgetsBinding.instance.removeObserver(lifecycle));
  ref.watch(localDataIdentityProvider);
  if (ref.watch(localDataPartitionAccessProvider) !=
      LocalDataPartitionAccess.ready) {
    return;
  }
  ref.listen(hermesE2eGatewaysProvider, (_, value) {
    final routes = value.asData?.value;
    if (routes == null) return;
    for (final id in routes.keys) {
      unawaited(_recoverOwner(ref, id));
    }
  }, fireImmediately: true);
  if (ref.watch(hermesRelayBaseUriProvider) != null) {
    unawaited(ref.watch(addCodeControllerProvider(null).notifier).start());
  }
});

final class _DeadlineLifecycle extends WidgetsBindingObserver {
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    AddCodeDeadline.checkAll();
    if (state == AppLifecycleState.detached) {
      AddCodeDeadline.invalidateAll();
    }
  }
}

Future<void> _recoverOwner(Ref ref, String binding) async {
  try {
    final identity = ref.read(localDataIdentityProvider);
    final record = await SecureProtocolStore(
      identity: identity,
      binding: binding,
      requireCurrent: () {
        if (!ref.mounted || ref.read(localDataIdentityProvider) != identity) {
          protocolFail('recovery_blocked');
        }
      },
    ).readRecord();
    if ((record.snapshot?['addCodeOwner'] != null ||
            record.snapshot?['addAuto'] != null) &&
        ref.mounted) {
      await ref.read(addCodeControllerProvider(binding).notifier).start();
    }
    // log-hygiene: ignore addCodeEvent emits the typed error and stable code at this boundary.
  } on Object catch (error) {
    addCodeEvent(
      AddCodeOperation.reconcile,
      'recovery_unavailable',
      error: error,
    );
  }
}

/// Shared member transport and authenticated reachability, never bootstrap keys.
final addCodeEnrollmentRuntimeProvider =
    Provider<Future<void> Function(String)>((ref) {
      ref.watch(localDataIdentityProvider);
      ref.watch(localDataPartitionAccessProvider);
      final probe = ref.watch(agentReachabilityProbeProvider);
      return (binding) async {
        final runtime = await ref.read(hermesE2eRuntimeProvider.future);
        if (!ref.mounted) protocolFail('recovery_blocked');
        await runtime.gateway(binding);
        if (!ref.mounted) protocolFail('recovery_blocked');
        await probe(binding);
      };
    });

/// Start the member runtime immediately, independently of pairing completion.
/// A bounded connection timeout remains a connectivity observation only.
Future<bool> openAddCodeEnrollment(
  Future<void> Function() activateRuntime,
) async {
  final watch = Stopwatch()..start();
  final operationId = nextAddCodeOperationId();
  addCodeEvent(
    AddCodeOperation.open,
    'started',
    side: 'joiner',
    waitingFor: 'member_runtime',
    operationId: operationId,
  );
  return boundedOr<bool>(
    () async {
      await activateRuntime();
      addCodeEvent(
        AddCodeOperation.open,
        'ok',
        side: 'joiner',
        waitingFor: 'member_runtime',
        operationId: operationId,
        elapsed: watch.elapsed,
      );
      return true;
    }(),
    fallback: false,
    within: InteractionBudgets.hermesRead,
    onFailure: LogEvents.apiAddCodeDegraded,
    fields: {
      'operation': LogValue.token('open'),
      'side': LogValue.token('joiner'),
      'stage': LogValue.token('enrolled_runtime'),
      'operationId': LogValue.count(operationId),
      'waitingFor': LogValue.token('member_runtime'),
    },
  );
}
