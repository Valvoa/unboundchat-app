// SPDX-License-Identifier: MIT
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:cryptography/dart.dart';

import 'protocol.dart';

/// Pure trusted_add_code_v1 revision-6 constructions, without I/O or consent.
///
/// Callers own durable rejection fences, deadlines, authority and state changes.
/// Failures propagate to the enclosing operation's structured logging boundary;
/// this layer never logs codes, bodies, cryptographic inputs or their hashes.
abstract final class TrustedAddCode {
  /// Five-bit symbol alphabet; I, O, 0 and 1 are deliberately excluded.
  static const alphabet = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';

  /// Revision-6 domain separation, including the final single NUL byte.
  static List<int> domainBytes(String label) =>
      protocolText('UnboundChat/trusted_add_code_v1/r6/$label\x00');

  /// Generates fifteen independent uniform symbols with the platform CSPRNG.
  static Future<String> generate() {
    final random = Random.secure();
    return fromEntropy(List.generate(15, (_) => random.nextInt(256)));
  }

  /// Deterministic fixture construction; live callers should use [generate].
  static Future<String> fromEntropy(List<int> entropy) async {
    if (entropy.length != 15 || entropy.any((b) => b < 0 || b > 255)) {
      protocolFail('invalid_shape');
    }
    final data = entropy.map((b) => alphabet[b & 31]).join();
    return data + await checksum(data);
  }

  /// Computes the first five SHA-256 bits for fifteen canonical data symbols.
  static Future<String> checksum(String data) async {
    _symbols(data, 15);
    final digest = await sha256([
      ...domainBytes('checksum'),
      ...protocolText(data),
    ]);
    return alphabet[digest.first >> 3];
  }

  /// Accepts only ASCII case folding, spaces and hyphens; validates checksum.
  static Future<Map<String, String>> parse(String input) async {
    if (RegExp(r'[^a-zA-Z2-9 -]').hasMatch(input)) {
      protocolFail('invalid_code');
    }
    final code = input.replaceAll(RegExp('[ -]'), '').toUpperCase();
    _symbols(code, 16);
    if (await checksum(code.substring(0, 15)) != code[15]) {
      protocolFail('bad_checksum');
    }
    return {
      'canonical': code,
      'locator': code.substring(0, 2),
      'secret': code.substring(2, 15),
      'display': List.generate(
        4,
        (i) => code.substring(i * 4, i * 4 + 4),
      ).join('-'),
    };
  }

  /// SHA-256 of UCJ-1 bytes; hashes are protocol data, never diagnostic fields.
  static Future<String> hash(Object? value) async =>
      hex(await sha256(canonical(value)));

  /// Returns the exact canonical per-record KDF context after validation.
  static Future<List<int>> kdfContext(
    String code,
    Map<String, dynamic> context,
  ) async {
    exact(context, ['origin', 'locator', 'revision', 'record_salt']);
    _origin(context['origin']);
    _symbols(context['locator'], 2);
    _bytes(context['record_salt'], 16);
    if (context['revision'] != 6) protocolFail('unsupported_version');
    if ((await parse(code))['locator'] != context['locator']) {
      protocolFail('scope_mismatch');
    }
    return canonical(context);
  }

  /// RFC 5869 HKDF-SHA256, with the independent record salt in its context.
  static Future<List<int>> deriveKey(
    String code,
    Map<String, dynamic> context,
  ) async {
    final encoded = await kdfContext(code, context);
    final parsed = await parse(code);
    final salt = await sha256([...domainBytes('code-salt'), ...encoded]);
    final key =
        await const DartHkdf(
          hmac: DartHmac(DartSha256()),
          outputLength: 32,
        ).deriveKey(
          secretKey: SecretKey(protocolText(parsed['secret']!)),
          nonce: salt,
          info: domainBytes('code-key'),
        );
    return key.extractBytes();
  }

  /// Canonical record header, with no extra domain prefix, is the exact AAD.
  static List<int> recordAad(Map<String, dynamic> header) {
    _header(header);
    return canonical(header);
  }

  /// Seals a ticket into the fixed 16-KiB bucket; omit nonce for live use.
  /// Persist the returned bytes for retries rather than resealing them.
  static Future<Map<String, dynamic>> sealRecord(
    String code,
    Map<String, dynamic> ticket, {
    List<int>? nonce,
  }) async {
    _ticket(ticket);
    final iv = nonce ?? randomBytes(12);
    if (iv.length != 12) protocolFail('invalid_shape');
    final header = Map<String, dynamic>.from(ticket)
      ..remove('ticket_id')
      ..remove('ticket_key')
      ..remove('bootstrap_enc');
    if (canonical(ticket).length > 15000) protocolFail('limit_exceeded');
    final key = await deriveKey(code, _kdfContext(header));
    return {
      'header': header,
      'nonce': hex(iv),
      'ciphertext': hex(
        await aesSeal(key, iv, recordAad(header), _pad(ticket, 16384)),
      ),
    };
  }

  /// Authenticates the entire record before releasing a canonical ticket.
  static Future<Map<String, dynamic>> openRecord(
    String code,
    Map<String, dynamic> record,
    String expectedOrigin,
    int now,
  ) async {
    exact(record, ['header', 'nonce', 'ciphertext']);
    if (canonical(record).length > 40960) protocolFail('limit_exceeded');
    final header = protocolMap(record['header']);
    _header(header, now);
    _bytes(record['nonce'], 12);
    _bytes(record['ciphertext'], 16400);
    if (header['origin'] != expectedOrigin ||
        header['locator'] != (await parse(code))['locator']) {
      protocolFail('scope_mismatch');
    }
    final plain = await aesOpen(
      await deriveKey(code, _kdfContext(header)),
      unhex(record['nonce']),
      canonical(header),
      unhex(record['ciphertext']),
    );
    final ticket = protocolMap(_unpad(plain));
    _ticket(ticket, now);
    if (canonical(ticket).length > 15000) protocolFail('limit_exceeded');
    _correlate(ticket, header);
    return ticket;
  }

  /// Validates the exact signed-body shape; does not authorize transitions.
  static void checkBody(String kind, Map<String, dynamic> body) {
    final schema = _schemas[kind];
    if (schema == null) protocolFail('unsupported_operation');
    exact(body, schema.split(' '));
    _version(body);
    for (final entry in body.entries) {
      final k = entry.key, v = entry.value;
      if (_idFields.contains(k)) _bytes(v, 16);
      if (_hashFields.contains(k)) {
        if (v == null &&
            k == 'transcript_hash' &&
            ['join-status', 'abort', 'terminal-receipt'].contains(kind)) {
          continue;
        }
        _bytes(v, 32);
      }
      if (['epoch', 'predecessor_epoch', 'next_epoch'].contains(k)) {
        requireInteger(v, 1);
      }
      if (['issued', 'expires'].contains(k)) requireInteger(v);
    }
    if (body.containsKey('binding')) _binding(body['binding']);
    if (body.containsKey('device')) _device(protocolMap(body['device']));
    if (body.containsKey('origin')) _origin(body['origin']);
    if (body.containsKey('record_salt')) _recordBinding(body);
    if (body.containsKey('issued')) _lifetime(body);
    if ((body.containsKey('confirmed') && body['confirmed'] != true) ||
        (body.containsKey('displayed') && body['displayed'] != true) ||
        (body.containsKey('admin') && body['admin'] != false)) {
      protocolFail('invalid_shape');
    }
    if (kind == 'offer') _invitation(protocolMap(body['invitation']));
    if (kind == 'pair-transcript') {
      _frozenTranscript(protocolMap(body['transcript']));
    }
    if (kind == 'plan-binding' &&
        body['next_epoch'] != (body['predecessor_epoch'] as int) + 1) {
      protocolFail('invalid_shape');
    }
    if (kind == 'commit-receipt' &&
        (body['state'] != 'committed' ||
            body['epoch'] != (body['predecessor_epoch'] as int) + 1)) {
      protocolFail('invalid_shape');
    }
    if (kind == 'survivor-evidence-request' &&
        !['predecessor', 'proposal'].contains(body['recipient'])) {
      protocolFail('invalid_shape');
    }
    if (kind == 'survivor-evidence-result') _evidenceResult(body);
    if (kind == 'abort' &&
        !['user_cancelled', 'sas_mismatch'].contains(body['reason'])) {
      protocolFail('invalid_shape');
    }
    if (kind == 'terminal-receipt') {
      if (![
            'cancelled',
            'expired',
            'stale',
            'failed',
          ].contains(body['state']) ||
          !_terminalReasons.contains(body['reason'])) {
        protocolFail('invalid_shape');
      }
      final plans = body['plans'];
      if (plans is! List || plans.length > 1) protocolFail('invalid_shape');
      for (final p in plans) {
        exact(p, ['plan_id', 'plan_binding_hash']);
        _bytes(p['plan_id'], 16);
        _bytes(p['plan_binding_hash'], 32);
      }
    }
    final size = canonical(body).length;
    if (kind == 'survivor-evidence-result' && size > 49152) {
      protocolFail('limit_exceeded');
    }
  }

  /// Canonical payload for every new signature domain; ticket proof is raw.
  /// Frozen invitation, envelope and owner-list signatures retain their helpers.
  static List<int> signaturePayload(
    String kind,
    Map<String, dynamic> body, {
    String? proof,
  }) {
    checkBody(kind, body);
    if (kind == 'ticket-redeem-signature') {
      _bytes(proof, 32);
      return [...domainBytes(kind), ...canonical(body), ...unhex(proof!)];
    }
    if (proof != null) protocolFail('invalid_shape');
    return [...domainBytes(kind), ...canonical(body)];
  }

  /// Signs a validated body using the supplied endpoint or owner seed.
  static Future<Map<String, dynamic>> signMessage(
    String kind,
    Map<String, dynamic> body,
    List<int> seed, {
    String? proof,
  }) async {
    final saved = protocolMap(parseCanonical(canonical(body)));
    _signed(kind, {'body': saved, 'signature': '00' * 64});
    final signature = await Ed25519().sign(
      signaturePayload(kind, saved, proof: proof),
      keyPair: await Ed25519().newKeyPairFromSeed(seed),
    );
    return {'body': saved, 'signature': hex(signature.bytes)};
  }

  /// Checks a signature against caller-supplied pinned or reserved authority.
  static Future<void> verifyMessage(
    String kind,
    Map<String, dynamic> message,
    String publicKey, {
    String? proof,
  }) async {
    _signed(kind, message);
    _bytes(publicKey, 32);
    if (!await verifySignature(
      publicKey,
      signaturePayload(kind, protocolMap(message['body']), proof: proof),
      message['signature'],
    )) {
      protocolFail('invalid_signature');
    }
  }

  /// Commits the complete offer base and connector nonce before B's hello.
  static Future<String> createCommitment(
    Map<String, dynamic> offerBase,
    String connectorNonce,
  ) async {
    checkBody('offer', {...offerBase, 'sas_commitment': '00' * 32});
    _bytes(connectorNonce, 32);
    return hex(
      await sha256([
        ...domainBytes('sas-commit'),
        ...canonical({'offer': offerBase, 'connector_nonce': connectorNonce}),
      ]),
    );
  }

  /// Checks the nonce reveal against the exact saved offer commitment.
  static Future<void> verifyCommitment(
    Map<String, dynamic> offer,
    String nonce,
  ) async {
    final base = Map<String, dynamic>.from(protocolMap(offer['body']));
    final commitment = base.remove('sas_commitment');
    if (await createCommitment(base, nonce) != commitment) {
      protocolFail('commitment_mismatch');
    }
  }

  /// Reconstructs every frozen transcript field from the saved invitation.
  static Future<Map<String, dynamic>> transcript(
    Map<String, dynamic> offer,
    Map<String, dynamic> device,
    String deviceNonce,
    String connectorNonce,
  ) async {
    _signed('offer', offer);
    await verifyCommitment(offer, connectorNonce);
    _device(device);
    _bytes(deviceNonce, 32);
    final body = protocolMap(offer['body']);
    final invitation = protocolMap(body['invitation']);
    final i = protocolMap(invitation['body']);
    final qr = Map<String, dynamic>.from(protocolMap(i['qr']))
      ..remove('secret');
    return {
      'extension': 'trusted_add_code_v1',
      'revision': 6,
      'offer_hash': await hash(offer),
      'invitation_hash': await hash(invitation),
      'sas_commitment': body['sas_commitment'],
      'transcript': {
        ...qr,
        'owner_key': i['owner_key'],
        'device': device,
        'device_nonce': deviceNonce,
        'connector_nonce': connectorNonce,
      },
    };
  }

  /// Validates offer signatures and all saved transcript correlations.
  /// It does not authenticate intended A without B's local human comparison.
  static Future<void> verifyTranscript(
    Map<String, dynamic> offer,
    Map<String, dynamic> value,
    Map<String, dynamic> device,
    String deviceNonce,
    int now,
  ) async {
    checkBody('pair-transcript', value);
    final invitation = protocolMap(offer['body']['invitation']);
    await parseTrustedAddInvitation(canonical(invitation), now);
    await verifyMessage(
      'offer',
      offer,
      invitation['body']['qr']['connector_sign'],
    );
    _correlate(
      value,
      await transcript(
        offer,
        device,
        deviceNonce,
        value['transcript']['connector_nonce'],
      ),
    );
  }

  /// Derives transcript hash, both role proofs and the full six-byte SAS.
  static Future<Map<String, String>> pairValues(
    Map<String, dynamic> value,
    String secret,
  ) async {
    checkBody('pair-transcript', value);
    _bytes(secret, 32);
    final th = await sha256(canonical(value)), key = unhex(secret);
    final sas = hex(
      await hkdfExpand(await hmacSha256(th, key), [
        ...domainBytes('sas'),
        ...th,
      ], 6),
    );
    return {
      'transcript_hash': hex(th),
      'device_proof': hex(
        await hmacSha256(key, [...domainBytes('pair-device'), ...th]),
      ),
      'connector_proof': hex(
        await hmacSha256(key, [...domainBytes('pair-connector'), ...th]),
      ),
      'sas': sas,
      'display':
          '${sas.substring(0, 4)}-${sas.substring(4, 8)}-${sas.substring(8)}',
    };
  }

  /// B's capability proof; retrieval does not grant membership authority.
  static Future<String> ticketRequestProof(
    String ticketKey,
    Map<String, dynamic> body,
  ) async {
    _bytes(ticketKey, 32);
    checkBody('ticket-redeem-signature', body);
    return hex(
      await hmacSha256(unhex(ticketKey), [
        ...domainBytes('ticket-redeem'),
        ...canonical(body),
      ]),
    );
  }

  /// Authenticates the private invitation handoff before ticket-key erasure.
  static Future<String> ticketResultMac(
    String ticketKey,
    Map<String, dynamic> body,
  ) async {
    _bytes(ticketKey, 32);
    exact(body, ['request_id', 'ticket_hash', 'device', 'offer']);
    _bytes(body['request_id'], 16);
    _bytes(body['ticket_hash'], 32);
    _device(protocolMap(body['device']));
    _signed('offer', protocolMap(body['offer']));
    return hex(
      await hmacSha256(unhex(ticketKey), [
        ...domainBytes('ticket-result-mac'),
        ...canonical(body),
      ]),
    );
  }

  /// Exact ticket request/result HPKE info and canonical route-header AAD.
  static Map<String, List<int>> ticketHpkeContext(
    String direction,
    String ticketHash,
    Map<String, dynamic> header,
  ) {
    exact(header, [
      'extension',
      'revision',
      'origin',
      'ticket_id',
      'request_id',
    ]);
    _version(header);
    _origin(header['origin']);
    _bytes(header['ticket_id'], 16);
    _bytes(header['request_id'], 16);
    _bytes(ticketHash, 32);
    if (!['request', 'result'].contains(direction)) {
      protocolFail('invalid_shape');
    }
    return {
      'info': [...domainBytes('ticket-$direction'), ...unhex(ticketHash)],
      'aad': canonical(header),
    };
  }

  /// HPKE binds the complete signed survivor query and its exact body.
  static Future<Map<String, List<int>>> survivorHpkeContext(
    Map<String, dynamic> request,
  ) async {
    _signed('survivor-evidence-request', request);
    return {
      'info': [
        ...domainBytes('survivor-evidence-response'),
        ...await sha256(canonical(request)),
      ],
      'aad': canonical(request['body']),
    };
  }

  /// Common immutable comparison fields; cannot create local human consent.
  static Future<Map<String, dynamic>> comparisonContext(
    Map<String, dynamic> offer,
    Map<String, dynamic> value,
  ) async {
    checkBody('pair-transcript', value);
    final t = protocolMap(value['transcript']);
    _correlate(
      value,
      await transcript(
        offer,
        protocolMap(t['device']),
        t['device_nonce'],
        t['connector_nonce'],
      ),
    );
    final b = protocolMap(offer['body']);
    final i = protocolMap(b['invitation']['body']), qr = protocolMap(i['qr']);
    return {
      'extension': 'trusted_add_code_v1',
      'revision': 6,
      'binding': qr['binding'],
      'pair_id': qr['pair_id'],
      'offer_action_id': b['offer_action_id'],
      'requester': b['requester'],
      'offer_hash': value['offer_hash'],
      'invitation_hash': value['invitation_hash'],
      'transcript_hash': await hash(value),
      'device': t['device'],
      'owner_key': i['owner_key'],
      'epoch': i['epoch'],
      'list_hash': i['list_hash'],
      'expires': qr['expires'],
      'confirmed': true,
    };
  }

  /// Live precommit check of B's signature, deadline and exact transcript scope.
  /// Historical receipt validation uses [verifyMessage] and saved correlations;
  /// a receipt for a timely commit remains valid after offer expiry.
  static Future<void> verifyComparison(
    Map<String, dynamic> message,
    Map<String, dynamic> offer,
    Map<String, dynamic> value,
    int now,
  ) async {
    await verifyMessage(
      'joiner-comparison',
      message,
      value['transcript']['device']['sign_key'],
    );
    _lifetime(protocolMap(offer['body']['invitation']['body']['qr']), now);
    _correlate(protocolMap(message['body']), {
      ...await comparisonContext(offer, value),
      'sas_commitment': offer['body']['sas_commitment'],
    });
  }

  /// Live precommit check of owner approval and B confirmation hash binding.
  /// This is not a historical receipt acceptance gate; it enforces live expiry.
  static Future<void> verifyApproval(
    Map<String, dynamic> message,
    Map<String, dynamic> comparison,
    Map<String, dynamic> offer,
    Map<String, dynamic> value,
    int now,
  ) async {
    await verifyComparison(comparison, offer, value, now);
    await verifyMessage(
      'approve',
      message,
      offer['body']['invitation']['body']['owner_key'],
    );
    final body = protocolMap(message['body']);
    _lifetime(body, now);
    if ((body['issued'] as int) <
        offer['body']['invitation']['body']['qr']['issued']) {
      protocolFail('scope_mismatch');
    }
    _correlate(body, {
      ...await comparisonContext(offer, value),
      'b_confirmation_hash': await hash(comparison),
    });
  }

  /// Rejects cross-operation terminal replays; exact evidence retries are valid.
  /// Does not perform local cleanup or override a durable rejection fence.
  static Future<void> verifyTerminalReceipt(
    Map<String, dynamic> receipt,
    Map<String, dynamic> plan,
    String connectorKey,
  ) async {
    await verifyMessage('terminal-receipt', receipt, connectorKey);
    await verifyMessage('plan-binding', plan, connectorKey);
    final p = protocolMap(plan['body']);
    _correlate(protocolMap(receipt['body']), {
      for (final k in [
        'extension',
        'revision',
        'binding',
        'pair_id',
        'offer_hash',
        'invitation_hash',
        'transcript_hash',
        'predecessor_epoch',
        'predecessor_hash',
      ])
        k: p[k],
      'plans': [
        {'plan_id': p['plan_id'], 'plan_binding_hash': await hash(plan)},
      ],
    });
  }

  static const _prefix = 'extension revision';
  static const _bindingKeys = 'origin locator record_id record_salt';
  static const _schemas = {
    'offer-request':
        '$_prefix $_bindingKeys binding requester clientActionId epoch list_hash owner_key admin',
    'offer':
        '$_prefix $_bindingKeys requester offer_action_id ticket_hash invitation sas_commitment',
    'ticket-redeem-signature':
        '$_prefix origin ticket_id ticket_hash request_id device issued expires',
    'pair-transcript':
        '$_prefix offer_hash invitation_hash sas_commitment transcript',
    'ready': '$_prefix pair_id offer_hash transcript_hash device_id displayed',
    'joiner-comparison':
        '$_prefix binding pair_id offer_action_id confirmation_action_id requester offer_hash invitation_hash sas_commitment transcript_hash device owner_key epoch list_hash expires confirmed',
    'approve':
        '$_prefix binding pair_id offer_action_id approval_action_id requester offer_hash invitation_hash transcript_hash b_confirmation_hash device owner_key epoch list_hash issued expires confirmed',
    'plan-binding':
        '$_prefix binding plan_id pair_id offer_hash invitation_hash transcript_hash approval_hash b_confirmation_hash predecessor_epoch predecessor_hash next_epoch device expires',
    'commit-receipt':
        '$_prefix binding pair_id offer_hash invitation_hash transcript_hash b_confirmation_hash approval_hash plan_id plan_binding_hash predecessor_epoch predecessor_hash device_id epoch list_hash state',
    'join-status':
        '$_prefix binding pair_id offer_hash transcript_hash device_id request_id',
    'survivor-evidence-request':
        '$_prefix binding pair_id offer_hash plan_id plan_binding_hash predecessor_epoch predecessor_hash device_id request_id recipient',
    'survivor-evidence-result':
        '$_prefix request result plan_binding list receipt terminal',
    'abort': '$_prefix pair_id offer_hash transcript_hash reason',
    'terminal-receipt':
        '$_prefix binding pair_id offer_hash invitation_hash transcript_hash predecessor_epoch predecessor_hash plans state reason',
  };
  static final _idFields =
      'requester clientActionId pair_id offer_action_id confirmation_action_id approval_action_id ticket_id request_id device_id plan_id record_id'
          .split(' ')
          .toSet();
  static final _hashFields =
      'ticket_hash offer_hash invitation_hash sas_commitment transcript_hash b_confirmation_hash approval_hash plan_binding_hash predecessor_hash list_hash owner_key'
          .split(' ')
          .toSet();
  static const _terminalReasons = [
    'user_cancelled',
    'sas_mismatch',
    'pair_expired',
    'stale_epoch',
    'invalid_proof',
  ];

  static void _bytes(dynamic value, int size) {
    if (value is! String || value.length != 2 * size) {
      protocolFail('invalid_shape');
    }
    requireHex(value, size);
  }

  static void _binding(dynamic value) {
    if (value is! String ||
        !value.startsWith('gw-') ||
        value.length < 4 ||
        value.length > 83 ||
        RegExp(r'[^a-zA-Z0-9_-]').hasMatch(value.substring(3))) {
      protocolFail('invalid_shape');
    }
  }

  static void _symbols(dynamic s, int n) {
    if (s is! String ||
        s.length != n ||
        s.split('').any((c) => !alphabet.contains(c))) {
      protocolFail('invalid_code');
    }
  }

  static void _origin(dynamic s) {
    if (s is! String ||
        s.length > 2048 ||
        !s.startsWith('https://') ||
        s.codeUnits.any((c) => c > 127) ||
        s.contains(r'\')) {
      protocolFail('invalid_shape');
    }
    final u = Uri.tryParse(s);
    if (u == null ||
        !u.hasAuthority ||
        u.host.isEmpty ||
        s != u.origin ||
        u.userInfo.isNotEmpty ||
        u.path.isNotEmpty ||
        u.hasQuery ||
        u.hasFragment) {
      protocolFail('invalid_shape');
    }
  }

  static void _version(Map<String, dynamic> b) {
    if (b['extension'] != 'trusted_add_code_v1' || b['revision'] != 6) {
      protocolFail('unsupported_version');
    }
  }

  static void _recordBinding(Map<String, dynamic> b) {
    _origin(b['origin']);
    _symbols(b['locator'], 2);
    _bytes(b['record_id'], 16);
    _bytes(b['record_salt'], 16);
  }

  static void _device(Map<String, dynamic> d) {
    exact(d, ['id', 'key_id', 'sign_key', 'enc_key', 'admin']);
    _bytes(d['id'], 16);
    _bytes(d['key_id'], 16);
    _bytes(d['sign_key'], 32);
    _bytes(d['enc_key'], 32);
    if (d['admin'] != false) protocolFail('invalid_shape');
  }

  static void _lifetime(Map<String, dynamic> b, [int? now]) {
    requireInteger(b['issued']);
    requireInteger(b['expires']);
    if (now != null) requireInteger(now);
    checkProtocolTime(b['issued'], b['expires'], now ?? b['issued']);
  }

  static void _ticket(Map<String, dynamic> b, [int? now]) {
    exact(b, [
      ..._bindingKeys.split(' '),
      'extension',
      'revision',
      'ticket_id',
      'ticket_key',
      'bootstrap_enc',
      'issued',
      'expires',
    ]);
    _version(b);
    _recordBinding(b);
    _bytes(b['ticket_id'], 16);
    _bytes(b['ticket_key'], 32);
    _bytes(b['bootstrap_enc'], 32);
    _lifetime(b, now);
  }

  static void _header(Map<String, dynamic> b, [int? now]) {
    exact(b, [
      ..._bindingKeys.split(' '),
      'extension',
      'revision',
      'issued',
      'expires',
    ]);
    _version(b);
    _recordBinding(b);
    _lifetime(b, now);
  }

  static Map<String, dynamic> _kdfContext(Map<String, dynamic> h) => {
    'origin': h['origin'],
    'locator': h['locator'],
    'revision': h['revision'],
    'record_salt': h['record_salt'],
  };

  static void _correlate(
    Map<String, dynamic> actual,
    Map<String, dynamic> expected,
  ) {
    for (final e in expected.entries) {
      if (canonicalString(actual[e.key]) != canonicalString(e.value)) {
        protocolFail('scope_mismatch');
      }
    }
  }

  static List<int> _pad(Object? value, int bucket) {
    final bytes = canonical(value);
    if (bytes.length + 4 > bucket) protocolFail('limit_exceeded');
    return Uint8List(bucket)
      ..setAll(0, u32(bytes.length))
      ..setAll(4, bytes);
  }

  static Object? _unpad(List<int> bytes) {
    if (bytes.length < 4) protocolFail('invalid_shape');
    final n = ByteData.sublistView(
      Uint8List.fromList(bytes.sublist(0, 4)),
    ).getUint32(0);
    if (n > bytes.length - 4 || bytes.sublist(4 + n).any((b) => b != 0)) {
      protocolFail('invalid_shape');
    }
    return parseCanonical(bytes.sublist(4, 4 + n));
  }

  static void _signed(String kind, Map<String, dynamic> m) {
    exact(m, ['body', 'signature']);
    _bytes(m['signature'], 64);
    checkBody(kind, protocolMap(m['body']));
    final limit = kind == 'join-status'
        ? 1024
        : kind == 'survivor-evidence-request'
        ? 2048
        : kind == 'survivor-evidence-result'
        ? 49152
        : 1048576;
    if (canonical(m).length > limit) protocolFail('limit_exceeded');
  }

  static void _invitation(Map<String, dynamic> i) {
    exact(i, ['body', 'signature']);
    _bytes(i['signature'], 64);
    final b = protocolMap(i['body']), q = protocolMap(i['body']['qr']);
    exact(b, ['extension', 'qr', 'owner_key', 'admin', 'epoch', 'list_hash']);
    exact(q, [
      'v',
      'url',
      'binding',
      'mode',
      'pair_id',
      'secret',
      'issued',
      'expires',
      'connector_id',
      'connector_key_id',
      'connector_sign',
      'connector_enc',
    ]);
    if (b['extension'] != 'trusted_add_v1' ||
        b['admin'] != false ||
        q['v'] != 1 ||
        q['mode'] != 'e2e_v1') {
      protocolFail('invalid_shape');
    }
    _bytes(b['owner_key'], 32);
    _bytes(b['list_hash'], 32);
    requireInteger(b['epoch'], 1);
    if (b['epoch'] > 1024) protocolFail('limit_exceeded');
    for (final k in ['pair_id', 'connector_id', 'connector_key_id']) {
      _bytes(q[k], 16);
    }
    for (final k in ['secret', 'connector_sign', 'connector_enc']) {
      _bytes(q[k], 32);
    }
    _binding(q['binding']);
    // parsePairingQr applies the shared canonical URL and fixed lifetime checks.
    parsePairingQr(canonical(q), q['issued']);
    _lifetime(q);
    if (canonical(q).length > 8192 || canonical(i).length > 12288) {
      protocolFail('limit_exceeded');
    }
  }

  static void _frozenTranscript(Map<String, dynamic> t) {
    exact(t, [
      'v',
      'url',
      'binding',
      'mode',
      'pair_id',
      'issued',
      'expires',
      'connector_id',
      'connector_key_id',
      'connector_sign',
      'connector_enc',
      'owner_key',
      'device',
      'device_nonce',
      'connector_nonce',
    ]);
    final q = Map<String, dynamic>.from(t)
      ..remove('owner_key')
      ..remove('device')
      ..remove('device_nonce')
      ..remove('connector_nonce');
    _invitation({
      'body': {
        'extension': 'trusted_add_v1',
        'qr': {...q, 'secret': '00' * 32},
        'owner_key': t['owner_key'],
        'admin': false,
        'epoch': 1,
        'list_hash': '00' * 32,
      },
      'signature': '00' * 64,
    });
    _device(protocolMap(t['device']));
    if (t['connector_id'] == t['device']['id'] ||
        t['connector_key_id'] == t['device']['key_id']) {
      protocolFail('invalid_shape');
    }
    _bytes(t['device_nonce'], 32);
    _bytes(t['connector_nonce'], 32);
  }

  static void _evidenceResult(Map<String, dynamic> b) {
    checkBody('survivor-evidence-request', protocolMap(b['request']));
    if (![
      'pending',
      'committed',
      'noncommitted',
      'unavailable',
    ].contains(b['result'])) {
      protocolFail('invalid_shape');
    }
    for (final e in {
      'plan_binding': 'plan-binding',
      'receipt': 'commit-receipt',
      'terminal': 'terminal-receipt',
    }.entries) {
      if (b[e.key] != null) _signed(e.value, protocolMap(b[e.key]));
    }
    if (b['result'] == 'committed') {
      if (b['plan_binding'] == null ||
          b['list'] == null ||
          b['receipt'] == null ||
          b['terminal'] != null) {
        protocolFail('invalid_shape');
      }
    } else if (b['result'] == 'noncommitted') {
      if (b['plan_binding'] == null ||
          b['terminal'] == null ||
          b['list'] != null ||
          b['receipt'] != null) {
        protocolFail('invalid_shape');
      }
    } else if ([
      'plan_binding',
      'list',
      'receipt',
      'terminal',
    ].any((k) => b[k] != null)) {
      protocolFail('invalid_shape');
    }
    if (b['list'] != null) {
      exact(b['list'], ['body', 'signer', 'signature']);
      _bytes(b['list']['signature'], 64);
    }
  }
}
