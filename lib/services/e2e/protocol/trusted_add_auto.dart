// SPDX-License-Identifier: MIT
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'protocol.dart';
import 'trusted_add_code.dart';

part 'trusted_add_auto_shapes.dart';

/// Pure r7 constructions. These checks grant no capability or local intent.
/// Failures propagate to the enclosing operation's diagnostic boundary.
abstract final class TrustedAddAuto {
  static const mode = {
    'extension': 'trusted_add_auto_v1',
    'revision': 7,
    'confirmation': 'bearer_v1',
    'capability': 'trusted_add_auto_v1_r7',
  };
  static const relaySubscribe = {
    'type': 'add_auto_subscribe',
    'revision': 7,
    'confirmation': 'bearer_v1',
    'capability': 'trusted_add_auto_v1_r7',
  };
  static const relayReady = {
    'type': 'add_auto_ready',
    'revision': 7,
    'confirmation': 'bearer_v1',
    'capability': 'trusted_add_auto_v1_r7',
    'channels': ['ticket', 'status', 'survivor_evidence'],
    'grouped': true,
  };

  static List<int> domainBytes(String label) =>
      protocolText('UnboundChat/trusted_add_auto_v1/r7/$label\x00');
  static Future<String> hash(Object? value) async =>
      hex(await sha256(canonical(value)));
  static void checkBody(String kind, Map<String, dynamic> body) =>
      _checkBody(kind, body);

  /// The caller must authenticate the connector/relay socket independently.
  static void checkRelayNegotiation(
    Map<String, dynamic> frame, {
    required bool ready,
  }) {
    final expected = ready ? relayReady : relaySubscribe;
    exact(frame, expected.keys.toList());
    _correlate(frame, expected);
  }

  static void lifetime(Map<String, dynamic> b, int now, {bool self = false}) {
    requireInteger(b['issued']);
    requireInteger(b['expires']);
    requireInteger(now);
    if (self && now < b['issued']) protocolFail('pair_expired');
    checkProtocolTime(b['issued'], b['expires'], now, maxWindowMs: 120000);
  }

  static List<int> signaturePayload(
    String kind,
    Map<String, dynamic> body, {
    String? proof,
  }) {
    checkBody(kind, body);
    if (kind == 'ticket-request') {
      _bytes(proof, 32);
      return [...domainBytes(kind), ...canonical(body), ...unhex(proof!)];
    }
    if (proof != null ||
        [
          'group-create',
          'ticket',
          'record-header',
          'ticket-result',
          'hpke-header',
          'hello',
        ].contains(kind)) {
      protocolFail('unsupported_operation');
    }
    return [...domainBytes(kind), ...canonical(body)];
  }

  static Future<Map<String, dynamic>> signMessage(
    String kind,
    Map<String, dynamic> body,
    List<int> seed, {
    String? proof,
  }) async {
    final saved = protocolMap(parseCanonical(canonical(body)));
    final pair = await Ed25519().newKeyPairFromSeed(seed);
    try {
      final signature = await Ed25519().sign(
        signaturePayload(kind, saved, proof: proof),
        keyPair: pair,
      );
      return {'body': saved, 'signature': hex(signature.bytes)};
    } finally {
      pair.destroy();
    }
  }

  static Future<void> verifyMessage(
    String kind,
    Map<String, dynamic> message,
    String key, {
    String? proof,
  }) async {
    _signed(kind, message);
    _bytes(key, 32);
    if (!await verifySignature(
      key,
      signaturePayload(kind, protocolMap(message['body']), proof: proof),
      message['signature'],
    )) {
      protocolFail('invalid_signature');
    }
  }

  static Map<String, dynamic> kdfContext(Map<String, dynamic> header) {
    checkBody('record-header', header);
    return {
      for (final k in '$_prefix origin locator record_salt'.split(' '))
        k: header[k],
    };
  }

  static Future<List<int>> deriveKey(
    String code,
    Map<String, dynamic> context,
  ) async {
    exact(context, '$_prefix origin locator record_salt'.split(' '));
    _mode(context);
    _origin(context['origin']);
    _bytes(context['record_salt'], 16);
    final parsed = await TrustedAddCode.parse(code);
    if (context['locator'] != parsed['locator']) protocolFail('scope_mismatch');
    final salt = await sha256([
      ...domainBytes('code-salt'),
      ...canonical(context),
    ]);
    final prk = await hmacSha256(salt, protocolText(parsed['secret']!));
    return hkdfExpand(prk, domainBytes('code-key'), 32);
  }

  static Future<Map<String, dynamic>> sealRecord(
    String code,
    Map<String, dynamic> ticket, {
    List<int>? nonce,
  }) async {
    checkBody('ticket', ticket);
    final iv = nonce ?? randomBytes(12);
    if (iv.length != 12) protocolFail('invalid_shape');
    final header = Map<String, dynamic>.from(ticket)
      ..remove('ticket_id')
      ..remove('ticket_key')
      ..remove('bootstrap_enc');
    checkBody('record-header', header);
    return {
      'header': header,
      'nonce': hex(iv),
      'ciphertext': hex(
        await aesSeal(
          await deriveKey(code, kdfContext(header)),
          iv,
          canonical(header),
          _pad(ticket, 16384),
        ),
      ),
    };
  }

  static Future<Map<String, dynamic>> openRecord(
    String code,
    Map<String, dynamic> record,
    String expectedOrigin,
    int now,
  ) async {
    exact(record, ['header', 'nonce', 'ciphertext']);
    final h = protocolMap(record['header']);
    checkBody('record-header', h);
    lifetime(h, now);
    _bytes(record['nonce'], 12);
    _bytes(record['ciphertext'], 16400);
    if (h['origin'] != expectedOrigin) protocolFail('scope_mismatch');
    final t = protocolMap(
      _unpad(
        await aesOpen(
          await deriveKey(code, kdfContext(h)),
          unhex(record['nonce']),
          canonical(h),
          unhex(record['ciphertext']),
        ),
      ),
    );
    checkBody('ticket', t);
    _correlate(t, h);
    lifetime(t, now);
    return t;
  }

  static Future<String> commitment(
    Map<String, dynamic> base,
    String nonce,
  ) async {
    checkBody('offer', {...base, 'commitment': '00' * 32});
    _bytes(nonce, 32);
    return hex(
      await sha256([
        ...domainBytes('commitment'),
        ...canonical({'offer': base, 'connector_nonce': nonce}),
      ]),
    );
  }

  static Future<Map<String, dynamic>> transcript(
    Map<String, dynamic> offer,
    Map<String, dynamic> device,
    String deviceNonce,
    String connectorNonce,
  ) async {
    _signed('offer', offer);
    final b = protocolMap(offer['body']);
    final base = Map<String, dynamic>.from(b)..remove('commitment');
    if (b['commitment'] != await commitment(base, connectorNonce)) {
      protocolFail('commitment_mismatch');
    }
    final q = Map<String, dynamic>.from(b['invitation']['body']['qr'])
      ..remove('secret');
    final t = {
      ...q,
      'owner_key': b['invitation']['body']['owner_key'],
      'device': device,
      'device_nonce': deviceNonce,
      'connector_nonce': connectorNonce,
      'revision': 7,
      'confirmation': mode['confirmation'],
      'capability': mode['capability'],
      'group_id': b['group_id'],
      'offer_hash': await hash(offer),
    };
    checkBody('pair-transcript', t);
    return t;
  }

  static Future<Map<String, String>> pairValues(
    Map<String, dynamic> t,
    String secret,
  ) async {
    checkBody('pair-transcript', t);
    _bytes(secret, 32);
    final th = await sha256(canonical(t));
    return {
      'transcript_hash': hex(th),
      'device_proof': hex(
        await hmacSha256(unhex(secret), [...domainBytes('pair-device'), ...th]),
      ),
      'connector_proof': hex(
        await hmacSha256(unhex(secret), [
          ...domainBytes('pair-connector'),
          ...th,
        ]),
      ),
    };
  }

  static Future<String> ticketProof(
    String key,
    Map<String, dynamic> body,
  ) async {
    _bytes(key, 32);
    checkBody('ticket-request', body);
    return hex(
      await hmacSha256(unhex(key), [
        ...domainBytes('ticket-redeem'),
        ...canonical(body),
      ]),
    );
  }

  static Future<String> ticketResultMac(
    String key,
    Map<String, dynamic> body,
  ) async {
    _bytes(key, 32);
    checkBody('ticket-result', body);
    return hex(
      await hmacSha256(unhex(key), [
        ...domainBytes('ticket-result-mac'),
        ...canonical(body),
      ]),
    );
  }

  static Map<String, List<int>> ticketHpkeContext(
    String direction,
    String ticketHash,
    Map<String, dynamic> header,
  ) {
    checkBody('hpke-header', header);
    _bytes(ticketHash, 32);
    if (!['request', 'result'].contains(direction)) {
      protocolFail('invalid_shape');
    }
    return {
      'info': [...domainBytes('ticket-$direction'), ...unhex(ticketHash)],
      'aad': canonical(header),
    };
  }

  static Future<Map<String, List<int>>> evidenceHpkeContext(
    Map<String, dynamic> request,
  ) async {
    _signed('evidence-request', request);
    return {
      'info': [
        ...domainBytes('evidence-response'),
        ...await sha256(canonical(request)),
      ],
      'aad': canonical(request['body']),
    };
  }

  static int evidenceBucket(Object? result) {
    final required = 4 + canonical(result).length;
    var bucket = 1024;
    while (bucket < required && bucket < 131072) {
      bucket *= 2;
    }
    if (required > bucket) protocolFail('limit_exceeded');
    return bucket;
  }

  static void checkPacket(Map<String, dynamic> packet, String direction) {
    exact(packet, ['header', 'enc', 'ciphertext']);
    checkBody('hpke-header', protocolMap(packet['header']));
    _bytes(packet['enc'], 32);
    if (!['request', 'result'].contains(direction)) {
      protocolFail('invalid_shape');
    }
    _bytes(packet['ciphertext'], direction == 'request' ? 4112 : 32784);
  }

  static void checkProof(Map<String, dynamic> proof, {bool challenge = false}) {
    exact(
      proof,
      challenge
          ? ['transcript', 'connector_proof', 'connector_signature']
          : [
              'transcript',
              'device_proof',
              'connector_proof',
              'device_signature',
              'connector_signature',
            ],
    );
    checkBody('pair-transcript', protocolMap(proof['transcript']));
    _bytes(proof['connector_proof'], 32);
    _bytes(proof['connector_signature'], 64);
    if (!challenge) {
      _bytes(proof['device_proof'], 32);
      _bytes(proof['device_signature'], 64);
    }
  }

  /// B's entire pre-hello gate, using delivered evidence and the saved chain.
  static Future<void> verifyTicketResult(
    Map<String, dynamic> result,
    Map<String, dynamic> ticket,
    Map<String, dynamic> request,
    List<Map<String, dynamic>> chain,
    int now,
  ) async {
    await verifyTicketContext(result, ticket, request, now);
    final b = protocolMap(result['body']);
    await verifyOffer(
      protocolMap(b['offer']),
      protocolMap(b['offer_request']),
      ticket,
      chain,
      now,
    );
  }

  /// MAC-bound provisional keys authorize only reserved chain retrieval.
  /// Genuine root/head trust still requires verifyTicketResult's full chain.
  static Future<void> verifyTicketContext(
    Map<String, dynamic> result,
    Map<String, dynamic> ticket,
    Map<String, dynamic> request,
    int now,
  ) async {
    exact(result, ['body', 'mac']);
    _bytes(result['mac'], 32);
    checkBody('ticket', ticket);
    _signed('ticket-request', request);
    final b = protocolMap(result['body']);
    checkBody('ticket-result', b);
    _correlate(b, {
      ...mode,
      'group_id': ticket['group_id'],
      'request_id': request['body']['request_id'],
      'ticket_hash': await hash(ticket),
      'device': request['body']['device'],
    });
    if (!constantTimeEqual(
      unhex(result['mac']),
      unhex(await ticketResultMac(ticket['ticket_key'], b)),
    )) {
      protocolFail('invalid_proof');
    }
    await verifyOfferContext(
      protocolMap(b['offer']),
      protocolMap(b['offer_request']),
      ticket,
      now,
    );
  }

  static Future<void> verifyTicketRequest(
    Map<String, dynamic> request,
    String proof,
    Map<String, dynamic> ticket,
    int now,
  ) async {
    checkBody('ticket', ticket);
    lifetime(ticket, now, self: true);
    final b = protocolMap(request['body']);
    await verifyMessage(
      'ticket-request',
      request,
      b['device']['sign_key'],
      proof: proof,
    );
    _correlate(b, {
      ...mode,
      'group_id': ticket['group_id'],
      'origin': ticket['origin'],
      'ticket_id': ticket['ticket_id'],
      'ticket_hash': await hash(ticket),
      'issued': ticket['issued'],
      'expires': ticket['expires'],
    });
    _bytes(proof, 32);
    if (!constantTimeEqual(
      unhex(proof),
      unhex(await ticketProof(ticket['ticket_key'], b)),
    )) {
      protocolFail('invalid_proof');
    }
  }

  static Future<void> verifyCreation(
    Map<String, dynamic> group,
    Map<String, dynamic> predecessor,
    String requester,
    int now,
  ) async {
    checkBody('group-create', group);
    final r = protocolMap(group['request']['body']),
        old = protocolMap(predecessor['body']);
    lifetime(r, now);
    await verifyMessage(
      'offer-request',
      protocolMap(group['request']),
      old['owner_key'],
    );
    await TrustedAddCode.verifyMessage(
      'offer-request',
      protocolMap(group['r6_request']),
      old['owner_key'],
    );
    _correlate(r, {
      'binding': old['binding'],
      'requester': requester,
      'predecessor_epoch': old['epoch'],
      'predecessor_hash': await hash(predecessor),
      'owner_key': old['owner_key'],
    });
    if (!(old['devices'] as List).any(
      (d) => d['id'] == requester && d['admin'] == true,
    )) {
      protocolFail('untrusted_signer');
    }
    _correlate(protocolMap(group['r6_request']['body']), {
      'extension': 'trusted_add_code_v1',
      'revision': 6,
      ...protocolMap(r['r6_record']),
      'binding': r['binding'],
      'requester': r['requester'],
      'clientActionId': r['r6_action_id'],
      'epoch': r['predecessor_epoch'],
      'list_hash': r['predecessor_hash'],
      'owner_key': r['owner_key'],
      'admin': false,
    });
  }

  static Future<void> verifyOffer(
    Map<String, dynamic> offer,
    Map<String, dynamic> request,
    Map<String, dynamic> ticket,
    List<Map<String, dynamic>> chain,
    int now,
  ) async {
    await verifyOfferContext(offer, request, ticket, now);
    final i = protocolMap(offer['body']['invitation']);
    await verifyTrustedAddChain(i, chain);
    if (!(chain.last['body']['devices'] as List).any(
      (d) => d['id'] == offer['body']['requester'] && d['admin'] == true,
    )) {
      protocolFail('untrusted_signer');
    }
  }

  /// Provisional signature and exact-scope checks grant no membership trust.
  static Future<void> verifyOfferContext(
    Map<String, dynamic> offer,
    Map<String, dynamic> request,
    Map<String, dynamic> ticket,
    int now,
  ) async {
    _signed('offer', offer);
    checkBody('ticket', ticket);
    final b = protocolMap(offer['body']),
        i = protocolMap(offer['body']['invitation']);
    await parseTrustedAddInvitation(canonical(i), now);
    lifetime(b, now);
    lifetime(protocolMap(request['body']), now);
    await verifyMessage('offer-request', request, i['body']['owner_key']);
    await verifyMessage('offer', offer, i['body']['qr']['connector_sign']);
    final r = protocolMap(request['body']);
    _correlate(b, {
      ...mode,
      'group_id': ticket['group_id'],
      for (final k in _record.split(' ')) k: ticket[k],
      'ticket_hash': await hash(ticket),
      'request_hash': await hash(request),
      'requester': r['requester'],
      'offer_action_id': r['action_id'],
      'issued': ticket['issued'],
      'expires': ticket['expires'],
    });
    _correlate(r, {
      ...mode,
      'group_id': b['group_id'],
      for (final k in _record.split(' ')) k: b[k],
      'binding': i['body']['qr']['binding'],
      'predecessor_epoch': i['body']['epoch'],
      'predecessor_hash': i['body']['list_hash'],
      'owner_key': i['body']['owner_key'],
      'issued': b['issued'],
      'expires': b['expires'],
    });
  }

  static Future<void> verifyGroupReady(
    Map<String, dynamic> ready,
    Map<String, dynamic> request,
    Map<String, dynamic> offer,
    Map<String, dynamic> sibling,
    int now,
  ) async {
    final q = protocolMap(offer['body']['invitation']['body']['qr']);
    final r = protocolMap(request['body']);
    await verifyMessage('group-ready', ready, q['connector_sign']);
    lifetime(protocolMap(ready['body']), now);
    await verifyMessage('offer', offer, q['connector_sign']);
    await verifyMessage(
      'offer-request',
      request,
      offer['body']['invitation']['body']['owner_key'],
    );
    await TrustedAddCode.verifyMessage('offer', sibling, q['connector_sign']);
    await parseTrustedAddInvitation(
      canonical(sibling['body']['invitation']),
      now,
    );
    _correlate(protocolMap(ready['body']), {
      ...mode,
      'group_id': r['group_id'],
      'binding': q['binding'],
      'request_hash': await hash(request),
      'r6_offer_hash': await hash(sibling),
      'r7_offer_hash': await hash(offer),
      'issued': q['issued'],
      'expires': q['expires'],
      'published': true,
    });
    _correlate(protocolMap(offer['body']), {
      'group_id': r['group_id'],
      'request_hash': await hash(request),
      'issued': r['issued'],
      'expires': r['expires'],
    });
    _correlate(protocolMap(sibling['body']), {
      ...protocolMap(r['r6_record']),
      'requester': r['requester'],
      'offer_action_id': r['r6_action_id'],
    });
    _correlate(protocolMap(sibling['body']['invitation']['body']), {
      'owner_key': r['owner_key'],
      'epoch': r['predecessor_epoch'],
      'list_hash': r['predecessor_hash'],
      'admin': false,
    });
    final sq = protocolMap(sibling['body']['invitation']['body']['qr']);
    _correlate(sq, {
      for (final k in [
        'binding',
        'issued',
        'expires',
        'connector_id',
        'connector_key_id',
        'connector_sign',
        'connector_enc',
      ])
        k: q[k],
    });
    if (sq['pair_id'] == q['pair_id'] ||
        sq['secret'] == q['secret'] ||
        sibling['body']['ticket_hash'] == offer['body']['ticket_hash']) {
      protocolFail('scope_mismatch');
    }
  }

  static Future<String> verifyPairProof(
    Map<String, dynamic> p,
    Map<String, dynamic> offer,
    Map<String, dynamic> device,
    String nonce,
    int now, {
    bool self = false,
  }) async {
    checkProof(p);
    lifetime(protocolMap(offer['body']), now, self: self);
    final key =
        offer['body']['invitation']['body']['qr']['connector_sign'] as String;
    await verifyMessage('offer', offer, key);
    await parseTrustedAddInvitation(
      canonical(offer['body']['invitation']),
      now,
    );
    final t = protocolMap(p['transcript']);
    _correlate(t, await transcript(offer, device, nonce, t['connector_nonce']));
    final values = await pairValues(
      t,
      offer['body']['invitation']['body']['qr']['secret'],
    );
    for (final k in ['device_proof', 'connector_proof']) {
      if (!constantTimeEqual(unhex(p[k]), unhex(values[k]!))) {
        protocolFail('invalid_proof');
      }
    }
    await verifyMessage('pair-transcript', {
      'body': t,
      'signature': p['device_signature'],
    }, device['sign_key']);
    await verifyMessage('pair-transcript', {
      'body': t,
      'signature': p['connector_signature'],
    }, t['connector_sign']);
    return values['transcript_hash']!;
  }

  static Future<Map<String, dynamic>> acceptanceContext(
    Map<String, dynamic> offer,
    Map<String, dynamic> t,
    Map<String, dynamic> label,
  ) async {
    _correlate(
      t,
      await transcript(
        offer,
        protocolMap(t['device']),
        t['device_nonce'],
        t['connector_nonce'],
      ),
    );
    final i = protocolMap(offer['body']['invitation']['body']);
    await verifyMessage('device-label', label, t['device']['sign_key']);
    _correlate(protocolMap(label['body']), {
      ...mode,
      'group_id': t['group_id'],
      'binding': t['binding'],
      'pair_id': t['pair_id'],
      'transcript_hash': await hash(t),
      'device': t['device'],
    });
    return {
      ...mode,
      'group_id': t['group_id'],
      'binding': t['binding'],
      'pair_id': t['pair_id'],
      'offer_hash': t['offer_hash'],
      'transcript_hash': await hash(t),
      'device': t['device'],
      'predecessor_epoch': i['epoch'],
      'predecessor_hash': i['list_hash'],
      'expires': t['expires'],
      'label_hash': await hash(label),
    };
  }

  static Future<void> verifyAuthorization(
    Map<String, dynamic> acceptance,
    Map<String, dynamic> approval,
    Map<String, dynamic> offer,
    Map<String, dynamic> t,
    Map<String, dynamic> label,
    int now,
  ) async {
    lifetime(protocolMap(offer['body']), now);
    final ctx = await acceptanceContext(offer, t, label);
    await verifyMessage('auto-accept', acceptance, t['device']['sign_key']);
    _correlate(protocolMap(acceptance['body']), ctx);
    await verifyMessage('auto-approve', approval, t['owner_key']);
    _correlate(protocolMap(approval['body']), {
      ...ctx,
      'acceptance_hash': await hash(acceptance),
    });
  }

  /// Historical checks deliberately take neither an invitation nor live clock.
  static Future<void> verifyCommit(
    Map<String, dynamic> receipt,
    Map<String, dynamic> plan,
    Map<String, dynamic> start,
    Map<String, dynamic> acceptance,
    Map<String, dynamic> approval,
    Map<String, dynamic> predecessor,
    Map<String, dynamic> successor,
  ) async {
    final p = protocolMap(plan['body']), old = protocolMap(predecessor['body']);
    final key = old['connector']['sign_key'] as String;
    await verifyMessage('plan-binding', plan, key);
    await verifyMessage('commit-receipt', receipt, key);
    await verifyMessage('plan-start', start, key);
    final startBody = Map<String, dynamic>.from(p)
      ..remove('plan_start_hash')
      ..remove('list_hash');
    _correlate(protocolMap(start['body']), startBody);
    if (p['plan_start_hash'] != await hash(start)) {
      protocolFail('scope_mismatch');
    }
    await verifyMessage('auto-accept', acceptance, p['device']['sign_key']);
    await verifyMessage('auto-approve', approval, old['owner_key']);
    final ctx = {for (final k in _context.split(' ')) k: p[k]};
    _correlate(protocolMap(acceptance['body']), ctx);
    _correlate(protocolMap(approval['body']), {
      ...ctx,
      'acceptance_hash': await hash(acceptance),
    });
    _correlate(p, {
      'acceptance_hash': await hash(acceptance),
      'approval_hash': await hash(approval),
      'binding': old['binding'],
      'predecessor_epoch': old['epoch'],
      'predecessor_hash': await hash(predecessor),
      'list_hash': await hash(successor),
    });
    _correlate(protocolMap(receipt['body']), {
      ...ctx,
      'acceptance_hash': p['acceptance_hash'],
      'approval_hash': p['approval_hash'],
      'plan_id': p['plan_id'],
      'plan_binding_hash': await hash(plan),
      'epoch': p['next_epoch'],
      'list_hash': p['list_hash'],
      'state': 'committed',
    });
    await verifyDeviceList(successor, old['owner_key'], predecessor);
    final next = protocolMap(successor['body']);
    final before = old['devices'] as List, after = next['devices'] as List;
    if (before.any((d) => d['id'] == p['device']['id']) ||
        next['connector']['id'] != old['connector']['id'] ||
        next['connector']['admin'] != old['connector']['admin'] ||
        after.length != before.length + 1) {
      protocolFail('scope_mismatch');
    }
    for (final d in before) {
      final matches = after.where((n) => n['id'] == d['id']);
      if (matches.length != 1 ||
          matches.single['sign_key'] != d['sign_key'] ||
          matches.single['admin'] != d['admin']) {
        protocolFail('scope_mismatch');
      }
    }
    final added = after.where((d) => d['id'] == p['device']['id']);
    if (added.length != 1) protocolFail('scope_mismatch');
    _correlate(protocolMap(added.single), protocolMap(p['device']));
  }

  static Future<void> verifyTerminal(
    Map<String, dynamic> terminal,
    Map<String, dynamic> start,
    String key,
  ) async {
    await verifyMessage('terminal-receipt', terminal, key);
    await verifyMessage('plan-start', start, key);
    final p = protocolMap(start['body']);
    _correlate(protocolMap(terminal['body']), {
      ...mode,
      'group_id': p['group_id'],
      'binding': p['binding'],
      'selected_revision': 7,
      'pair_id': p['pair_id'],
      'offer_hash': p['offer_hash'],
      'transcript_hash': p['transcript_hash'],
      'predecessor_epoch': p['predecessor_epoch'],
      'predecessor_hash': p['predecessor_hash'],
      'plans': [
        {'plan_id': p['plan_id'], 'plan_start_hash': await hash(start)},
      ],
    });
  }

  static Future<void> verifyEvent(
    Map<String, dynamic> event,
    Map<String, dynamic> metadata,
    Map<String, dynamic> label,
    Map<String, dynamic> receipt,
    String requester,
    int issued,
    String key,
  ) async {
    final r = protocolMap(receipt['body']), m = protocolMap(metadata['body']);
    await verifyMessage('commit-receipt', receipt, key);
    await verifyMessage('device-metadata', metadata, key);
    await verifyMessage('device_added', event, key);
    await verifyMessage('device-label', label, r['device']['sign_key']);
    final ctx = {
      ...mode,
      'group_id': r['group_id'],
      'binding': r['binding'],
      'pair_id': r['pair_id'],
      'transcript_hash': r['transcript_hash'],
      'device': r['device'],
    };
    _correlate(protocolMap(label['body']), ctx);
    _correlate(m, {
      ...ctx,
      'name': label['body']['name'],
      'platform': label['body']['platform'],
      'added_by': requester,
      'label_hash': r['label_hash'],
      'epoch': r['epoch'],
      'list_hash': r['list_hash'],
    });
    if (await hash(label) != m['label_hash'] ||
        m['added_at'] < issued ||
        m['added_at'] >= r['expires']) {
      protocolFail('scope_mismatch');
    }
    _correlate(protocolMap(event['body']), {
      ...ctx,
      'epoch': r['epoch'],
      'list_hash': r['list_hash'],
      'added_at': m['added_at'],
      'receipt_hash': await hash(receipt),
      'metadata_hash': await hash(metadata),
    });
  }
}
