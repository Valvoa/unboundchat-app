// SPDX-License-Identifier: MIT
part of 'hermes_e2e_gateway.dart';

/// Automatic device add shares serial ownership and socket retirement with
/// the ordinary actor.
extension HermesAddAutoGateway on HermesE2eGateway {
  bool _currentAutoNegotiation(Map<String, dynamic> state) {
    if (!transport.protocol.addAutoEnabled) return false;
    final negotiated = state['r7Negotiated'];
    final own = (state['list']['body']['devices'] as List).where(
      (device) => device['id'] == transport.protocol.endpoint,
    );
    return negotiated is Map &&
        own.length == 1 &&
        negotiated['endpoint'] == transport.protocol.endpoint &&
        negotiated['sign_key'] == own.single['sign_key'] &&
        negotiated['list_hash'] == state['listHash'];
  }

  bool _deferAutoPlanForNegotiation(
    Map<String, dynamic> payload,
    Map<String, dynamic> state,
  ) {
    final plan = payload['body'];
    if (payload['operation'] != 'membership_plan' ||
        (!plan.containsKey('add_auto_start') &&
            state['r7Survivors']?[plan['plan_id']] == null) ||
        plan['plan_binding'] != null ||
        state['normalProposal'] == plan['plan_id'] ||
        !transport.protocol.addAutoEnabled ||
        _currentAutoNegotiation(state)) {
      return false;
    }
    final offer = state['r7Offer'];
    final accepted = state['r7AcceptedIdentity'];
    final own = (state['list']['body']['devices'] as List).where(
      (device) => device['id'] == transport.protocol.endpoint,
    );
    final pending = offer is Map
        ? (state['pendingRequests']?[offer['request_id']])
        : null;
    if (offer is! Map ||
        accepted is! Map ||
        pending is! Map ||
        own.length != 1 ||
        offer['sign_key'] != own.single['sign_key'] ||
        offer['endpoint'] != transport.protocol.endpoint ||
        offer['endpoint'] != accepted['endpoint'] ||
        offer['sign_key'] != accepted['sign_key'] ||
        offer['list_hash'] != state['listHash'] ||
        pending['epoch'] != state['list']['body']['epoch']) {
      return false;
    }
    _autoPlanNegotiationPending();
    return true;
  }

  void _autoPlanNegotiationPending() {
    AppLogger.instance.event(
      LogEvents.apiHermesPathObserved,
      fields: {
        'stage': LogValue.token('membership_proposals'),
        'state': LogValue.token('negotiation_pending'),
        'gateway': LogValue.ref(
          LogRef.gateway(transport.protocol.store.binding),
        ),
      },
    );
  }

  Future<Map<String, dynamic>> _drainWaitingAutoPlans([
    Map<String, dynamic>? snapshot,
  ]) async {
    var state = snapshot ?? await transport.protocol.store.readSnapshot();
    final waiting = protocolMap(state['r7WaitingPlans'] ?? <String, dynamic>{});
    if (waiting.isEmpty) return state;
    for (final entry in waiting.entries) {
      final saved = state['r7Survivors']?[entry.key];
      if (saved == null ||
          const {'cleanup', 'terminal', 'committed'}.contains(saved['state'])) {
        // Old test builds saved unmarked plans. Without a signed start there
        // is no safe way to distinguish QR from an automatic-add
        // plan. Retire the journal
        // entry instead of staging without automatic-add checks or
        // waiting indefinitely.
        await traceAddAuto(
          AddAutoOperation.plan,
          AddAutoSide.survivor,
          () => transport.protocol.store.transaction((s) async {
            s['r7WaitingPlans']?.remove(entry.key);
            if ((s['r7WaitingPlans'] as Map?)?.isEmpty ?? false) {
              s.remove('r7WaitingPlans');
            }
          }),
          phase: AddAutoPhase.recovery,
          degradedOutcome: saved == null
              ? AddAutoFailure.upgradeRequired
              : null,
        );
        continue;
      }
      if (!_currentAutoNegotiation(state)) {
        _autoPlanNegotiationPending();
        return state;
      }
      _checkCurrent();
      final plan = {
        ...protocolMap(entry.value),
        'add_auto_start': saved['start'],
      };
      // The inbox previously authenticated this plan, and its signed start is
      // now saved. Reuse the ordinary staging verifier after negotiation ACK;
      // keeping the existing journal grants no mutation authority while waiting.
      await apply({
        'kind': 'app_v3',
        'operation': 'membership_plan',
        'request_id': plan['clientActionId'],
        'scope': null,
        'body': plan,
        'preview': null,
      });
      _checkCurrent();
      state = await transport.protocol.store.readSnapshot();
      if (state['r7Survivors']?[entry.key]?['proposal'] != null) {
        _rememberAddCodePlan(plan);
      }
      await transport.flush();
    }
    await transport.protocol.store.transaction((s) async {
      if ((s['r7WaitingPlans'] as Map?)?.isEmpty ?? false) {
        s.remove('r7WaitingPlans');
      }
    });
    return transport.protocol.store.readSnapshot();
  }

  Future<void> _drainAutoNotices() async {
    if (_deferredAutoNotices.isEmpty) return;
    final notices = List<Map<String, dynamic>>.of(_deferredAutoNotices);
    _deferredAutoNotices.clear();
    for (final frame in notices) {
      await _autoNotice(frame);
    }
  }

  Future<Map<String, dynamic>?> _autoProposalRequest(
    Map<String, dynamic> state,
    Map<String, dynamic> body,
  ) async {
    final plan = body['plan_id'];
    final proposal = state['r7Survivors']?[plan]?['proposal'];
    if (state['normalProposal'] != plan ||
        proposal == null ||
        canonicalString(proposal) != canonicalString(body['proposal'])) {
      return null;
    }
    // Runtime staging predates the foreground RPC. Its pending request hash
    // proves the exact operation, body, scope and ID; reuse that durable job
    // even when its authenticated echo has not arrived yet.
    for (final entry in (state['pendingRequests'] as Map).entries) {
      final hash = hex(
        await sha256(
          canonical({
            'kind': 'app_v3',
            'operation': 'key_proposal',
            'request_id': entry.key,
            'scope': state['appScope'],
            'body': body,
            'preview': null,
          }),
        ),
      );
      if (entry.value['epoch'] == state['list']['body']['epoch'] &&
          entry.value['requestHash'] == hash) {
        return {
          'plan': plan,
          'id': entry.key,
          'proposalHash': hex(await sha256(canonical(proposal))),
        };
      }
    }
    return null;
  }

  /// Current-member list transport only; provisional joiners use Pair pages.
  Future<List<Map<String, dynamic>>> addAutoHistory() => _serial(
    () => traceAddAuto(AddAutoOperation.chain, AddAutoSide.owner, () async {
      final initial = await transport.protocol.store.readSnapshot();
      final chain = <Map<String, dynamic>>[];
      Map<String, dynamic>? previous;
      for (var page = 0; page < 32; page++) {
        mailbox.send({
          'type': 'lists',
          'after_epoch': chain.length,
          'limit': 32,
        });
        final response = await _nextReply();
        exact(response, ['type', 'lists', 'more']);
        if (response['type'] != 'list_batch' ||
            response['lists'] is! List ||
            response['lists'].length > 32 ||
            response['more'] is! bool) {
          protocolFail('invalid_shape');
        }
        for (final raw in response['lists']) {
          final list = protocolMap(raw);
          await verifyDeviceList(list, initial['owner'], previous);
          if (list['body']['binding'] != transport.protocol.store.binding ||
              list['body']['connector']['id'] !=
                  initial['list']['body']['connector']['id'] ||
              list['body']['connector']['sign_key'] !=
                  initial['list']['body']['connector']['sign_key']) {
            protocolFail('untrusted_signer');
          }
          chain.add(list);
          previous = list;
        }
        if (response['more'] == false) {
          if (chain.isEmpty ||
              hex(await sha256(canonical(chain.last))) != initial['listHash']) {
            protocolFail('list_rollback');
          }
          await transport.protocol.saveListHistory(chain);
          return chain;
        }
        if (response['lists'].isEmpty) protocolFail('sequence_gap');
      }
      return protocolFail('limit_exceeded');
    }),
  );

  Future<Map<String, dynamic>> addAutoFrame(
    Map<String, dynamic> frame,
  ) => _serial(
    () => traceAddAuto(AddAutoOperation.publish, AddAutoSide.owner, () async {
      TrustedAddAutoAdapter.checkFrame(frame);
      if (![
        'add_auto_group_put',
        'add_auto_group_inspect',
        'add_auto_member_fetch',
      ].contains(frame['type'])) {
        protocolFail('forbidden');
      }
      final state = await transport.protocol.store.readSnapshot();
      final op = state['addAuto'];
      if (op == null ||
          op['owner'] != true ||
          op['fence'] != null ||
          op['group'] !=
              (frame['group_id'] ?? frame['request']?['body']?['group_id'])) {
        protocolFail('intent_invalidated');
      }
      if (frame['type'] == 'add_auto_group_put' &&
          (!transport.protocol.addAutoEnabled ||
              state['r7Negotiated'] == null ||
              state['r7Negotiated']['list_hash'] != state['listHash'] ||
              op['creationDisabled'] == true ||
              transport.protocol.store.isAddAutoCreationDisabled(
                op['group'] as String,
              ) ||
              transport.protocol.store.isAddAutoRejected(
                op['group'] as String,
              ))) {
        protocolFail('upgrade_required');
      }
      mailbox.send(frame);
      final expected = switch (frame['type']) {
        'add_auto_group_put' => 'add_auto_group_stored',
        'add_auto_group_inspect' => 'add_auto_group_state',
        _ => null,
      };
      for (var n = 0; n < 128; n++) {
        final response = await _nextFrame();
        if (response['type'] == 'add_auto_notice') {
          await _autoNotice(response);
          continue;
        }
        if (response['type'] == 'add_code_notice') {
          await _codeNotice(response);
          continue;
        }
        if (response['type'] == 'stored') continue;
        TrustedAddAutoAdapter.checkFrame(response);
        if (response['type'] == 'error') protocolFail('delivery_unknown');
        if (expected == null) {
          if (![
                'add_auto_read_pending',
                'add_auto_evidence_result',
              ].contains(response['type']) ||
              response['request_id'] !=
                  frame['request']['body']['request_id']) {
            protocolFail('receipt_mismatch');
          }
        } else if (response['type'] != expected ||
            response['group_id'] != frame['group_id'] ||
            response['route_hash'] != frame['route_hash']) {
          protocolFail('receipt_mismatch');
        }
        return response;
      }
      return protocolFail('limit_exceeded');
    }),
  );

  Future<void> _autoNotice(
    Map<String, dynamic> frame,
  ) => traceAddAuto(AddAutoOperation.notice, AddAutoSide.survivor, () async {
    final state = await transport.protocol.store.readSnapshot();
    final keys = transport.protocol.keys!;
    var device = await keys.publicDevice();
    final accepted = state['r7AcceptedIdentity'];
    final enrollment = state['addAuto'];
    if (accepted == null &&
        transport.protocol.addAutoEnabled &&
        enrollment?['owner'] == false &&
        enrollment?['state'] == 'paired' &&
        enrollment?['device']?['id'] == device['id'] &&
        enrollment?['device']?['sign_key'] == device['sign_key']) {
      await transport.protocol.store.requireAddCodeAdmission(state);
      // A new member's cached Pair notices can arrive during the initial
      // snapshot, before its first ordinary protocol request advertises
      // decoder acceptance. Retain bounded wire only; grant no authority
      // until that durable acceptance exists and every verifier runs.
      TrustedAddAutoAdapter.checkFrame(frame);
      final duplicate = _deferredAutoNotices.where(
        (saved) =>
            saved['envelope']['header']['id'] ==
            frame['envelope']['header']['id'],
      );
      if (duplicate.isNotEmpty) {
        if (canonicalString(duplicate.single) != canonicalString(frame)) {
          protocolFail('idempotency_conflict');
        }
      } else {
        if (_deferredAutoNotices.length >= 128) protocolFail('limit_exceeded');
        _deferredAutoNotices.add(frame);
      }
      addCodeEvent(AddCodeOperation.reconcile, 'decoder_negotiation_pending');
      return;
    }
    if (accepted is! Map ||
        accepted['endpoint'] != device['id'] ||
        accepted['sign_key'] != device['sign_key']) {
      protocolFail('upgrade_required');
    }
    var recipient = await keys.recipient();
    final group = frame['group_id'];
    final op = state['addAuto'];
    final predecessor = op?['group'] == group
        ? (op?['chain'] as List?)?.last
        : null;
    final savedDevice = predecessor == null
        ? null
        : (predecessor['body']['devices'] as List)
              .where((d) => d['id'] == device['id'])
              .firstOrNull;
    final target = frame['envelope']?['header']?['recipients']?[0];
    if (target?['key_id'] != device['key_id'] && savedDevice != null) {
      recipient = await keys.addCodeEvidenceRecipient(
        group as String,
        'predecessor',
      );
      device = protocolMap(savedDevice);
    }
    final payload = await openTrustedAddAuto(
      frame,
      connector: protocolMap(
        (predecessor ?? state['list'])['body']['connector'],
      ),
      device: device,
      recipient: recipient,
      binding: transport.protocol.store.binding,
      group: group as String,
    );
    if (payload['operation'] == 'plan_start') {
      await saveAddAutoPlanStart(
        transport.protocol.store,
        protocolMap(payload['body']),
      );
      await _drainWaitingAutoPlans();
    }
    await _saveAutoDelivery(group, payload, frame['envelope']['header']['id']);
  });

  Future<void> _autoAppReply(Map<String, dynamic> payload) async {
    final body = protocolMap(payload['body']);
    TrustedAddAutoAdapter.checkAppBody(payload['operation'], body);
    final group = switch (payload['operation']) {
      'trusted_add_auto_offer_result' => body['request']['body']['group_id'],
      'trusted_add_auto_authorization_result' =>
        body['authorization']?['group_id'],
      _ => null,
    };
    if (group == null) return;
    await _saveAutoDelivery(group, {
      'operation': payload['operation'] == 'trusted_add_auto_offer_result'
          ? 'offer_bundle'
          : 'authorization',
      'body': payload['operation'] == 'trusted_add_auto_offer_result'
          ? body
          : body['authorization'],
    }, payload['request_id']);
  }

  Future<void> _saveAutoDelivery(
    dynamic group,
    Map<String, dynamic> payload,
    dynamic id,
  ) async {
    await traceAddAuto(
      AddAutoOperation.notice,
      AddAutoSide.owner,
      () => transport.protocol.store.transaction((state) async {
        final op = state['addAuto'];
        if (op == null || op['group'] != group || op['owner'] != true) return;
        final notices = protocolMap(op['notices'] ?? <String, dynamic>{});
        final operation = payload['operation'] as String;
        final old = notices[operation];
        if (old != null &&
            operation != 'status_changed' &&
            operation != 'evidence' &&
            canonicalString(old['body']) != canonicalString(payload['body'])) {
          protocolFail('idempotency_conflict');
        }
        notices[operation] = payload;
        op['notices'] = notices;
      }),
    );
    // Raw arrival can precede this transaction and has its own deduplication.
    // Wake the owner only after the authenticated payload is durable.
    AddCodeDelivery.authenticated(
      transport.protocol.store.binding,
      group as String,
      payload,
    );
  }
}
