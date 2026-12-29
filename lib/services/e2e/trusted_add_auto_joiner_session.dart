// SPDX-License-Identifier: MIT
part of 'trusted_add_auto_session.dart';

/// B's packet is a local intent journal, never reconstructed from relay data.
extension TrustedAddAutoJoinerSession on TrustedAddAutoSession {
  Future<String> groupTerminal(
    Map<String, dynamic> result,
    int generation,
  ) => traceAddAuto(AddAutoOperation.ticket, side, () async {
    final value = protocolMap(parseCanonical(canonical(result)));
    final before = _readContext(await store.readSnapshot(), generation);
    if (before['generation'] != generation && before['groupTerminal'] == null) {
      protocolFail('intent_invalidated');
    }
    if (owner || before['terminalAnchor'] == null) protocolFail('forbidden');
    final anchor = protocolMap(before['terminalAnchor']);
    final notice = await TrustedAddAutoTerminal.verify(value, anchor);
    await store.transaction((state) async {
      final op = _readContext(state, generation);
      if (op['generation'] != generation && op['groupTerminal'] == null) {
        protocolFail('intent_invalidated');
      }
      if (canonicalString(op['terminalAnchor']) != canonicalString(anchor)) {
        protocolFail('receipt_mismatch');
      }
      if (op['groupTerminal'] != null) {
        if (canonicalString(op['groupTerminal']) != canonicalString(value)) {
          protocolFail('idempotency_conflict');
        }
        return;
      }
      final exactPacket = value['type'] == 'add_auto_packet_terminal';
      if (!(exactPacket
              ? ['unresolved', 'admitted'].contains(op['packetDisposition'])
              : op['packetDisposition'] == 'unresolved') ||
          op['request'] != null ||
          op['result'] != null ||
          op['ticketRefusal'] != null ||
          op['committedEvidence'] != null) {
        protocolFail('packet_outcome_exists');
      }
      // Public evidence, disposition and the erasure journal commit together.
      op['groupTerminal'] = value;
      op['state'] = notice['body']['state'];
      op['reason'] = notice['body']['reason'];
      op['fence'] = notice['body']['reason'];
      op['generation'] = generation + 1;
      op['intent'] = null;
      op['terminalErasurePending'] = true;
      state['addAutoContentBlocked'] = true;
      _eraseBearer(op);
    });
    return notice['body']['state'] as String;
  }, phase: AddAutoPhase.terminalObserved);

  /// Evidence and the positive-work fence commit together. No winner context
  /// or clock witness is needed to authenticate this request's terminal result.
  Future<bool> ticketRefusal(
    Map<String, dynamic> refusal,
    int generation,
    HpkeRecipient recipient,
  ) async {
    final evidence = protocolMap(parseCanonical(canonical(refusal)));
    // Invalid remote input must not mutate or terminate the admitted attempt.
    final snapshot = await store.readSnapshot();
    final saved = _readContext(snapshot, generation);
    if (owner || saved['result'] != null) protocolFail('forbidden');
    final recovery = protocolMap(saved['cancelRecovery'] ?? saved);
    final trace = AddAutoTrace(
      AddAutoOperation.ticket,
      side,
      phase: AddAutoPhase.refusalUnverified,
    );
    try {
      await TrustedAddAutoRefusal.verify(
        evidence,
        ticket: protocolMap(recovery['ticket']),
        packet: protocolMap(recovery['packet']),
        request: protocolMap(recovery['ticketRequest']),
        recipient: recipient,
      );
      trace.finish();
      // log-hygiene: ignore AddAutoTrace.failed emits add_auto.ticket.blocked with a typed error and stable code; refusal flow tests assert this event.
    } on FormatException catch (error) {
      trace.failed(error);
      return false;
    } on Object catch (error) {
      trace.failed(error);
      rethrow;
    }
    await traceAddAuto(
      AddAutoOperation.ticket,
      side,
      () => store.transaction((state) async {
        final op = _readContext(state, generation);
        final current = protocolMap(op['cancelRecovery'] ?? op);
        for (final key in ['ticket', 'packet', 'ticketRequest']) {
          if (canonicalString(current[key]) != canonicalString(recovery[key])) {
            protocolFail('receipt_mismatch');
          }
        }
        if (op['result'] != null) protocolFail('idempotency_conflict');
        if (op['groupTerminal'] != null) protocolFail('idempotency_conflict');
        op['packetDisposition'] = 'refused';
        op['ticketRefusal'] = evidence;
        op['fence'] = 'pair_used';
        op['generation'] = generation + 1;
        op['intent'] = null;
        op['state'] = 'refused';
        op['reason'] = 'pair_used';
        op['refusalErasurePending'] = true;
        state['addAutoContentBlocked'] = true;
        _eraseBearer(op);
        return 'refused';
      }),
      phase: AddAutoPhase.refusalVerified,
    );
    return true;
  }

  Future<Map<String, dynamic>> select(
    Map<String, dynamic> ticket,
    Map<String, dynamic> device,
  ) => _trace(AddAutoOperation.ticket, () async {
    if (owner) protocolFail('forbidden');
    TrustedAddAuto.checkBody('ticket', ticket);
    TrustedAddAuto.lifetime(ticket, now());
    final packet = await store.transaction((state) async {
      final previous = state['addAuto'];
      if (previous != null) {
        final op = await _current(state, previous['generation']);
        if (canonicalString(ticket) != canonicalString(op['ticket']) ||
            canonicalString(device) != canonicalString(op['device'])) {
          protocolFail('idempotency_conflict');
        }
        return protocolMap(op['packet']);
      }
      if (state['mode'] != null) protocolFail('pair_used');
      if ((await journal.readRecord())
              .snapshot?['r7Rejections']?[ticket['group_id']] !=
          null) {
        protocolFail('intent_invalidated');
      }
      final header = <String, dynamic>{
        ...TrustedAddAuto.mode,
        'group_id': ticket['group_id'],
        'origin': ticket['origin'],
        'ticket_id': ticket['ticket_id'],
        'request_id': hex(randomBytes(16)),
      };
      final body = {
        ...header,
        'ticket_hash': await TrustedAddAuto.hash(ticket),
        'device': device,
        'issued': ticket['issued'],
        'expires': ticket['expires'],
      };
      final proof = await TrustedAddAuto.ticketProof(
        ticket['ticket_key'],
        body,
      );
      final request = {
        'body': body,
        'signature': hex(
          (await sign(
            TrustedAddAuto.signaturePayload(
              'ticket-request',
              body,
              proof: proof,
            ),
          )).bytes,
        ),
      };
      final context = TrustedAddAuto.ticketHpkeContext(
        'request',
        body['ticket_hash'],
        header,
      );
      final sealed = await hpkeSeal(
        unhex(ticket['bootstrap_enc']),
        context['info']!,
        context['aad']!,
        padAddCode({...request, 'proof': proof}, 4096),
      );
      final packet = {
        'header': header,
        'enc': hex(sealed.enc),
        'ciphertext': hex(sealed.ct),
      };
      TrustedAddAuto.checkPacket(packet, 'request');
      state['addAuto'] = {
        'withdrawal': {
          'packet': packet,
          'signature': hex(
            (await sign([
              ...TrustedAddAuto.domainBytes('packet-withdrawal'),
              ...canonical({
                'header': header,
                'packet_hash': await TrustedAddAuto.hash(packet),
              }),
            ])).bytes,
          ),
        },
        'terminalAnchor': await TrustedAddAutoTerminal.anchor(ticket, packet),
        'packetDisposition': 'unresolved',
        'selectedRevision': 7,
        'group': ticket['group_id'],
        'generation': 1,
        'intent': 1,
        'owner': false,
        'fence': null,
        'ticket': ticket,
        'device': device,
        'ticketRequest': request,
        'packet': packet,
        'issued': ticket['issued'],
        'expires': ticket['expires'],
        'state': 'selected',
        'statusReads': 0,
        'ticketReads': 0,
      };
      state['addAutoContentBlocked'] = true;
      return packet;
    });
    AddCodeDeadline.create(
      '${deadlineNamespace}_${ticket['group_id']}',
      ticket['issued'],
      ticket['expires'],
      now,
    );
    return packet;
  });

  /// Full MAC, owner request and genesis-to-head verification finish before
  /// the first fresh nonce exists. Selection cannot fall back on any failure.
  Future<Map<String, dynamic>> ticketResult(
    Map<String, dynamic> result,
    List<Map<String, dynamic>> chain,
    int generation,
  ) => _trace(
    AddAutoOperation.proof,
    () => store.transaction((state) async {
      final op = await _current(state, generation);
      if (owner) protocolFail('forbidden');
      if (op['result'] != null &&
          canonicalString(op['result']) != canonicalString(result)) {
        protocolFail('idempotency_conflict');
      }
      await TrustedAddAuto.verifyTicketResult(
        result,
        protocolMap(op['ticket']),
        protocolMap(op['ticketRequest']),
        chain,
        now(),
      );
      if (op['chain'] != null &&
          canonicalString(op['chain']) != canonicalString(chain)) {
        protocolFail('idempotency_conflict');
      }
      await _current(state, generation);
      final existingPins = await readPins?.call(
        result['body']['offer_request']['body']['binding'] as String,
      );
      if (existingPins?['owner'] != null &&
          (existingPins!['owner'] != chain.last['body']['owner_key'] ||
              !chain.any(
                (list) =>
                    canonicalString(list) ==
                    canonicalString(existingPins['list']),
              ))) {
        protocolFail('list_rollback');
      }
      if (state['owner'] != null) {
        final candidate = protocolMap(jsonDecode(jsonEncode(state)));
        final head = chain.last;
        if (candidate['owner'] != head['body']['owner_key']) {
          protocolFail('untrusted_signer');
        }
        final pin = candidate['list'];
        if (pin != null &&
            !chain.any(
              (list) => canonicalString(list) == canonicalString(pin),
            )) {
          protocolFail('list_rollback');
        }
      }
      // Pin lookup may await native storage while Back/replacement fences the
      // operation. Recheck immediately before creating any pairing nonce.
      await _current(state, generation);
      if (op['groupTerminal'] != null) protocolFail('idempotency_conflict');
      op['packetDisposition'] = 'reserved';
      op['nonce'] ??= nonce();
      op['result'] = result;
      op['chain'] = chain;
      op['request'] = result['body']['offer_request'];
      op['offer'] = result['body']['offer'];
      final hello = <String, dynamic>{
        ...TrustedAddAuto.mode,
        'group_id': op['group'],
        'pair_id': op['offer']['body']['invitation']['body']['qr']['pair_id'],
        'offer_hash': await TrustedAddAuto.hash(op['offer']),
        'device': op['device'],
        'device_nonce': op['nonce'],
      };
      TrustedAddAuto.checkBody('hello', hello);
      await _current(state, generation);
      op['hello'] = hello;
      op['pairId'] = hello['pair_id'];
      op['offerHash'] = hello['offer_hash'];
      return hello;
    }),
  );

  /// One complete proof, signed label and signed acceptance are saved together
  /// before transport can seal or send their single frozen Pair packet.
  Future<Map<String, dynamic>> accept(
    Map<String, dynamic> challenge,
    String name,
    String platform,
    int generation,
  ) => _trace(
    AddAutoOperation.proof,
    () => store.transaction((state) async {
      final op = await _current(state, generation);
      if (owner || op['hello'] == null) protocolFail('invalid_proof');
      TrustedAddAuto.checkProof(challenge, challenge: true);
      final t = protocolMap(challenge['transcript']);
      final offer = protocolMap(op['offer']);
      TrustedAddAutoSession.match(
        t,
        await TrustedAddAuto.transcript(
          offer,
          protocolMap(op['device']),
          op['nonce'],
          t['connector_nonce'],
        ),
      );
      final values = await TrustedAddAuto.pairValues(
        t,
        offer['body']['invitation']['body']['qr']['secret'],
      );
      if (!constantTimeEqual(
        unhex(challenge['connector_proof']),
        unhex(values['connector_proof']!),
      )) {
        protocolFail('invalid_proof');
      }
      await TrustedAddAuto.verifyMessage('pair-transcript', {
        'body': t,
        'signature': challenge['connector_signature'],
      }, t['connector_sign']);
      final clean = String.fromCharCodes(
        name
            .replaceAll(RegExp(r'[\x00-\x1f\x7f-\x9f]'), '')
            .trim()
            .runes
            .take(64),
      );
      final label = await _signed('device-label', {
        ...TrustedAddAuto.mode,
        'group_id': op['group'],
        'binding': t['binding'],
        'pair_id': t['pair_id'],
        'transcript_hash': values['transcript_hash'],
        'device': op['device'],
        'name': clean,
        'platform': platform,
      });
      final ctx = await TrustedAddAuto.acceptanceContext(offer, t, label);
      final acceptance = await _signed('auto-accept', ctx);
      final signed = await _signed('pair-transcript', t);
      final proof = {
        ...challenge,
        'device_proof': values['device_proof'],
        'device_signature': signed['signature'],
      };
      await TrustedAddAuto.verifyPairProof(
        proof,
        offer,
        protocolMap(op['device']),
        op['nonce'],
        now(),
      );
      final submission = {
        'proof': proof,
        'label': label,
        'acceptance': acceptance,
      };
      if (op['submission'] != null &&
          canonicalString(op['submission']) != canonicalString(submission)) {
        protocolFail('idempotency_conflict');
      }
      await _current(state, generation);
      op['submission'] = submission;
      op['state'] = 'accepted';
      return submission;
    }),
  );
}
