// SPDX-License-Identifier: MIT
part of 'trusted_add_auto_session.dart';

/// Secret-free, saved-recipient reads remain legal after capability rollback.
extension TrustedAddAutoEvidenceSession on TrustedAddAutoSession {
  Future<void> planStart(Map<String, dynamic> start, int generation) => _trace(
    AddAutoOperation.plan,
    () => store.transaction((state) async {
      final op = await _current(state, generation);
      final submission = protocolMap(
        owner ? op['authorization'] : op['submission'],
      );
      final t = protocolMap(submission['proof']['transcript']);
      final key = t['connector_sign'] as String;
      await TrustedAddAuto.verifyMessage('plan-start', start, key);
      TrustedAddAutoSession.match(protocolMap(start['body']), {
        ...protocolMap(submission['acceptance']['body']),
        'acceptance_hash': await TrustedAddAuto.hash(submission['acceptance']),
        'next_epoch':
            (submission['acceptance']['body']['predecessor_epoch'] as int) + 1,
        if (owner) 'approval_hash': await TrustedAddAuto.hash(op['approval']),
      });
      if (op['start'] != null &&
          canonicalString(op['start']) != canonicalString(start)) {
        protocolFail('idempotency_conflict');
      }
      await _current(state, generation);
      op['start'] = start;
    }),
  );

  Future<Map<String, dynamic>> evidenceRequest(
    int generation, {
    String? requestId,
  }) => _trace(
    AddAutoOperation.read,
    () => store.transaction((state) async {
      final op = _evidenceOperation(state);
      // Rejected operations retain narrow evidence rights. They cannot regain
      // installation/approval authority by fetching a valid committed receipt.
      if (op['generation'] != generation &&
          op['generation'] != generation + 1) {
        protocolFail('intent_invalidated');
      }
      final r = protocolMap(
        owner ? op['creation']['request']['body'] : op['request']['body'],
      );
      final t = owner
          ? (op['authorization']?['proof']?['transcript'])
          : (op['submission']?['proof']?['transcript']);
      final requester = owner ? r['requester'] : op['device']['id'];
      final request = await evidenceReader.request(
        state,
        side: side,
        endpoint: requester as String,
        group: op['group'] as String,
        previous: op['evidenceRequest'] == null
            ? null
            : protocolMap(op['evidenceRequest']),
        create: () async => _endpointSigned('evidence-request', {
          ...TrustedAddAuto.mode,
          'group_id': op['group'],
          'binding': r['binding'],
          'pair_id': owner && t == null ? null : op['pairId'],
          'transcript_hash': t == null ? null : await TrustedAddAuto.hash(t),
          'device_id': requester,
          'request_id': requestId ?? hex(randomBytes(16)),
          'recipient': owner ? 'predecessor' : 'reserved',
          // Adapter section 7 retains A's group-level predecessor right for
          // the binding lifetime. A plan-scoped read unnecessarily spends the
          // six/minute survivor allowance and can strand A after socket loss.
          'plan_id': owner ? null : op['start']?['body']?['plan_id'],
          'plan_start_hash': owner || op['start'] == null
              ? null
              : await TrustedAddAuto.hash(op['start']),
          'predecessor_epoch': r['predecessor_epoch'],
          'predecessor_hash': r['predecessor_hash'],
        }),
      );
      op['evidenceRequest'] = request;
      return request;
    }),
  );

  /// This transaction serializes receipt installation with rejection. A later
  /// verified head wins over historical enrollment, including on replay.
  Future<String> evidence(
    Map<String, dynamic> result,
    int generation,
  ) => _trace(
    AddAutoOperation.install,
    () => store.transaction((state) async {
      final op = _evidenceOperation(state);
      final request = protocolMap(op['evidenceRequest']);
      final creation = protocolMap(
        owner ? op['creation']['request'] : op['request'],
      );
      final r = protocolMap(creation['body']);
      final chain = (op['chain'] as List? ?? []).map(protocolMap).toList();
      // MAC-bound provisional context permits outcome reads before chain
      // completion. It cannot authorize positive installation or a nonce.
      final key = chain.isEmpty
          ? op['publicQr']['connector_sign'] as String
          : chain.last['body']['connector']['sign_key'] as String;
      await TrustedAddAuto.verifyMessage('evidence-result', result, key);
      final b = protocolMap(result['body']);
      TrustedAddAutoSession.match(b, {
        ...TrustedAddAuto.mode,
        'group_id': op['group'],
        'request': request['body'],
      });
      final shared = state['r7EvidenceReads']?[request['body']['device_id']];
      if (shared != null &&
          canonicalString(shared['request']) == canonicalString(request)) {
        final old = shared['evidence'];
        if (old != null && canonicalString(old) != canonicalString(result)) {
          protocolFail('idempotency_conflict');
        }
        shared['evidence'] = result;
      }
      final outcome = b['state'] as String;
      if (outcome == 'committed' && op['terminal'] != null) {
        protocolFail('idempotency_conflict');
      }
      if (outcome == 'pending' || outcome == 'unavailable') {
        op['lastObservation'] = result;
        op.remove('evidenceRequest');
        return outcome;
      }
      if (outcome == 'noncommitted') {
        final terminal = protocolMap(b['terminal']);
        await TrustedAddAuto.verifyMessage('terminal-receipt', terminal, key);
        TrustedAddAutoSession.match(protocolMap(terminal['body']), {
          ...TrustedAddAuto.mode,
          'group_id': op['group'],
          'binding': r['binding'],
          'predecessor_epoch': r['predecessor_epoch'],
          'predecessor_hash': r['predecessor_hash'],
        });
        final known = protocolMap(request['body']);
        for (final field in ['pair_id', 'transcript_hash']) {
          if (known[field] != null && terminal['body'][field] != known[field]) {
            protocolFail('scope_mismatch');
          }
        }
        final terminalBody = protocolMap(terminal['body']);
        if (!owner && terminalBody['selected_revision'] != 7) {
          protocolFail('scope_mismatch');
        }
        if (terminalBody['selected_revision'] == 7) {
          TrustedAddAutoSession.match(terminalBody, {
            if (op['pairId'] != null) 'pair_id': op['pairId'],
            if (op['offerHash'] != null) 'offer_hash': op['offerHash'],
          });
        }
        final start = op['start'] ?? b['start'];
        if (start != null) {
          if (op['start'] != null &&
              b['start'] != null &&
              canonicalString(op['start']) != canonicalString(b['start'])) {
            protocolFail('scope_mismatch');
          }
          final submission = protocolMap(
            owner ? op['authorization'] : op['submission'],
          );
          await TrustedAddAuto.verifyMessage(
            'plan-start',
            protocolMap(start),
            key,
          );
          TrustedAddAutoSession.match(protocolMap(start['body']), {
            ...protocolMap(submission['acceptance']['body']),
            'acceptance_hash': await TrustedAddAuto.hash(
              submission['acceptance'],
            ),
            if (owner)
              'approval_hash': await TrustedAddAuto.hash(op['approval']),
          });
          await TrustedAddAuto.verifyTerminal(
            terminal,
            protocolMap(start),
            key,
          );
          if (b['plan'] != null) {
            await TrustedAddAuto.verifyMessage(
              'plan-binding',
              protocolMap(b['plan']),
              key,
            );
            TrustedAddAutoSession.match(protocolMap(b['plan']['body']), {
              ...protocolMap(start['body']),
              'plan_start_hash': await TrustedAddAuto.hash(start),
            });
          }
        } else if ((terminalBody['plans'] as List).isNotEmpty ||
            b['plan'] != null) {
          protocolFail('scope_mismatch');
        }
        if (op['terminal'] != null &&
            canonicalString(op['terminal']) != canonicalString(terminal)) {
          protocolFail('idempotency_conflict');
        }
        if (op['state'] == 'paired') protocolFail('idempotency_conflict');
        if (start != null) op['start'] = start;
        op['terminal'] = terminal;
        op['state'] = 'noncommitted';
        _eraseBearer(op);
        return outcome;
      }
      if (chain.isEmpty) protocolFail('list_rollback');
      final predecessor = chain.last;
      final submission = protocolMap(
        owner ? op['authorization'] : op['submission'],
      );
      if (canonicalString(b['acceptance']) !=
              canonicalString(submission['acceptance']) ||
          canonicalString(b['label']) != canonicalString(submission['label']) ||
          owner &&
              canonicalString(b['approval']) !=
                  canonicalString(op['approval'])) {
        protocolFail('scope_mismatch');
      }
      await TrustedAddAuto.verifyCommit(
        protocolMap(b['receipt']),
        protocolMap(b['plan']),
        protocolMap(b['start']),
        protocolMap(b['acceptance']),
        protocolMap(b['approval']),
        predecessor,
        protocolMap(b['list']),
      );
      final receipt = protocolMap(b['receipt']['body']);
      final t = protocolMap(submission['proof']['transcript']);
      TrustedAddAutoSession.match(receipt, {
        ...TrustedAddAuto.mode,
        'group_id': op['group'],
        'binding': r['binding'],
        'pair_id': t['pair_id'],
        'offer_hash': t['offer_hash'],
        'transcript_hash': await TrustedAddAuto.hash(t),
        'device': t['device'],
        'predecessor_epoch': r['predecessor_epoch'],
        'predecessor_hash': r['predecessor_hash'],
        'expires': r['expires'],
        'label_hash': await TrustedAddAuto.hash(submission['label']),
      });
      await TrustedAddAuto.verifyEvent(
        protocolMap(b['event']),
        protocolMap(b['metadata']),
        protocolMap(b['label']),
        protocolMap(b['receipt']),
        r['requester'],
        r['issued'],
        key,
      );
      final rejected = await _rejected(op, generation);
      if (op['intent'] == null && !rejected) protocolFail('intent_invalidated');
      final current = state['list'];
      final next = protocolMap(b['list']);
      final later =
          current != null && current['body']['epoch'] > next['body']['epoch'];
      op['committedEvidence'] = result;
      if (rejected) {
        op['state'] = 'rejected_commit';
        state['addAutoContentBlocked'] = !owner;
        _eraseBearer(op);
        return 'local_rejected';
      }
      if (later) {
        op['state'] = 'membership_superseded';
        _eraseBearer(op);
        return 'membership_superseded';
      }
      if (current != null &&
          current['body']['epoch'] == next['body']['epoch'] &&
          state['listHash'] != await TrustedAddAuto.hash(next)) {
        protocolFail('scope_mismatch');
      }
      // Verify/install into an isolated candidate. Rejection can arrive at any
      // crypto/storage await; none of these candidate pins become authority
      // until the final fence read and synchronous state replacement.
      final candidate = protocolMap(jsonDecode(jsonEncode(state)));
      if (current == null) {
        for (final list in chain) {
          await pinDeviceList(candidate, list, r['owner_key']);
        }
      }
      if (candidate['listHash'] != await TrustedAddAuto.hash(next)) {
        await pinDeviceList(candidate, next, r['owner_key']);
      }
      candidate['r7VerifiedLists'] = [...chain, next];
      await TrustedAddAutoEvent.project(candidate, {
        'request': creation,
        'event': b['event'],
        'label': b['label'],
        'metadata': b['metadata'],
        'receipt': b['receipt'],
      }, ordinary: false);
      if (await _rejected(op, generation)) {
        op['state'] = 'rejected_commit';
        state['addAutoContentBlocked'] = !owner;
        _eraseBearer(op);
        return 'local_rejected';
      }
      state
        ..clear()
        ..addAll(candidate);
      final installed = protocolMap(state['addAuto']);
      installed['state'] = 'paired';
      if (!owner) state['addAutoContentBlocked'] = false;
      _eraseBearer(installed);
      return outcome;
    }),
  );

  Future<bool> _rejected(Map<String, dynamic> op, int generation) async {
    final saved =
        (await journal.readRecord()).snapshot?['r7Rejections']?[op['group']];
    return _blocked ||
        store.isAddAutoRejected(op['group'] as String) ||
        saved != null ||
        op['fence'] != null ||
        op['intent'] != generation ||
        op['generation'] != generation;
  }

  void _eraseBearer(
    Map<String, dynamic> op, {
    bool retainTicketRecovery = false,
  }) {
    if (retainTicketRecovery &&
        !owner &&
        op['terminalAnchor'] == null &&
        op['request'] == null &&
        op['packet'] != null) {
      op['cancelRecovery'] ??= {
        for (final key in ['ticket', 'ticketRequest', 'packet']) key: op[key],
      };
    } else if (!retainTicketRecovery) {
      op.remove('cancelRecovery');
    }
    for (final key in [
      'code',
      'ticketRequest',
      'ticket',
      'packet',
      'bundle',
      'result',
      'offer',
      'put',
      'nonce',
      'chainRequest',
      'chainPrefix',
      'chainExchanges',
      'pairPackets',
    ]) {
      op.remove(key);
    }
    final auth = op['authorization'];
    if (auth != null) {
      auth.remove('offer');
    }
    // This candidate may still roll back at the native storage boundary.
    // Durable state/fences retire authority; invalidating the independent clock
    // witness here would also retire a still-live operation after a failed save.
  }
}
