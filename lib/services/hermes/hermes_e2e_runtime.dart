// SPDX-License-Identifier: MIT
import '../e2e/e2e_push_registration.dart';
import '../e2e/agent_profile.dart';
import '../e2e/add_code_relay.dart';
import '../e2e/add_code_survivor.dart';
import '../e2e/manual_pairing_clock.dart';
import 'hermes_e2e_gateway_store.dart';
import '../e2e/desktop_stream/desktop_mailbox_socket.dart';
import '../e2e/desktop_stream/mailbox_desktop_live_port.dart';
import '../../features/desktop_takeover/domain/desktop_viewer.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io' show SocketException, WebSocketException;

import '../../core/async/bounded.dart';
import '../../core/config/interaction_budgets.dart';
import '../../core/utils/log_ref.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../core/database/tables.dart'
    show HermesOutboxReasonCode, HermesRecoveryState;
import '../../features/hermes/drift_hermes_messenger_repository.dart';
import '../../features/hermes/hermes_conversation_repository.dart';
import '../../features/hermes/hermes_messenger.dart';
import '../../features/hermes/hermes_interactive_messenger.dart';
import '../../features/hermes/hermes_media.dart';
import '../../features/hermes/hermes_transient_status.dart';
import '../../features/hermes/hermes_recovery.dart';
import '../e2e/protocol/protocol.dart';
import '../logging/app_logger.dart';
import '../logging/log_event.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../cloud/cloud_grant_runtime.dart';
import '../../core/errors/exceptions.dart';
import 'hermes_conversation_wire.dart';
import 'hermes_e2e_gateway.dart';
import 'hermes_agent_credentials_client.dart';
import 'hermes_history_import_wire.dart';
import 'hermes_history_import_diagnostics.dart';
import 'src/hermes_e2e_history_import_coordinator.dart';
import 'src/hermes_e2e_interaction_coordinator.dart';
import 'hermes_e2e_devices.dart';
import '../../features/e2e/application/devices_controller.dart';
import 'hermes_e2e_mailbox.dart';
import 'hermes_e2e_transport.dart';
import 'hermes_e2e_event_projection.dart';
import 'src/hermes_e2e_media_coordinator.dart';
import 'src/hermes_e2e_membership_coordinator.dart';
import 'hermes_relay_protocol_v3.dart';
import 'hermes_relay_protocol.dart';
import 'hermes_relay_live.dart';

part 'hermes_e2e_runtime_generation.dart';
part 'hermes_e2e_runtime_membership.dart';
part 'hermes_e2e_runtime_mutations.dart';
part 'hermes_e2e_runtime_media.dart';
part 'hermes_e2e_runtime_recovery.dart';
part 'hermes_e2e_runtime_topology.dart';
part 'hermes_e2e_runtime_outbox.dart';
part 'hermes_e2e_runtime_history_import.dart';
part 'hermes_e2e_runtime_desktop.dart';

/// Device-key gateways share the shipped conversation store and outbox. Each
/// has its own actor and exact recipient scope; no cloud identity is consulted.
final class HermesE2eRuntime implements HermesInteractiveMessenger {
  HermesE2eRuntime({
    required this.identity,
    required this.repository,
    required this.requireCurrent,
    this.pushRegistration,
    this.mediaVault,
    this.transientStatus,
    this.onRelayClock,
    this.onConnectivity,
    this.connect = HermesE2eMailbox.connect,
    HermesMailboxAccountBearer? accountBearer,
    this.connectDesktop = DesktopMailboxSocket.connect,
    this.addAutoEvidence,
    int Function()? mailboxBackoffNow,
    Duration Function()? mailboxBackoffElapsed,
    DateTime Function()? conversationRefreshNow,
  }) : _mailboxBackoffClock = ManualPairingClock(
         wallNow: mailboxBackoffNow,
         elapsed: mailboxBackoffElapsed,
       ),
       _conversationRefreshNow = conversationRefreshNow ?? DateTime.now {
    _connectMember = withHermesMailboxAccountProof(
      connect,
      accountBearer,
      offerPublishRefusal: true,
    );
    if (connect == HermesE2eMailbox.connect) {
      _cloudGrants = CloudGrantRuntime(
        identity: identity,
        requireCurrent: () {
          requireCurrent();
          if (_closed) throw StateError('Cloud transport owner unavailable');
        },
      );
    }
    repository.historyDiagnostics ??= recordHermesHistoryDiagnostic;
    AppLogger.instance.event(
      LogEvents.apiHermesPathObserved,
      fields: {
        'operation': LogValue.token('foreground_presence'),
        'enabled': LogValue.flag(false),
      },
    );
  }
  late final _historyImports = HermesE2eHistoryImportCoordinator(
    repository: repository,
    requireCurrent: requireCurrent,
    gateway: gateway,
  );

  late final _interactions = HermesE2eInteractionCoordinator(
    repository: repository,
    requireCurrent: requireCurrent,
    requireBinding: _requireBinding,
    gateway: gateway,
    catchUpEvents: _catchUpEvents,
  );

  late final _media = HermesE2eMediaCoordinator(
    repository: repository,
    mediaVault: mediaVault,
    requireCurrent: requireCurrent,
    gateway: gateway,
    tick: tick,
    now: _mailboxBackoffClock.now,
  );

  late final _membership = HermesE2eMembershipCoordinator(
    identity: identity,
    requireCurrent: requireCurrent,
    requireBinding: _requireBinding,
    gateway: gateway,
    route: (id) => _routes[id],
    routeAdmitted: (id) => _routes.containsKey(id),
    commitMembership: commitMembership,
    elapsedMilliseconds: () => _addCodeEvidenceClock.elapsedMilliseconds,
    addAutoEvidence: addAutoEvidence,
  );

  Map<String, dynamic> _membershipProtocolRequest() =>
      _membership.membershipProtocolRequest();

  final E2ePushRegistration? pushRegistration;
  final LocalDataIdentity identity;
  final DriftHermesMessengerRepository repository;
  final void Function() requireCurrent;
  final HermesMediaVaultPort? mediaVault;
  final HermesTransientStatusSink? transientStatus;
  final void Function(String url, int now)? onRelayClock;
  final void Function(String binding, bool? reachable)? onConnectivity;
  final _presence = <String, HermesForegroundPresence>{};
  final _connections = <String, Object>{};
  bool _foreground = false;

  /// Lifecycle changes affect presence only, never membership or permissions.
  void setForeground(bool value) {
    if (_foreground == value) return;
    _foreground = value;
    AppLogger.instance.event(
      LogEvents.apiHermesPathObserved,
      fields: {
        'operation': LogValue.token('foreground_presence'),
        'enabled': LogValue.flag(value),
      },
    );
    for (final presence in _presence.values) {
      presence.setForeground(value);
    }
  }

  final HermesMailboxConnector connect;
  late final HermesMailboxConnector _connectMember;
  final HermesMailboxConnector connectDesktop;
  final Future<Map<String, dynamic>> Function(
    String binding,
    Uri origin,
    Map<String, dynamic> request,
  )?
  addAutoEvidence;
  final ManualPairingClock _mailboxBackoffClock;
  final DateTime Function() _conversationRefreshNow;
  CloudGrantRuntime? _cloudGrants;
  final _stopped = <String>{};
  final _stoppedStores = <String, SecureProtocolStore>{};
  final _pendingRemoved = <String>{};
  final _conversationRefreshes = <String, DateTime>{};
  final _conversationPreparations = <String, Future<void>>{};
  final _conversationHints = <String, int>{};
  final _stopping = <String, Future<void>>{};
  final _bindingTicks = <String, Future<void>>{};

  /// Gateways whose last catch-up page stopped at a file a refused piece holds.
  final _heldEventPages = <String>{};
  final _bindingTickQueue = <String, Completer<bool>>{};
  static const _maximumBindingTicks = 4;
  int _runningBindingTicks = 0;
  final _openingMailboxes = <String, HermesMailboxSession>{};
  final _gatewayGenerations = <String, Object>{};
  final _gatewayGenerationUpdates = StreamController<String>.broadcast(
    sync: true,
  );
  final _gatewayScopes = <String, (Object?, Object?)>{};

  /// Public, in-memory session evidence only. Reads never open a gateway.
  Object? gatewayGeneration(String binding) => _gatewayGenerations[binding];

  Stream<void> gatewayGenerationChanges(String binding) =>
      _gatewayGenerationUpdates.stream.where((id) => id == binding).map((_) {});

  final _gateways = <String, Future<HermesE2eGateway>>{};
  final _desktops = <String, Future<MailboxDesktopLivePort>>{};
  final _desktopHashes = <String, String>{};
  final _unsupportedProfiles = <String>{};
  final _blockedRecovery = <String>{};
  // Live retry windows follow elapsed time; persisted timestamps keep wall time.
  final _mailboxRetryAt = <String, int>{};
  final _mailboxFailures = <String, int>{};
  final _membershipCommitting = <String>{};
  final _addCodeEvidenceClock = Stopwatch()..start();

  Timer? _timer;
  bool _closed = false;
  Future<void>? _closing;
  Future<void>? _outboxRecovery;
  final _activeTextAttempts = <String, HermesOutboxAttemptFence>{};
  Map<String, dynamic> _routes = {};

  Future<void> discardRecovery(int localMessageId) =>
      _interactions.discardRecovery(localMessageId);

  Future<void> start(Map<String, dynamic> routes) async {
    requireCurrent();
    if (_closed) protocolFail('forbidden');
    await _readmitReplacements(routes);
    _routes = Map.of(routes)..removeWhere((id, _) => _stopped.contains(id));
    repository.setE2eGateways(_routes.keys.toSet());
    for (final entry in _routes.entries) {
      final profile = entry.value['agentProfile'];
      if (profile != null) {
        await repository.recordVerifiedAgentProfile(
          entry.key,
          AgentProfile.fromJson(protocolMap(profile)),
        );
        requireCurrent();
      }
    }
    if (routes.isEmpty) {
      return;
    }
    await (_outboxRecovery ??= repository.recoverInterruptedOutbox());
    _timer ??= Timer.periodic(const Duration(seconds: 3), (_) {
      unawaited(tick());
    });
    // Join retained bindings and admit newly published routes in the same pass.
    await tick();
  }

  void _requireBinding(String id) {
    requireCurrent();
    if (_stopped.contains(id)) {
      throw const HermesBindingCancelledException('binding_retired');
    }
    if (_closed) {
      throw const HermesBindingCancelledException('owner_closed');
    }
  }

  /// Reconcile route changes without replacing retained gateway actors.
  Future<void> updateRoutes(Map<String, dynamic> routes) async {
    for (final id in _routes.keys.toList()) {
      if (!routes.containsKey(id)) await stopBinding(id);
    }
    await start(routes);
  }

  /// Revoke admission first, close only this binding's readers, then join its
  /// tick. Durable outbox rows and chats retain the legacy revoke semantics.
  Future<void> stopBinding(String id) =>
      _stopping[id] ??= _stopBinding(id).whenComplete(() {
        unawaited(_stopping.remove(id));
      });

  Future<void> _stopBinding(String id) async {
    final watch = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.apiE2eBindingRemovalStarted,
      fields: {
        'binding': LogValue.ref(LogRef.gateway(id)),
        'stage': LogValue.token('runtime_stop'),
      },
    );
    try {
      _changeGatewayGeneration(id);
      _stopped.add(id);
      _cancelQueuedBindingTick(id);
      _connections.remove(id);
      _presence.remove(id)?.dispose();
      _stoppedStores[id] = SecureProtocolStore(
        identity: identity,
        binding: id,
        requireCurrent: requireCurrent,
      );
      _routes.remove(id);
      _desktopHashes.remove(id);
      final desktop = _desktops[id];
      await _openingMailboxes[id]?.close();
      final actor = _gateways[id];
      if (actor != null) {
        // Failed opens already close their mailbox and report their error.
        HermesE2eGateway? opened;
        try {
          opened = await actor;
        } on Object catch (error) {
          AppLogger.instance.event(
            LogEvents.apiE2eBindingRemovalDegraded,
            fields: {
              'binding': LogValue.ref(LogRef.gateway(id)),
              'stage': LogValue.token('runtime_stop_open'),
              'errorRuntimeType': LogValue.errorType(error),
              'errorCode': LogValue.errorCode(
                error is AsyncOperationCancelledException
                    ? error.errorCode
                    : AppErrorCode.e2eBindingRemovalFailed,
              ),
              if (error is AsyncOperationCancelledException) ...error.fields,
              ...connectorRefusalFields(error),
            },
          );
        }
        await opened?.close();
        if (identical(_gateways[id], actor)) unawaited(_gateways.remove(id));
      }
      if (desktop != null) {
        await (await desktop).close();
        if (identical(_desktops[id], desktop)) unawaited(_desktops.remove(id));
      }
      await _bindingTicks[id];
      _conversationRefreshes.remove(id);
      _conversationHints.remove(id);
      _unsupportedProfiles.remove(id);
      _blockedRecovery.remove(id);
      _mailboxRetryAt.remove(id);
      _mailboxFailures.remove(id);
      repository.setE2eGateways(_routes.keys.toSet());
      AppLogger.instance.event(
        LogEvents.apiE2eBindingRemovalOk,
        fields: {
          'binding': LogValue.ref(LogRef.gateway(id)),
          'stage': LogValue.token('runtime_stop'),
          'durationMs': LogValue.elapsed(watch.elapsed),
        },
      );
    } on Object catch (error) {
      AppLogger.instance.event(
        LogEvents.apiE2eBindingRemovalFailed,
        fields: {
          'binding': LogValue.ref(LogRef.gateway(id)),
          'stage': LogValue.token('runtime_stop'),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.e2eBindingRemovalFailed),
          ...connectorRefusalFields(error),
        },
      );
      rethrow;
    }
  }

  Future<HermesE2eGateway> gateway(String id) {
    requireCurrent();
    if (_closed || !_routes.containsKey(id)) {
      protocolFail('forbidden');
    }
    return _gateways.putIfAbsent(id, () => _open(id));
  }

  Future<HermesE2eGateway> _open(String id) async {
    _presence.remove(id)?.dispose();
    final connection = _beginGatewayGeneration(id);
    var stage = 'open_pin';
    final watch = Stopwatch()..start();
    final stageWatch = Stopwatch()..start();
    void recordStage({String state = 'ok'}) {
      AppLogger.instance.event(
        LogEvents.apiHermesPathObserved,
        fields: {
          'operation': LogValue.token('e2e_runtime_stage'),
          'stage': LogValue.token(stage),
          'state': LogValue.token(state),
          'gateway': LogValue.ref(LogRef.gateway(id)),
          'durationMs': LogValue.elapsed(stageWatch.elapsed),
          if (const {
            'open_snapshot',
            'open_protocol',
            'open_conversations',
          }.contains(stage))
            'budgetMs': LogValue.elapsed(InteractionBudgets.hermesRead),
        },
      );
    }

    AppLogger.instance.event(
      LogEvents.apiHermesPathObserved,
      fields: {
        'operation': LogValue.token('e2e_runtime_open'),
        'state': LogValue.token('started'),
        'gateway': LogValue.ref(LogRef.gateway(id)),
      },
    );
    try {
      final actor = await _openGateway(id, connection, (value) {
        if (value != stage) {
          recordStage();
          stageWatch.reset();
          stage = value;
        }
      });
      recordStage();
      AppLogger.instance.event(
        LogEvents.apiHermesPathObserved,
        fields: {
          'operation': LogValue.token('e2e_runtime_open'),
          'state': LogValue.token('ok'),
          'gateway': LogValue.ref(LogRef.gateway(id)),
          'durationMs': LogValue.elapsed(watch.elapsed),
        },
      );
      return actor;
    } on Object catch (error) {
      if (identical(_connections[id], connection)) {
        _changeGatewayGeneration(id);
      }
      recordStage(state: 'interrupted');
      e2eConnectDegraded(stage, error, id);
      if (!_closed &&
          !_stopped.contains(id) &&
          identical(_connections[id], connection)) {
        onConnectivity?.call(id, error is TimeoutException ? null : false);
        _presence.remove(id)?.dispose();
      }
      if (_mailboxDeleted(id, error)) await _markMailboxRemoved(id, error);
      rethrow;
    }
  }

  Future<HermesE2eGateway> _openGateway(
    String id,
    Object connection,
    void Function(String) step,
  ) async {
    late final SecureProtocolStore store;
    void bindingCurrent() {
      _requireBinding(id);
      if (!store.isCurrentGeneration) {
        throw const HermesBindingCancelledException('binding_retired');
      }
    }

    store = SecureProtocolStore(
      identity: identity,
      binding: id,
      requireCurrent: bindingCurrent,
    );
    bindingCurrent();
    final route = protocolMap(_routes[id]);
    var state = await store.readSnapshot();
    if (state['mailboxRemoved'] == true) {
      throw const HermesMailboxDeletedException();
    }
    if (state['mode'] != 'e2e_v1') {
      protocolFail('downgrade_refused');
    }
    var list = protocolMap(state['list']);
    final keys = BindingKeys(
      SecureProtocolStore(
        identity: identity,
        binding: id,
        record: ProtocolRecord.authority,
        requireCurrent: bindingCurrent,
      ),
    );
    step('open_keys');
    await _membership.recoverAutoSurvivors(store, keys, route);
    state = await store.readSnapshot();
    list = protocolMap(state['list']);
    if (state['addCodeSurvivors'] != null) {
      final relay = AddCodeRelay(
        origin: Uri.parse(
          Uri.parse(route['url'] as String).replace(scheme: 'https').origin,
        ),
      );
      try {
        await AddCodeSurvivor(
          store: store,
          keys: keys,
          relay: relay,
        ).reconcile();
        state = await store.readSnapshot();
        list = protocolMap(state['list']);
      } finally {
        relay.close();
      }
    }
    state = await keys.activatePinned(store);
    list = protocolMap(state['list']);
    final device = await keys.publicDevice();
    final endpoint = device['id'] as String;
    final connector = list['body']['connector']['id'] as String;
    final protocol = ProtocolClient(
      ciphertextOnlyOperations: const {'device_profiles_result'},
      store: store,
      keys: keys,
      endpoint: endpoint,
      recipientKey: await keys.recipient(),
      sign: keys.sign,
      validatePayload: (p, sender) => validateHermesE2ePayload(
        p,
        sender: sender,
        endpoint: endpoint,
        connector: connector,
        binding: id,
        // ProtocolClient gates fresh automatic-add mutations and
        // negotiation atomically;
        // shape validation must still permit exact saved retries after rollback.
        addAutoEnabled: true,
      ),
    );
    step('open_mailbox_auth');
    var mailboxEpoch = list['body']['epoch'] as int;
    void observed(bool? reachable) {
      if (!_closed &&
          !_stopped.contains(id) &&
          identical(_connections[id], connection) &&
          store.isCurrentGeneration) {
        onConnectivity?.call(id, reachable);
      }
    }

    final generations = _GatewayMailboxGeneration(this, id, connection);
    // Negotiated per socket, so every reopened mailbox decides it again.
    var publishRefusal = false;
    Future<HermesMailboxSession> openMailbox() async {
      final retire = generations.beginSession();

      final session = await _connectMember(
        url: route['url'] as String,
        binding: id,
        endpoint: endpoint,
        sign: keys.sign,
        epoch: mailboxEpoch,
        routing: route['routing'] as String,
      );
      try {
        bindingCurrent();
      } on Object {
        await session.close();
        rethrow;
      }
      if (session is HermesE2eMailbox) {
        onRelayClock?.call(route['url'] as String, session.now());
      }
      observed(true);
      publishRefusal = session is HermesE2eMailbox && session.publishRefusal;
      return _generationMailbox(id, session, connection, retire, observed);
    }

    var mailbox = await openMailbox();
    _openingMailboxes[id] = mailbox;
    try {
      bindingCurrent();
      step('open_list_sync');
      final rotated = await _membership.syncLists(mailbox, protocol);
      if (rotated) {
        await mailbox.close();
        final next = await keys.activatePinned(store);
        mailboxEpoch = next['list']['body']['epoch'] as int;
        mailbox = await openMailbox();
        _openingMailboxes[id] = mailbox;
      }
      bindingCurrent();
    } on Object {
      await mailbox.close();
      _openingMailboxes.remove(id);
      rethrow;
    }
    // A dedicated device-key reader keeps optional push outside chat admission.
    unawaited(
      pushRegistration?.authenticated(
        id,
        () => connect(
          url: route['url'] as String,
          binding: id,
          endpoint: endpoint,
          sign: keys.sign,
          epoch: mailboxEpoch,
          routing: route['routing'] as String,
        ),
        session: mailbox,
      ),
    );
    final transport = HermesE2eTransport(
      protocol: protocol,
      mailbox: mailbox,
      publishRefusal: publishRefusal,
    );
    late final HermesE2eGateway actor;
    actor = HermesE2eGateway(
      transport: transport,
      mailbox: mailbox,
      onClosing: generations.retire,
      commitDurableReply: (state, owner, reply) => _commitDurableReply(
        id,
        store,
        state,
        owner,
        reply,
        requireBinding: bindingCurrent,
      ),
      apply: (p) async {
        final watch = Stopwatch()..start();
        try {
          return await _apply(
            id,
            store,
            p,
            transport,
            active: actor.isRequestActive(p['request_id'] as String?),
          );
        } finally {
          // The actor owns failure reporting. This measures repository work
          // independently of protocol admission and inbox settlement.
          AppLogger.instance.event(
            LogEvents.apiHermesPathObserved,
            fields: {
              'stage': LogValue.token('mailbox_apply'),
              'operation': LogValue.token(p['operation'] as String),
              'gateway': LogValue.ref(LogRef.gateway(id)),
              'durationMs': LogValue.elapsed(watch.elapsed),
            },
          );
        }
      },
      applyStreamBatch: (payloads, state) async {
        bindingCurrent();
        _desktopHashes[id] = state['listHash'] as String;
        if (payloads.first['operation'] == 'live') {
          for (final p in payloads) {
            bindingCurrent();
            _applyLive(id, protocolMap(p['body']));
          }
        } else {
          await _deferEventBatch(id, state, payloads);
        }
      },
      requireCurrent: bindingCurrent,
    );
    final presence = HermesForegroundPresence(
      binding: id,
      request: () async {
        try {
          bindingCurrent();
          await actor.request('protocol', _membershipProtocolRequest());
          observed(true);
        } on Object catch (error) {
          // The presence owner records the failure and its stable code.
          observed(error is TimeoutException ? null : false);
          rethrow;
        }
      },
    );
    _presence[id] = presence;
    presence.setForeground(_foreground);
    try {
      step('open_snapshot');
      var waiting = true;
      final snapshot = () async {
        while (waiting) {
          // Scope admission must not wait behind another 31 replay envelopes.
          // Later normal polls retain the existing bounded catch-up batch.
          await actor.poll(batchLimit: 1);
          final current = await store.readSnapshot();
          if (current['appScope'] != null) return;
          await Future<void>.delayed(const Duration(milliseconds: 100));
          bindingCurrent();
        }
      }();
      try {
        await bounded(
          snapshot,
          within: InteractionBudgets.hermesRead,
          onTimeout: LogEvents.apiHermesConnectTimedOut,
          fields: {
            'budgetMs': LogValue.elapsed(InteractionBudgets.hermesRead),
            'stage': LogValue.token('open_snapshot'),
            'gateway': LogValue.ref(LogRef.gateway(id)),
            'errorCode': LogValue.errorCode(AppErrorCode.providerTimeout),
          },
        );
      } finally {
        waiting = false;
      }
      step('open_mailbox_drain');
      await actor.catchUp();
      await protocol.reconcileMembershipFromScope();
      await _membership.waitForMembershipRevision(id, store, actor);
      await _historyImports.recoverHistoryRequests(actor);
      step('open_protocol');
      final descriptor = await actor.request(
        'protocol',
        _membership.membershipProtocolRequest(),
      );
      await store.transaction((state) async {
        state['membershipLeaveSupported'] = actor.membershipLeaveSupported;
      });
      step('open_device_profile');
      await actor.deviceProfiles.negotiate(descriptor);
      await _requestAgentProfile(store, actor);
      step('open_conversations');
      await _refreshConversations(id, store, actor);
      bindingCurrent();
      return actor;
    } on Object {
      await actor.close();
      rethrow;
    } finally {
      _openingMailboxes.remove(id);
    }
  }

  Future<void> _requestAgentProfile(
    SecureProtocolStore store,
    HermesE2eGateway actor,
  ) async {
    final request = hex(randomBytes(16));
    await store.transaction((state) async {
      state['agentProfileRequest'] = request;
    });
    AppLogger.instance.event(LogEvents.apiAgentProfileStarted);
    // Discovery shares the durable outbox/inbox, but does not wait for a reply:
    // old peers may refuse it and multi-device support may still be negotiating.
    await actor.transport.protocol.queue({
      'kind': 'app_v3',
      'operation': 'agent_profile_v1',
      'request_id': request,
      'scope': null,
      'body': {'command': 'get'},
      'preview': null,
    }, now: DateTime.now().millisecondsSinceEpoch);
  }

  Future<void> _saveAgentProfile(
    String id,
    AgentProfile profile, {
    bool logSuccess = true,
  }) async {
    try {
      await HermesE2eGatewayStore(
        identity: identity,
        requireCurrent: requireCurrent,
      ).saveAgentProfile(id, profile);
      await repository.recordVerifiedAgentProfile(id, profile);
    } on Object catch (error) {
      AppLogger.instance.event(
        LogEvents.apiAgentProfileFailed,
        fields: {
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.agentProfileStoreFailed),
        },
      );
      rethrow;
    }
    if (!logSuccess) return;
    AppLogger.instance.event(
      LogEvents.apiAgentProfileOk,
      fields: {
        'engine': LogValue.token(profile.engine.name),
        'state': LogValue.token(profile.stateToken),
      },
    );
  }

  Future<MailboxDesktopLivePort> desktopPort(
    String id, {
    Future<bool> Function()? authenticate,
  }) => _desktopPort(id, authenticate: authenticate);

  Future<DesktopHelpTarget?> desktopHelp(String id) async {
    // A wake must not replace the mounted viewer's native approval callback.
    final port = await desktopPort(id);
    return port.currentHelp();
  }

  /// Joins or starts queued work for [binding], or polls all routes when omitted.
  Future<void> tick({String? binding}) async {
    if (_closed) return;
    final work = <Future<void>>[];
    for (final id in {..._pendingRemoved, ..._routes.keys}) {
      if ((binding != null && id != binding) ||
          _membershipCommitting.contains(id)) {
        continue;
      }
      requireCurrent();
      work.add(
        _bindingTicks.putIfAbsent(
          id,
          () => _tickQueuedBinding(id).whenComplete(() {
            unawaited(_bindingTicks.remove(id));
          }),
        ),
      );
    }
    // Another tick may schedule an idle binding while this caller still joins
    // a slow one. The binding owner includes queued work, so readers never race.
    await Future.wait(work);
  }

  Future<void> _tickQueuedBinding(String id) async {
    final ready = Completer<bool>();
    if (_runningBindingTicks < _maximumBindingTicks) {
      _runningBindingTicks++;
      ready.complete(true);
    } else {
      _bindingTickQueue[id] = ready;
    }
    if (!await ready.future) return;
    try {
      // Admission may have changed while this binding waited for a slot.
      if (_closed || _membershipCommitting.contains(id)) return;
      if (_pendingRemoved.contains(id)) {
        await _commitMailboxRemoved(id);
      } else if (_routes.containsKey(id)) {
        await _tickBinding(id);
      }
    } finally {
      if (_bindingTickQueue.isEmpty) {
        _runningBindingTicks--;
      } else {
        // Transfer the slot to the oldest waiter before a later poll can take it.
        _bindingTickQueue.remove(_bindingTickQueue.keys.first)!.complete(true);
      }
    }
  }

  void _cancelQueuedBindingTick(String id) {
    // Retirement must not wait for an unrelated binding to release a slot.
    _bindingTickQueue.remove(id)?.complete(false);
  }

  Future<void> _tickBinding(String id) async {
    if (_mailboxRetryAt[id] case final retryAt?) {
      if (retryAt > _mailboxBackoffClock.now()) return;
    }
    try {
      final recovery = await repository.loadGatewayRecovery(id);
      if (recovery != null &&
          recovery.recoveryState != HermesRecoveryState.normal) {
        if (_blockedRecovery.add(id)) {
          AppLogger.instance.event(
            LogEvents.apiHermesEventBlocked,
            fields: {
              'gateway': LogValue.ref(LogRef.gateway(id)),
              'stage': LogValue.token('recovery_paused'),
              'state': LogValue.token(recovery.recoveryState.name),
              'errorRuntimeType': LogValue.errorType(
                const HermesMessengerException(
                  HermesMessengerFailure.recoveryBlocked,
                ),
              ),
              'errorCode': LogValue.errorCode(
                AppErrorCode.hermesRecoveryBlocked,
              ),
            },
          );
        }
        return;
      }
      _blockedRecovery.remove(id);
      final (opening, connection) = (gateway(id), _connections[id]);
      var actor = await opening;
      await actor.poll(
        captureUnauthenticated: () {
          final generation = gatewayGeneration(id);
          return () {
            if (generation != null &&
                (connection, opening, generation) ==
                    (_connections[id], _gateways[id], gatewayGeneration(id))) {
              onConnectivity?.call(id, false);
            }
          };
        },
      );
      if (await _membership.reconcileExpiredAddCode(id, actor)) {
        _changeGatewayGeneration(id);
        unawaited(_gateways.remove(id));
        await actor.close();
        actor = await gateway(id);
      }
      await _catchUpEvents(id, actor);
      try {
        await flushConversationMutations(id);
      } on Object catch (error) {
        // A mutation/storage failure cannot starve an independent text outbox.
        AppLogger.instance.event(
          error is TimeoutException
              ? LogEvents.apiHermesConnectTimedOut
              : LogEvents.apiHermesConnectDegraded,
          fields: {
            'stage': LogValue.token('conversation_mutation'),
            'reason': LogValue.token(e2eFailureReason(error)),
            'gateway': LogValue.ref(LogRef.gateway(id)),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(
              error is LoggableError
                  ? error.errorCode
                  : AppErrorCode.asyncReadFailed,
            ),
            ...connectorRefusalFields(error),
          },
        );
      }
      actor = await gateway(id);
      await _cancelMedia(id, actor);
      await _sendPending(id, actor);
      await _refreshMutationConversations(id);
      await _catchUpEvents(id, actor);
      await (devices(id) as HermesE2eDevices).reconcileAbandonedOffer();
      await _membership.processMembershipLeaves(id, actor);
      final saved = await repository.loadGatewayRecovery(id);
      if (saved != null &&
          saved.isReady &&
          saved.pendingAckCursor != null &&
          saved.pendingAckCursor! > saved.acknowledgedCursor) {
        await _requestCursorAcknowledgement(actor, saved);
      }
      _mailboxRetryAt.remove(id);
      _mailboxFailures.remove(id);
    } on Object catch (error) {
      // Only confirmed relay capacity refusals need backoff. A locally closed
      // actor must retire now so the next tick can repair from durable state.
      if (error is HermesMailboxCapacityException) {
        final failures = (_mailboxFailures[id] ?? 0) + 1;
        _mailboxFailures[id] = failures;
        final delay = Duration(
          seconds: failures > 4 ? 300 : 30 * (1 << (failures - 1)),
        );
        _mailboxRetryAt[id] = _mailboxBackoffClock.now() + delay.inMilliseconds;
        if (!error.unavailable) {
          await repository.deferMailboxFullOutbox(
            id,
            DateTime.now().add(delay),
          );
        }
        AppLogger.instance.event(
          LogEvents.apiHermesConnectDegraded,
          fields: {
            'stage': LogValue.token('mailbox_backoff'),
            'reason': LogValue.token('mailbox_unavailable'),
            'gateway': LogValue.ref(LogRef.gateway(id)),
            'count': LogValue.count(failures),
            'retryAfterMs': LogValue.count(delay.inMilliseconds),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(error.errorCode),
          },
        );
      }
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.apiHermesConnectTimedOut
            : LogEvents.apiHermesConnectDegraded,
        fields: {
          'stage': LogValue.token('tick'),
          'gateway': LogValue.ref(LogRef.gateway(id)),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(
            error is LoggableError
                ? error.errorCode
                : AppErrorCode.asyncReadFailed,
          ),
          'reason': LogValue.token(
            error is AsyncOperationCancelledException
                ? error.reason
                : e2eFailureReason(error),
          ),
          ...mailboxUpgradeFields(error),
          ...connectorRefusalFields(error),
        },
      );
      if (_mailboxDeleted(id, error)) await _markMailboxRemoved(id, error);
      if (error is HermesE2eRequestTimeout && error.gatewayIsHealthy) {
        AppLogger.instance.event(
          LogEvents.apiHermesPathObserved,
          fields: {
            'operation': LogValue.token('e2e_runtime'),
            'state': LogValue.token('healthy_after_deadline'),
            'gateway': LogValue.ref(LogRef.gateway(id)),
          },
        );
        return;
      }
      onConnectivity?.call(id, error is TimeoutException ? null : false);
      _presence.remove(id)?.dispose();
      _changeGatewayGeneration(id);
      final old = _gateways.remove(id);
      if (old != null) {
        try {
          await (await old).close();
        } on Object catch (error) {
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.apiHermesConnectTimedOut
                : LogEvents.apiHermesConnectDegraded,
            fields: {
              'stage': LogValue.token('tick_close'),
              'gateway': LogValue.ref(LogRef.gateway(id)),
              'errorRuntimeType': LogValue.errorType(error),
              'errorCode': LogValue.errorCode(
                error is LoggableError
                    ? error.errorCode
                    : AppErrorCode.asyncReadFailed,
              ),
              'reason': LogValue.token(
                error is AsyncOperationCancelledException
                    ? error.reason
                    : e2eFailureReason(error),
              ),
              ...connectorRefusalFields(error),
            },
          );
        }
      }
    }
  }

  bool _mailboxDeleted(String id, Object error) =>
      _routes[id]?['routing'] == 'hosted' &&
      (error is WebSocketException && error.httpStatusCode == 410 ||
          error is HermesMailboxDeletedException);

  Future<void> _markMailboxRemoved(String id, Object error) async {
    if (_stopped.contains(id)) return;
    _changeGatewayGeneration(id);
    _stopped.add(id);
    _stoppedStores[id] = SecureProtocolStore(
      identity: identity,
      binding: id,
      requireCurrent: requireCurrent,
    );
    _routes.remove(id);
    AppLogger.instance.event(
      LogEvents.apiE2eBindingBlocked,
      fields: {
        'binding': LogValue.ref(LogRef.gateway(id)),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(AppErrorCode.mailboxDeleted),
      },
    );
    _pendingRemoved.add(id);
    await _commitMailboxRemoved(id);
  }

  Future<void> _commitMailboxRemoved(String id) async {
    final watch = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.apiE2eBindingRemovalStarted,
      fields: {
        'binding': LogValue.ref(LogRef.gateway(id)),
        'stage': LogValue.token('mailbox_removed_commit'),
      },
    );
    try {
      final store = _stoppedStores[id];
      // A retry belongs to the removed endpoint, even if a new enrollment
      // has since replaced the protected records for the same gateway ID.
      if (!_pendingRemoved.contains(id)) return;
      if (store == null || !store.isCurrentGeneration) {
        _pendingRemoved.remove(id);
        AppLogger.instance.event(
          LogEvents.apiHermesPathObserved,
          fields: {
            'stage': LogValue.token('mailbox_removed_commit'),
            'state': LogValue.token('superseded'),
            'gateway': LogValue.ref(LogRef.gateway(id)),
          },
        );
        return;
      }
      // Keep keys and the mode pin, but fence every subsequent process before
      // it opens a socket. Only a fresh pairing can establish a new binding.
      final localDevice = await store.transaction((state) async {
        state['mailboxRemoved'] = true;
        return state['appScope']?['deviceId'] as String?;
      });
      if (localDevice != null) {
        await repository.applyRelayAvailabilityLoss(
          HermesRelayAvailabilityLoss.gatewayAccountDeleting(
            gatewayId: id,
            localDeviceId: localDevice,
          ),
        );
      }
      _pendingRemoved.remove(id);
      AppLogger.instance.event(
        LogEvents.apiE2eBindingRemovalOk,
        fields: {
          'binding': LogValue.ref(LogRef.gateway(id)),
          'stage': LogValue.token('mailbox_removed_commit'),
          'durationMs': LogValue.elapsed(watch.elapsed),
        },
      );
    } on Object catch (error) {
      AppLogger.instance.event(
        LogEvents.apiE2eBindingRemovalFailed,
        fields: {
          'binding': LogValue.ref(LogRef.gateway(id)),
          'stage': LogValue.token('mailbox_removed_commit'),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.e2eBindingRemovalFailed),
          ...connectorRefusalFields(error),
        },
      );
    }
  }

  void _applyLive(String id, Map<String, dynamic> b) {
    requireCurrent();
    final frame = HermesRelayLiveFrame.parse(
      b,
      gatewayId: id,
      now: DateTime.now(),
      protocolVersion: 3,
    );
    if (frame is HermesRelayTransientStatusFrame) {
      transientStatus?.accept(frame.event);
    } else if (frame is HermesRelayTopologyChangedFrame) {
      // Requests share the actor's reader. Queue work for the tick instead
      // of deadlocking that reader from its own apply callback.
      _conversationHints[id] = (_conversationHints[id] ?? 0) + 1;
      _conversationRefreshes.putIfAbsent(id, _conversationRefreshNow);
    }
  }

  Future<String?> _apply(
    String id,
    SecureProtocolStore store,
    Map<String, dynamic> p,
    HermesE2eTransport transport, {
    bool completeConversations = false,
    bool active = false,
  }) async {
    requireCurrent();
    final b = protocolMap(p['body']);
    final state = await store.readSnapshot();
    final promptReply = await _interactions.settlePromptReply(id, state, p);
    final settlement =
        promptReply ??
        await _settleTextReply(id, state, p, active: active) ??
        (active
            ? null
            : await _settleLegacyCursorAcknowledgement(id, store, state, p));
    final scope = state['appScope'];
    _observeGatewayScope(id, scope);
    _desktopHashes[id] = state['listHash'] as String;
    final refusal = p['operation'] == 'error'
        ? HermesE2eRemoteRefusal(
            b['code'],
            operation: state['agentProfileRequest'] == p['request_id']
                ? 'agent_profile_v1'
                : 'history_import_v1',
            requestId: p['request_id'] as String,
          )
        : null;
    if (p['operation'] == 'agent_profile_v1_result') {
      await _saveAgentProfile(id, AgentProfile.fromJson(b));
    } else if (p['operation'] == 'error' &&
        state['agentProfileRequest'] == p['request_id']) {
      if (b['code'] == 'unsupported_operation') {
        await _saveAgentProfile(
          id,
          AgentProfile.hermesDefaults,
          logSuccess: false,
        );
        if (_unsupportedProfiles.add(id)) {
          AppLogger.instance.event(
            LogEvents.apiAgentProfileDegraded,
            fields: {
              'reason': LogValue.token('unsupported'),
              'errorRuntimeType': LogValue.errorType(refusal!),
              'errorCode': LogValue.errorCode(
                AppErrorCode.agentProfileUnsupported,
              ),
              ...refusal.fields,
            },
          );
        }
      } else {
        AppLogger.instance.event(
          LogEvents.apiAgentProfileDegraded,
          fields: {
            'reason': LogValue.token('remote_rejected'),
            'errorRuntimeType': LogValue.errorType(refusal!),
            'errorCode': LogValue.errorCode(
              b['code'] == 'agent_profile_peers_upgrade_required'
                  ? AppErrorCode.agentProfilePeersUpgradeRequired
                  : AppErrorCode.agentProfileReadFailed,
            ),
            ...refusal.fields,
          },
        );
      }
    } else if (p['operation'] == 'error' &&
        state['historyRequests']?[p['request_id']] != null) {
      AppLogger.instance.event(
        b['code'] == 'history_peers_upgrade_required'
            ? LogEvents.apiHistoryImportBlocked
            : LogEvents.apiHistoryImportFailed,
        fields: {
          ...refusal!.fields,
          'reason': LogValue.name(historyImportRemoteFault(b['code'])),
          'errorRuntimeType': LogValue.errorType(refusal),
          'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
        },
      );
      await store.transaction((s) async {
        final requests = protocolMap(s['historyRequests']);
        requests.remove(p['request_id']);
        s['historyRequests'] = requests;
      });
    } else if (p['operation'] == 'history_import_v1_result') {
      await _historyImports.applyHistoryImport(id, store, p);
    } else if (p['operation'] == 'agent_credentials_v1_result' ||
        p['operation'] == 'error' &&
            (b['code'] as String).startsWith('credentials_')) {
      recordAgentCredentialsReply(b, remoteError: p['operation'] == 'error');
    } else if (p['operation'] == 'live') {
      _applyLive(id, b);
    } else if (p['operation'] == 'membership_leave_notice') {
      await store.transaction((s) async {
        s['membershipLeavesPending'] = true;
        s['membershipLeaveHint'] = (s['membershipLeaveHint'] as int? ?? 0) + 1;
      });
      AppLogger.instance.event(
        LogEvents.apiHermesPathObserved,
        fields: {
          'stage': LogValue.token('membership_leave'),
          'state': LogValue.token('observed'),
          'gateway': LogValue.ref(LogRef.gateway(id)),
          'endpoint': LogValue.ref(LogRef.opaque(b['endpoint'] as String)),
        },
      );
    } else if (p['operation'] == 'membership_result') {
      // A broadcast list cannot replace a pin without the signed list chain.
      if (hex(await sha256(canonical(b['list']))) != state['listHash']) {
        protocolFail('list_rollback');
      }
      await store.transaction((s) async {
        s['membershipConfirmed'] = s['listHash'];
        if (s['deviceChange']?['candidate'] != null &&
            hex(await sha256(canonical(s['deviceChange']['candidate']))) ==
                s['listHash']) {
          s.remove('deviceChange');
        }
      });
    } else if (p['operation'] == 'membership_plan') {
      await _membership.stageMembership(store, transport, b);
    } else if (p['operation'] == 'media_manifest') {
      await store.transaction((s) async {
        final manifests = protocolMap(
          s['mediaManifests'] ?? <String, dynamic>{},
        );
        final old = manifests[b['eventId']];
        if (old != null &&
            canonicalString(old) != canonicalString(b['manifest'])) {
          protocolFail('idempotency_conflict');
        }
        manifests[b['eventId'] as String] = b['manifest'];
        s['mediaManifests'] = manifests;
      });
    } else if (p['operation'] == 'device_scope') {
      // The authenticated protocol already pins this endpoint. Reading its
      // private authority again cannot strengthen the admitted envelope.
      if (b['endpoint'] != transport.protocol.endpoint) return settlement;
      await repository.adoptE2eScope(
        id,
        b['scope']['deviceId'] as String,
        b['scope']['deviceGeneration'] as String,
      );
    } else if (p['operation'] == 'conversations_result') {
      if (scope == null ||
          b['deviceGeneration'] != scope['deviceGeneration'] ||
          b['capabilityRevision'] != scope['capabilityRevision']) {
        return settlement;
      }
      final descriptors = (b['conversations'] as List)
          .map(
            (d) => HermesRelayV3ConversationDescriptor.fromJson(protocolMap(d)),
          )
          .toList();
      final roots = descriptors
          // A tombstone deletes a chat, not the connector's root transport.
          // New thread IDs still use that authenticated channel address.
          .where(
            (d) =>
                d.gatewayId == id &&
                (d.threadId != null || d.legacyChannelId == d.conversationId),
          )
          .map((d) => d.channelId)
          .toSet()
          .toList();
      // Replayed pages are not a complete topology. An empty page cannot
      // revoke admission established by the current full snapshot.
      repository.setConversationAdmission(
        id,
        HermesConversationGatewayAdmission(
          deviceGeneration: scope['deviceGeneration'] as String,
          capabilityRevision: scope['capabilityRevision'] as int,
          rootChannelIds: roots,
        ),
        complete: completeConversations,
      );
      final rootAvailable = repository.hasUsableConversationRoot(id);
      AppLogger.instance.event(
        rootAvailable
            ? LogEvents.apiHermesPathObserved
            : LogEvents.apiHermesConversationDegraded,
        fields: {
          'stage': LogValue.token('conversation_admission'),
          'gateway': LogValue.ref(LogRef.gateway(id)),
          'count': LogValue.count(descriptors.length),
          'rootCount': LogValue.count(roots.length),
          'complete': LogValue.flag(completeConversations),
          'qualifiedRootAvailable': LogValue.flag(rootAvailable),
          if (!rootAvailable) ...{
            'reason': LogValue.token('conversation_threads_unavailable'),
            'errorRuntimeType': LogValue.errorType(
              StateError('conversation_threads_unavailable'),
            ),
            'errorCode': LogValue.errorCode(
              AppErrorCode.agentChatCreationFailed,
            ),
          },
        },
      );
      await repository.applyConversationSnapshotQuarantining(
        HermesConversationSnapshot(
          gatewayId: id,
          deviceGeneration: scope['deviceGeneration'] as String,
          capabilityRevision: scope['capabilityRevision'] as int,
          topologyRevision: b['topologyRevision'] as int,
          conversations: descriptors
              .map(hermesConversationSnapshotEntry)
              .toList(),
        ),
        complete: completeConversations,
        quarantine: (entry, check, error) async {
          AppLogger.instance.event(
            LogEvents.apiHermesConversationDegraded,
            fields: {
              'check': LogValue.token(check.token),
              'errorRuntimeType': LogValue.errorType(error),
              'errorCode': LogValue.errorCode(
                AppErrorCode.hermesConversationDescriptorRefused,
              ),
            },
          );
        },
      );
    } else if (p['operation'] == 'event' || p['operation'] == 'events_result') {
      await repository.withRemoteEventQuarantine(
        id,
        (event, error) => transport.quarantineEvent(
          eventId: event.eventId,
          sequence: event.sequence,
          blocksRecovery:
              event.media?.responsibility ==
              HermesMediaResponsibility.mediaRequired,
          eventKind: event.kind == HermesRemoteEventKind.edit
              ? 'edited'
              : 'created',
          check: (error.check ?? HermesRemoteEventCheck.eventIdentity).token,
          error: error,
        ),
        () => _applyEvents(id, store, p, transport),
      );
    }
    return settlement;
  }

  bool ownsGateway(String id) => _routes.containsKey(id);

  @override
  Future<HermesPromptAnswerActionResult> answerPrompt({
    required int promptLocalMessageId,
    required String optionId,
  }) => _interactions.answerPrompt(
    promptLocalMessageId: promptLocalMessageId,
    optionId: optionId,
  );

  @override
  Future<HermesLiveStopResult> requestLiveStop({required int conversationId}) =>
      _interactions.requestLiveStop(conversationId: conversationId);

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    _closed = true;
    for (final id in _bindingTickQueue.keys.toList()) {
      _cancelQueuedBindingTick(id);
    }
    _closeGatewayGenerations();
    for (final presence in _presence.values) {
      presence.dispose();
    }
    _presence.clear();
    _connections.clear();
    _cloudGrants?.dispose();
    _desktopHashes.clear();
    for (final desktop in _desktops.values.toList()) {
      try {
        await (await desktop).close();
      } catch (error) {
        AppLogger.instance.event(
          LogEvents.agentDesktopOperationFailed,
          releaseVisible: true,
          error: error,
          fields: {
            'operation': LogValue.token('live_close'),
            'errorCode': LogValue.errorCode(
              AppErrorCode.desktopOperationFailed,
            ),
            ...connectorRefusalFields(error),
          },
        );
      }
    }
    _desktops.clear();
    _timer?.cancel();
    final pending = _gateways.entries.toList();
    _gateways.clear();
    for (final actor in pending) {
      try {
        await (await actor.value).close();
      } on Object catch (error) {
        AppLogger.instance.event(
          error is TimeoutException
              ? LogEvents.apiHermesConnectTimedOut
              : LogEvents.apiHermesConnectDegraded,
          fields: {
            'stage': LogValue.token('close'),
            'gateway': LogValue.ref(LogRef.gateway(actor.key)),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
            'reason': LogValue.token(e2eFailureReason(error)),
            ...connectorRefusalFields(error),
          },
        );
      }
    }
    await Future.wait(_bindingTicks.values.toList());
    await Future.wait(_membership.pendingLeaveWork);
  }
}

/// Binding-scoped runtime evidence, retained across presentation subscriptions.
final class HermesRuntimeConnectivity {
  final current = <String, bool?>{};
  final _updates = StreamController<(String, bool?)>.broadcast();
  Stream<(String, bool?)> get changes => _updates.stream;
  void observe(String binding, bool? reachable) {
    if (_updates.isClosed) return;
    // A presentation probe may have published a different observation since
    // this runtime last reported. Every fresh observation must reach it.
    current[binding] = reachable;
    AppLogger.instance.event(
      LogEvents.apiHermesPathObserved,
      fields: {
        'operation': LogValue.token('runtime_connectivity'),
        'gateway': LogValue.ref(LogRef.gateway(binding)),
        'state': LogValue.token(
          reachable == null
              ? 'unknown'
              : reachable
              ? 'reachable'
              : 'not_reachable',
        ),
      },
    );
    _updates.add((binding, reachable));
  }

  void dispose() => unawaited(_updates.close());
}
