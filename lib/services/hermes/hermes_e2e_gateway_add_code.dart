// SPDX-License-Identifier: MIT
part of 'hermes_e2e_gateway.dart';

/// Add-code notices share the actor's reader and never advance App cursors.
extension _HermesAddCodeNotices on HermesE2eGateway {
  Future<Map<String, dynamic>?> _preparedAddCodePlan(
    Map<String, dynamic> body,
  ) async {
    final plan = _addCodePlans[body['clientActionId']];
    if (plan == null || body['pair_id'] == null) return null;
    final state = await transport.protocol.store.readSnapshot();
    if (plan['previous'] != state['listHash'] ||
        plan['next_epoch'] != state['list']['body']['epoch'] + 1 ||
        (plan['plan_binding']?['body']?['pair_id'] ??
                state['r7Survivors']?[plan['plan_id']]?['start']?['body']?['pair_id']) !=
            body['pair_id'] ||
        plan['next_epoch'] != (body['expectedEpoch'] as int) + 1 ||
        canonicalString(plan['remove']) != canonicalString(body['remove'])) {
      return null;
    }
    return plan;
  }

  void _rememberAddCodePlan(Map<String, dynamic> plan) {
    final action = plan['clientActionId'] as String;
    final old = _addCodePlans[action];
    if (old != null) {
      if (old['plan_id'] != plan['plan_id'] ||
          canonicalString(old['plan_binding']) !=
              canonicalString(plan['plan_binding'])) {
        protocolFail('idempotency_conflict');
      }
      // A prepared push can cross the ordinary acknowledgment of our proposal.
      // Preserve that acknowledgment instead of repeating its request.
      if ((old['proposals'] as List).length >
          (plan['proposals'] as List).length) {
        return;
      }
    }
    if (_addCodePlans.length >= 32 && old == null) {
      _addCodePlans.remove(_addCodePlans.keys.first);
    }
    _addCodePlans[action] = plan;
    _preparedCodeNoticeNeedsFetch = false;
  }

  Future<Map<String, dynamic>?> _acceptedAddCodeProposal(
    Map<String, dynamic> body,
  ) async {
    final state = await transport.protocol.store.readSnapshot();
    final plans = _addCodePlans.values.where(
      (plan) =>
          plan['plan_id'] == body['plan_id'] &&
          plan['previous'] == state['listHash'] &&
          plan['next_epoch'] == state['list']['body']['epoch'] + 1 &&
          (plan['proposals'] as List).any(
            (proposal) =>
                canonicalString(proposal) == canonicalString(body['proposal']),
          ),
    );
    // Only the connector's authenticated echo acknowledges a proposal. Local
    // staging, hints and an old epoch cannot satisfy an outstanding request.
    return plans.isEmpty ? null : plans.single;
  }

  Future<Map<String, dynamic>> _nextFrame() async {
    for (var skipped = 0; skipped < 128; skipped++) {
      final frame = await _mailboxFrame();
      final pending = _deferredErase;
      if (frame['type'] != 'erased' || pending == null) return frame;
      exact(frame, ['type']);
      _deferredErase = null;
      _eraseAcknowledged(pending.epoch, pending.through);
    }
    return protocolFail('limit_exceeded');
  }

  Future<Map<String, dynamic>> _mailboxFrame() async {
    final frame = await mailbox.next();
    if (frame['type'] == 'stored') transport.stored(frame);
    if (frame['type'] == 'publish_refused') transport.refused(frame);
    AppLogger.instance.event(
      LogEvents.apiHermesPathObserved,
      fields: {
        'stage': LogValue.token('mailbox_frame'),
        'state': LogValue.token(
          const {
                'batch',
                'erased',
                'list_batch',
                'stored',
                'error',
                'publish_refused',
                'pair',
                'add_code_notice',
                'add_auto_notice',
              }.contains(frame['type'])
              ? frame['type'] as String
              : 'other',
        ),
      },
    );
    final id = frame['envelope']?['header']?['id'];
    if ({
          'pair',
          'add_code_notice',
          'add_auto_notice',
        }.contains(frame['type']) &&
        id is String) {
      _pendingCodeFrames.remove(id);
      if (_consumedCodeFrames.length >= 128) {
        _consumedCodeFrames.remove(_consumedCodeFrames.first);
      }
      _consumedCodeFrames.add(id);
    }
    return frame;
  }

  void _codeFrameAvailable(String id) {
    if (_closed || _consumedCodeFrames.contains(id)) return;
    _pendingCodeFrames.add(id);
    final wake = _codeFrameWake;
    _codeFrameWake = Completer<void>();
    wake.complete();
    if (_requestId != null) {
      AppLogger.instance.event(
        LogEvents.apiHermesPathObserved,
        fields: {
          'stage': LogValue.token('request_wait'),
          'state': LogValue.token('notice_wake'),
        },
      );
    }
    if (_codeDrainQueued) return;
    _codeDrainQueued = true;
    // Share serial ownership with every RPC. A hint may arrive while its frame
    // is already being read; the consumed-ID check prevents an empty wait.
    unawaited(
      _serial(() async {
        try {
          for (var skipped = 0; _pendingCodeFrames.isNotEmpty; skipped++) {
            if (skipped >= 128) protocolFail('limit_exceeded');
            final frame = await _nextFrame();
            if (frame['type'] == 'error') _mailboxFailure(frame['code']);
            if (frame['type'] == 'publish_refused') {
              _mailboxFailure('idempotency_conflict');
            }
            if (frame['type'] == 'stored') {
              exact(frame, ['type', 'id', 'hash', 'expires']);
              requireHex(frame['id'], 16);
              requireHex(frame['hash'], 32);
              requireInteger(frame['expires']);
              continue;
            }
            if (frame['type'] == 'add_auto_notice') {
              await _autoNotice(frame);
              continue;
            }
            if (frame['type'] != 'add_code_notice') {
              protocolFail('invalid_shape');
            }
            await _codeNotice(frame);
            if (frame['pair_id'] != null && _preparedCodeNoticeNeedsFetch) {
              _preparedCodeNoticeNeedsFetch = false;
              // Fetch the ordinary survivor plan once on its transition wake.
              // No timer interval or status-read allowance changes.
              await _poll();
            }
          }
        } finally {
          _codeDrainQueued = false;
        }
      }).catchError((Object error) {
        // _serial records the typed failure and retires the socket. Runtime
        // reconnect owns catch-up; missing delivery remains unknown.
        AppLogger.instance.event(
          error is TimeoutException
              ? LogEvents.apiAddCodeTimedOut
              : LogEvents.apiAddCodeDegraded,
          fields: {
            'stage': LogValue.token('add_code_r6'),
            'operation': LogValue.token('reconcile'),
            'state': LogValue.token('notice_reader_unavailable'),
            'side': LogValue.token('owner'),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(
              error is TimeoutException
                  ? AppErrorCode.e2ePairingOutcomeUnknown
                  : AppErrorCode.e2eAddCodeUnavailable,
            ),
          },
        );
      }),
    );
  }

  Future<String> _codeNotice(Map<String, dynamic> frame) async {
    final payload = await openHermesAddCode(frame, transport.protocol);
    AppLogger.instance.event(
      LogEvents.apiHermesPathObserved,
      fields: {
        'stage': LogValue.token('add_code_notice'),
        'state': LogValue.token(
          const {
                'plan_binding',
                'terminal_result',
                'status_changed',
                'owner_status',
                'owner_plan',
                'join_status',
              }.contains(payload['operation'])
              ? payload['operation'] as String
              : 'other',
        ),
      },
    );
    if (!{
      'plan_binding',
      'terminal_result',
      'status_changed',
      'owner_status',
      'owner_plan',
      'join_status',
    }.contains(payload['operation'])) {
      protocolFail('invalid_shape');
    }
    if (payload['operation'] == 'join_status') {
      // A retained bootstrap observation may cross installation and arrive on
      // the ordinary socket during erase. It is only a delivery hint here:
      // the joiner service still owns request correlation and receipt authority.
      final status = protocolMap(payload['body']);
      exact(status, [
        'request_id',
        'offer_hash',
        'transcript_hash',
        'state',
        'missing_survivors',
        'approval',
        'plan_binding',
        'list',
        'receipt',
        'terminal',
      ]);
      requireHex(status['request_id'], 16);
      requireHex(status['offer_hash'], 32);
      if (status['transcript_hash'] != null) {
        requireHex(status['transcript_hash'], 32);
      }
      requireInteger(status['missing_survivors']);
      if (!{
        'offered',
        'joining',
        'comparing',
        'joiner_confirmed',
        'approved',
        'staging',
        'committed',
        'cancelled',
        'expired',
        'stale',
        'failed',
      }.contains(status['state'])) {
        protocolFail('invalid_shape');
      }
    } else if ({'owner_status', 'owner_plan'}.contains(payload['operation'])) {
      final prepared = payload['operation'] == 'owner_plan';
      final body = protocolMap(payload['body']);
      if (prepared) exact(body, ['status', 'plan']);
      final status = prepared ? protocolMap(body['status']) : body;
      validateAddCodeOwnerStatus(status);
      if (status['pair_id'] != frame['pair_id']) protocolFail('scope_mismatch');
      _addCodeEvidencePair = frame['pair_id'] as String;
      if (prepared) {
        final plan = protocolMap(body['plan']);
        if (plan['plan_binding'] == null ||
            canonicalString(plan['plan_binding']) !=
                canonicalString(status['plan_binding']) ||
            plan['plan_id'] != status['plan_id']) {
          protocolFail('scope_mismatch');
        }
        final message = {
          'kind': 'app_v3',
          'operation': 'membership_plan',
          'request_id': plan['clientActionId'],
          'scope': null,
          'body': plan,
          'preview': null,
        };
        // Use the ordinary plan validator and staging path. The authenticated
        // envelope changes delivery only; signatures, CAS and survivor keys
        // retain their existing owners and no App cursor advances here.
        final state = await transport.protocol.store.readSnapshot();
        transport.protocol.validatePayload(
          message,
          state['list']['body']['connector']['id'] as String,
        );
        await apply(message);
        _rememberAddCodePlan(plan);
        await transport.flush();
        addCodeEvent(AddCodeOperation.reconcile, 'prepared_plan_pushed');
      }
      if (status['plan_binding'] != null &&
          status['approval'] != null &&
          status['receipt'] == null &&
          !_addCodePlans.containsKey(
            status['approval']['body']['approval_action_id'],
          )) {
        _preparedCodeNoticeNeedsFetch = true;
      }
      if (!addCodeOwnerPassSupported) {
        // The frozen descriptor rejects new names. This authenticated notice
        // acknowledges our additive accept-list opt-in without changing it.
        addCodeOwnerPassSupported = true;
        addCodeEvent(
          AddCodeOperation.reconcile,
          'owner_pass_negotiated',
          enabled: true,
        );
      }
      AddCodeDelivery.authenticated(
        transport.protocol.store.binding,
        frame['pair_id'],
        status,
      );
    } else if (payload['operation'] == 'plan_binding') {
      final plan = protocolMap(payload['body']);
      if (plan['body']?['pair_id'] != frame['pair_id']) {
        protocolFail('scope_mismatch');
      }
      _preparedCodeNoticeNeedsFetch = !_addCodePlans.values.any(
        (known) => known['plan_id'] == plan['body']['plan_id'],
      );
    } else if (payload['operation'] == 'terminal_result') {
      final status = protocolMap(payload['body']);
      if (status['pair_id'] != frame['pair_id']) protocolFail('scope_mismatch');
      _addCodeEvidencePair = frame['pair_id'] as String;
      AddCodeDelivery.authenticated(
        transport.protocol.store.binding,
        frame['pair_id'],
        status,
      );
    }
    // Hints still grant no authority. The service verifies signed evidence;
    // reconnects retain independent status reads for missed delivery.
    addCodeEvent(AddCodeOperation.reconcile, 'notice_observed');
    AddCodeDelivery.delivered(
      transport.protocol.store.binding,
      frame['pair_id'],
      frame['envelope']['header']['id'],
    );
    return payload['operation'] as String;
  }
}
