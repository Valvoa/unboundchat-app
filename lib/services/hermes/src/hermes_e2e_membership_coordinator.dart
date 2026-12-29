// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../../core/async/bounded.dart';
import '../../../core/errors/exceptions.dart';
import '../../../core/local_data/local_data_identity.dart';
import '../../../core/utils/log_ref.dart';
import '../../../features/e2e/application/devices_controller.dart';
import '../../e2e/protocol/protocol.dart';
import '../../e2e/device_profiles.dart';
import '../../e2e/add_code_relay.dart';
import '../../e2e/add_code_survivor.dart';
import '../../e2e/trusted_add_auto_survivor.dart';
import '../../e2e/trusted_add_auto_history.dart';
import '../../e2e/trusted_add_auto_relay.dart';
import '../../e2e/trusted_add_auto_diagnostics.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_event.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../hermes_e2e_devices.dart';
import '../hermes_e2e_gateway.dart';
import '../hermes_e2e_mailbox.dart';
import '../hermes_e2e_transport.dart';
import '../hermes_relay_protocol.dart';

/// Membership protocol work; runtime lifecycle authority stays in live callbacks.
final class HermesE2eMembershipCoordinator {
  HermesE2eMembershipCoordinator({
    required this.identity,
    required this.requireCurrent,
    required this.requireBinding,
    required this.gateway,
    required this.route,
    required this.routeAdmitted,
    required this.commitMembership,
    required this.elapsedMilliseconds,
    this.addAutoEvidence,
  });

  final LocalDataIdentity identity;
  final void Function() requireCurrent;
  final void Function(String) requireBinding;
  final Future<HermesE2eGateway> Function(String) gateway;
  final dynamic Function(String) route;
  final bool Function(String) routeAdmitted;
  final Future<void> Function(String, Map<String, dynamic>) commitMembership;
  final int Function() elapsedMilliseconds;
  final Future<Map<String, dynamic>> Function(
    String binding,
    Uri origin,
    Map<String, dynamic> request,
  )?
  addAutoEvidence;
  final _membershipLeaveChecks = <String, int>{};
  final _membershipLeaveWork = <String, Future<void>>{};
  final _addCodeEvidenceChecks = <String, int>{};
  final _autoEvidenceWork = <String, Future<void>>{};

  /// Snapshot joined by the runtime after its gateway and tick shutdown.
  List<Future<void>> get pendingLeaveWork =>
      _membershipLeaveWork.values.toList();

  Future<void> recoverAutoSurvivors(
    SecureProtocolStore store,
    BindingKeys keys,
    Map<String, dynamic> route,
  ) => _autoEvidenceWork.putIfAbsent(store.binding, () async {
    try {
      await _reconcileAutoSurvivors(store, keys, route);
    } on Object catch (error) {
      // Historical reconciliation cannot remove verified current admission.
      // The retained row/request is retried by the existing evidence cadence.
      final trace = AddAutoTrace(
        AddAutoOperation.read,
        AddAutoSide.survivor,
        phase: AddAutoPhase.recovery,
      );
      trace.failed(error);
      if (!(error is TimeoutException ||
          error is FormatException &&
              const {
                'request_in_flight',
                'quota_exceeded',
                'temporarily_unavailable',
                'unavailable',
                'delivery_unknown',
              }.contains(error.message))) {
        rethrow;
      }
    } finally {
      unawaited(_autoEvidenceWork.remove(store.binding));
    }
  });

  Future<void> _reconcileAutoSurvivors(
    SecureProtocolStore store,
    BindingKeys keys,
    Map<String, dynamic> route,
  ) async {
    final state = await store.readSnapshot();
    if (state['r7Survivors'] == null && state['r7OwnerHistory'] == null) return;
    final origin = Uri.parse(
      Uri.parse(route['url']).replace(scheme: 'https').origin,
    );
    final relay = TrustedAddAutoRelay(origin: origin);
    try {
      await TrustedAddAutoSurvivor(
        store: store,
        keys: keys,
        fetch: (request) =>
            addAutoEvidence?.call(store.binding, origin, request) ??
            relay.evidence(store.binding, request, survivor: true),
      ).reconcile();
      await reconcileAddAutoOwnerHistory(
        store: store,
        keys: keys,
        fetch: (request) =>
            addAutoEvidence?.call(store.binding, origin, request) ??
            relay.evidence(store.binding, request),
      );
    } finally {
      relay.close();
    }
  }

  Future<void> waitForMembershipRevision(
    String id,
    SecureProtocolStore store,
    HermesE2eGateway actor,
  ) async {
    final state = await store.readSnapshot();
    final change = state['deviceChange'];
    final candidate = change?['candidate'];
    if (candidate == null ||
        state['pendingRequests']?[change['planId']] == null ||
        state['listHash'] == hex(await sha256(canonical(candidate)))) {
      return;
    }
    // Register invalidates predecessor sessions. Bootstrap has already flushed
    // the exact saved commit; wait on that socket's event before reopening.
    // A close is only a wake: the next open still verifies the signed chain and
    // requires connector-authenticated evidence for the exact candidate.
    await membershipPhase(
      id,
      'membership_revision_wait',
      () => bounded(
        () async {
          for (var skipped = 0; skipped < 128; skipped++) {
            requireBinding(id);
            final frame = await actor.membershipRevisionFrame();
            if (frame['type'] == 'error') {
              exact(frame, ['type', 'code']);
              if (!{'unauthenticated', 'stale_epoch'}.contains(frame['code'])) {
                protocolFail('mailbox_unavailable');
              }
              protocolFail('stale_epoch');
            }
            exact(frame, ['type', 'id', 'hash', 'expires']);
            if (frame['type'] != 'stored') protocolFail('invalid_shape');
            requireHex(frame['id'], 16);
            requireHex(frame['hash'], 32);
            requireInteger(frame['expires']);
          }
          protocolFail('limit_exceeded');
        }(),
        within: const Duration(seconds: 20),
        onTimeout: LogEvents.apiHermesConnectTimedOut,
        fields: {'stage': LogValue.token('membership_revision_wait')},
      ),
    );
  }

  Future<T> membershipPhase<T>(
    String id,
    String stage,
    Future<T> Function() work,
  ) async {
    final watch = Stopwatch()..start();
    void record(LogEvent event, String state, [Object? error]) {
      AppLogger.instance.event(
        event,
        fields: {
          'stage': LogValue.token(stage),
          'state': LogValue.token(state),
          'gateway': LogValue.ref(LogRef.gateway(id)),
          'durationMs': LogValue.elapsed(watch.elapsed),
          if (error != null) ...{
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(
              error is LoggableError
                  ? error.errorCode
                  : error is TimeoutException
                  ? AppErrorCode.providerTimeout
                  : AppErrorCode.asyncReadFailed,
            ),
          },
        },
      );
    }

    record(LogEvents.apiHermesPathObserved, 'started');
    try {
      final result = await work();
      record(LogEvents.apiHermesPathObserved, 'ok');
      return result;
    } on Object catch (error) {
      record(
        error is TimeoutException
            ? LogEvents.apiHermesConnectTimedOut
            : LogEvents.apiHermesConnectDegraded,
        'unknown',
        error,
      );
      rethrow;
    }
  }

  Future<bool> reconcileExpiredAddCode(
    String id,
    HermesE2eGateway actor,
  ) async {
    final elapsed = elapsedMilliseconds();
    if (elapsed - (_addCodeEvidenceChecks[id] ?? -25000) < 25000) return false;
    final store = actor.transport.protocol.store;
    final before = await store.readSnapshot();
    _addCodeEvidenceChecks[id] = elapsed;
    await recoverAutoSurvivors(
      store,
      actor.transport.protocol.keys!,
      protocolMap(route(id)),
    );
    final automaticChanged =
        (await store.readSnapshot())['listHash'] != before['listHash'];
    final rows = before['addCodeSurvivors'] as Map?;
    if (rows == null ||
        !rows.values.any(
          (row) =>
              !{'terminal', 'committed'}.contains(row['state']) &&
              DateTime.now().millisecondsSinceEpoch >=
                  row['binding']['body']['expires'],
        )) {
      return automaticChanged;
    }
    _addCodeEvidenceChecks[id] = elapsed;
    final relay = AddCodeRelay(
      origin: Uri.parse(
        Uri.parse(route(id)['url']).replace(scheme: 'https').origin,
      ),
    );
    try {
      await AddCodeSurvivor(
        store: store,
        keys: actor.transport.protocol.keys!,
        relay: relay,
      ).reconcile();
    } finally {
      relay.close();
    }
    return (await store.readSnapshot())['listHash'] != before['listHash'];
  }

  Future<bool> syncLists(
    HermesMailboxSession mailbox,
    ProtocolClient protocol,
  ) async {
    final first = await protocol.store.readSnapshot();
    final history = first['r7VerifiedLists'] as List?;
    final restore =
        first['r7AcceptedIdentity'] is Map &&
        (history == null ||
            history.isEmpty ||
            history.length != first['list']['body']['epoch'] ||
            hex(await sha256(canonical(history.last))) != first['listHash']);
    if (restore) {
      return traceAddAuto(
        AddAutoOperation.read,
        AddAutoSide.survivor,
        () => _syncListPages(mailbox, protocol, first, restoreHistory: true),
        phase: AddAutoPhase.verified,
      );
    }
    return _syncListPages(mailbox, protocol, first, restoreHistory: false);
  }

  Future<bool> _syncListPages(
    HermesMailboxSession mailbox,
    ProtocolClient protocol,
    Map<String, dynamic> first, {
    required bool restoreHistory,
  }) async {
    final pinnedEpoch = first['list']['body']['epoch'] as int;
    var epoch = restoreHistory ? 0 : pinnedEpoch;
    final historical = <Map<String, dynamic>>[];
    for (var page = 0; page < 32; page++) {
      mailbox.send({'type': 'lists', 'after_epoch': epoch, 'limit': 32});
      final frame = await mailbox.next();
      exact(frame, ['type', 'lists', 'more']);
      if (frame['type'] != 'list_batch' ||
          frame['lists'] is! List ||
          frame['lists'].length > 32 ||
          frame['more'] is! bool) {
        protocolFail('invalid_shape');
      }
      for (final raw in frame['lists']) {
        final list = protocolMap(raw);
        if (restoreHistory && epoch < pinnedEpoch) {
          if (list['body']['epoch'] != epoch + 1) protocolFail('sequence_gap');
          historical.add(list);
          if (list['body']['epoch'] == pinnedEpoch) {
            await protocol.saveListHistory(historical);
          }
        } else {
          await protocol.installList(list, first['owner'] as String);
        }
        epoch = list['body']['epoch'] as int;
      }
      if (frame['more'] == false) {
        if (restoreHistory && epoch < pinnedEpoch) protocolFail('sequence_gap');
        return epoch != pinnedEpoch;
      }
      if (frame['lists'].isEmpty) {
        protocolFail('sequence_gap');
      }
    }
    protocolFail('limit_exceeded');
  }

  Future<void> stageMembership(
    SecureProtocolStore store,
    HermesE2eTransport transport,
    Map<String, dynamic> plan,
  ) async {
    final s = await store.readSnapshot();
    // A saved management reply can outlive the owner-signed transition it
    // proposed. It must not block the new epoch or mint another proposal.
    if ((plan['next_epoch'] as int) <= s['list']['body']['epoch']) return;
    if (plan['previous'] != s['listHash'] ||
        plan['next_epoch'] != (s['list']['body']['epoch'] as int) + 1) {
      protocolFail('revision_conflict');
    }
    // An invite cancel receipt acknowledges erasure; it cannot rotate keys.
    if (isTrustedAddCancellationHandle(s, plan)) {
      trustedAddEvent('cancel_receipt_observed', binding: store.binding);
      return;
    }
    final endpoint = transport.protocol.endpoint;
    if ((plan['remove'] as List).contains(endpoint)) {
      return;
    }
    if (s['normalProposal'] == plan['plan_id']) {
      return;
    }
    if (s['deviceChange']?['actionId'] == plan['clientActionId'] &&
        s['deviceChange']?['pairId'] == null &&
        plan['added'] == null) {
      // The local revoke request owns staging and waits for its proposal reply.
      // Auto-staging the same plan here submits a second identical proposal
      // before that request can continue. Other survivors retain this path.
      AppLogger.instance.event(
        LogEvents.apiHermesPathObserved,
        fields: {
          'stage': LogValue.token('membership_proposals'),
          'state': LogValue.token('request_owner'),
          'gateway': LogValue.ref(LogRef.gateway(store.binding)),
        },
      );
      return;
    }
    final keys = transport.protocol.keys!;
    if (!await saveAddCodeSurvivorPlan(store, plan)) {
      trustedAddEvent('terminal_plan_ignored', binding: store.binding);
      return;
    }
    if (!await saveAddAutoSurvivorPlan(
      store,
      plan,
      enabled: transport.protocol.addAutoEnabled,
    )) {
      return;
    }
    final proposal = await store.transaction((current) async {
      // Serialize staging with pin/key activation. A delayed old-epoch plan
      // must not recreate staging after another reader activated its successor.
      if ((plan['next_epoch'] as int) <= current['list']['body']['epoch']) {
        return null;
      }
      if (plan['previous'] != current['listHash']) {
        protocolFail('revision_conflict');
      }
      if (current['addCodeTerminalPlans']?[plan['plan_id']] != null ||
          {
            'cleanup',
            'terminal',
            'committed',
          }.contains(current['addCodeSurvivors']?[plan['plan_id']]?['state'])) {
        trustedAddEvent('terminal_plan_ignored', binding: store.binding);
        return null;
      }
      if (!requireAddAutoStaging(
        store,
        current,
        plan['plan_id'] as String,
        enabled: transport.protocol.addAutoEnabled,
      )) {
        return null;
      }
      return keys.proposeRotation(
        plan['plan_id'] as String,
        plan['next_epoch'] as int,
        plan['previous'] as String,
        retainAddCodeEvidence:
            plan['plan_binding'] != null ||
            current['r7Survivors']?[plan['plan_id']] != null,
        requireLive: () {
          if (!requireAddAutoStaging(
            store,
            current,
            plan['plan_id'] as String,
            enabled: transport.protocol.addAutoEnabled,
          )) {
            protocolFail('intent_invalidated');
          }
        },
      );
    });
    if (proposal == null) return;
    await store.transaction((s) async {
      if (!requireAddAutoStaging(
        store,
        s,
        plan['plan_id'] as String,
        enabled: transport.protocol.addAutoEnabled,
      )) {
        protocolFail('intent_invalidated');
      }
      final row = s['r7Survivors']?[plan['plan_id']];
      if (row != null) row['proposal'] = proposal;
    });
    final requestId = hex(randomBytes(16));
    await transport.enqueue('key_proposal', {
      'plan_id': plan['plan_id'],
      'proposal': proposal,
    }, requestId: requestId);
    final proposalHash = hex(await sha256(canonical(proposal)));
    await store.transaction((state) async {
      state['normalProposal'] = plan['plan_id'];
      if (plan['plan_binding'] != null) {
        state['normalProposalRequest'] = {
          'plan': plan['plan_id'],
          'id': requestId,
          'proposalHash': proposalHash,
        };
      }
    });
  }

  /// The screen sees fingerprints and bounded outcomes through a feature port.
  E2eDeviceActions devices(String id) {
    final store = SecureProtocolStore(
      identity: identity,
      binding: id,
      requireCurrent: () => requireBinding(id),
    );
    final keys = BindingKeys(
      SecureProtocolStore(
        identity: identity,
        binding: id,
        record: ProtocolRecord.authority,
        requireCurrent: () => requireBinding(id),
      ),
    );
    return HermesE2eDevices(
      store: store,
      keys: keys,
      gateway: () => gateway(id),
      commitAndReconnect: (body) => commitMembership(id, body),
    );
  }

  /// The leaving endpoint asks only for itself; the owner still signs removal.
  Future<String> requestMembershipLeave(String id) async {
    final watch = Stopwatch()..start();
    final store = SecureProtocolStore(
      identity: identity,
      binding: id,
      requireCurrent: requireCurrent,
    );
    final keys = BindingKeys(store.related(ProtocolRecord.authority));
    final state = await store.readSnapshot();
    if (await keys.ownerPublicKey() == state['owner']) return 'owner';
    final negotiation = await membershipPhase(
      id,
      'leave_negotiate',
      () => bounded(
        () async {
          final actor = await gateway(id);
          // Refresh the all-peer decision before submission. An absent capability
          // is unsupported; a deadline cannot establish a negative departure.
          await actor.request('protocol', membershipProtocolRequest());
          return actor;
        }(),
        within: const Duration(seconds: 5),
        onTimeout: LogEvents.apiE2eBindingRemovalTimedOut,
        fields: {'stage': LogValue.token('leave_negotiate')},
      ),
    );
    if (!negotiation.membershipLeaveSupported) return 'unsupported';
    final endpoint = (await keys.publicDevice())['id'];
    final result = await membershipPhase(
      id,
      'leave_submit',
      () => bounded(
        negotiation.request('membership_leave', {'endpoint': endpoint}),
        // Observed management replies take 3.0–3.5 seconds. Share the remaining
        // removal window instead of imposing a shorter second fixed deadline.
        // Reserve the final half second for local retirement/cleanup.
        within: const Duration(milliseconds: 7500) - watch.elapsed,
        onTimeout: LogEvents.apiE2eBindingRemovalTimedOut,
        fields: {'stage': LogValue.token('leave_submit')},
      ),
    );
    if (result['endpoint'] != endpoint) protocolFail('scope_mismatch');
    AppLogger.instance.event(
      LogEvents.apiHermesPathObserved,
      fields: {
        'stage': LogValue.token('leave_submit'),
        'state': LogValue.token('accepted'),
        'gateway': LogValue.ref(LogRef.gateway(id)),
      },
    );
    return 'accepted';
  }

  Map<String, dynamic> membershipProtocolRequest() => {
    'maxVersion': 3,
    'accept': [
      ...hermesRelaySupportedCapabilities.map((c) => c.wireName),
      'history_import_v1',
      'agent_credentials_v1',
      'agent_profile_v1',
      deviceProfilesCapability,
      'trusted_add_code_v1_r6',
      'membership_leave_v1',
    ],
  };

  Future<void> processMembershipLeaves(
    String id,
    HermesE2eGateway actor,
  ) async {
    if (_membershipLeaveWork.containsKey(id)) return;
    final keys = actor.transport.protocol.keys!;
    final state = await actor.transport.protocol.store.readSnapshot();
    if (await keys.ownerPublicKey() != state['owner']) return;
    if (state['addCodeOwner'] != null &&
        state['addCodeOwner']['state'] != 'terminal') {
      return;
    }
    if (actor.membershipLeavesChecked &&
        state['membershipLeavesPending'] != true &&
        actor.membershipLeaveSupported) {
      return;
    }
    final elapsed = elapsedMilliseconds();
    final interval =
        actor.membershipLeavesChecked && !actor.membershipLeaveSupported
        ? 25000
        : 5000;
    if (elapsed - (_membershipLeaveChecks[id] ?? -interval) < interval) return;
    _membershipLeaveChecks[id] = elapsed;
    if (!actor.membershipLeaveSupported) {
      await actor.request('protocol', membershipProtocolRequest());
    }
    if (!actor.membershipLeaveSupported) {
      actor.membershipLeavesChecked = true;
      return;
    }
    final actions = devices(id) as HermesE2eDevices;
    // An interrupted automatic revoke must resume its original intent. Adds
    // retain their independent consent and are reconciled before leave work.
    final authority = await actions.authority();
    final current = await actor.transport.protocol.store.readSnapshot();
    if (authority == E2eAddAuthority.ownerRequired ||
        authority == E2eAddAuthority.busy &&
            (current['deviceChange']?['endpoint'] == null ||
                current['deviceAdd'] != null ||
                current['activeMembership'] != null)) {
      return;
    }
    final requests = await actor.request('membership_leaves', {});
    await actor.transport.protocol.store.transaction((s) async {
      s['membershipLeavesPending'] =
          (requests['endpoints'] as List).isNotEmpty ||
          s['membershipLeaveHint'] != state['membershipLeaveHint'];
    });
    actor.membershipLeavesChecked = true;
    // Commit joins the current tick before replacing its actor. Keep this
    // bounded work outside that tick's await chain to avoid waiting on itself.
    final work = () async {
      try {
        await bounded(
          Future.wait(
            (requests['endpoints'] as List)
                .where(
                  (endpoint) => endpoint != actor.transport.protocol.endpoint,
                )
                .map((endpoint) async {
                  AppLogger.instance.event(
                    LogEvents.apiHermesPathObserved,
                    fields: {
                      'stage': LogValue.token('membership_leave'),
                      'state': LogValue.token('owner_removal_started'),
                      'gateway': LogValue.ref(LogRef.gateway(id)),
                      'endpoint': LogValue.ref(
                        LogRef.opaque(endpoint as String),
                      ),
                    },
                  );
                  final result = await actions.revoke(endpoint);
                  AppLogger.instance.event(
                    LogEvents.apiHermesPathObserved,
                    fields: {
                      'stage': LogValue.token('membership_leave'),
                      'state': LogValue.token(result.name),
                      'gateway': LogValue.ref(LogRef.gateway(id)),
                      'endpoint': LogValue.ref(LogRef.opaque(endpoint)),
                    },
                  );
                }),
          ),
          within: const Duration(seconds: 55),
          onTimeout: LogEvents.apiHermesConnectTimedOut,
          fields: {
            'stage': LogValue.token('membership_leave'),
            'gateway': LogValue.ref(LogRef.gateway(id)),
          },
        );
      } on Object catch (error) {
        AppLogger.instance.event(
          error is TimeoutException
              ? LogEvents.apiHermesConnectTimedOut
              : LogEvents.apiHermesConnectDegraded,
          fields: {
            'stage': LogValue.token('membership_leave'),
            'gateway': LogValue.ref(LogRef.gateway(id)),
            'reason': LogValue.token(e2eFailureReason(error)),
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
    }();
    _membershipLeaveWork[id] = work;
    unawaited(work.whenComplete(() => _membershipLeaveWork.remove(id)));
  }

  Future<void> queueMembershipCommit(
    String id,
    Map<String, dynamic> body,
  ) async {
    requireBinding(id);
    if (!routeAdmitted(id)) protocolFail('forbidden');
    final store = SecureProtocolStore(
      identity: identity,
      binding: id,
      requireCurrent: () => requireBinding(id),
    );
    final keys = BindingKeys(store.related(ProtocolRecord.authority));
    final state = await keys.activatePinned(store);
    final candidate = protocolMap(body['list']);
    final planId = body['plan_id'] as String;
    requireHex(planId, 16);
    final target = hex(await sha256(canonical(candidate)));
    void checkpoint(String status) => AppLogger.instance.event(
      LogEvents.apiHermesPathObserved,
      fields: {
        'stage': LogValue.token('membership_publish'),
        'state': LogValue.token(status),
        'gateway': LogValue.ref(LogRef.gateway(id)),
        'planId': LogValue.ref(LogRef.opaque(planId)),
        'epoch': LogValue.count(candidate['body']['epoch'] as int),
      },
    );
    checkpoint('started');
    // A pinned head still needs authenticated connector evidence; it does not
    // need another old-epoch commit. The reconnect below owns confirmation.
    if (state['listHash'] == target) {
      checkpoint('observed');
      return;
    }
    final change = state['deviceChange'];
    if (state['activeMembership'] != null ||
        change?['planId'] != planId ||
        change?['candidate'] == null ||
        canonicalString(change['candidate']) != canonicalString(candidate) ||
        change['previous'] != state['listHash']) {
      protocolFail('revision_conflict');
    }
    await verifyDeviceList(
      candidate,
      state['owner'],
      protocolMap(state['list']),
    );
    final endpoint = (await keys.publicDevice())['id'] as String;
    final connector = state['list']['body']['connector']['id'] as String;
    final protocol = ProtocolClient(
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
        // Fresh automatic-add authority is checked in
        // ProtocolClient's protected queue.
        addAutoEnabled: true,
      ),
    );
    // ProtocolClient reuses the saved request's exact wire. No new intent,
    // replacement keys, or ordinary application traffic enters this path.
    await protocol.queue({
      'kind': 'app_v3',
      'operation': 'membership_commit',
      'request_id': planId,
      'scope': protocolMap(state['appScope']),
      'body': body,
      'preview': null,
    }, now: DateTime.now().millisecondsSinceEpoch);
    checkpoint('queued');
  }
}
