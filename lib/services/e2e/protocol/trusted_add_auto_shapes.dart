// SPDX-License-Identifier: MIT
part of 'trusted_add_auto.dart';

const _prefix = 'extension revision confirmation capability group_id';
const _record = 'origin locator record_id record_salt';
const _context =
    '$_prefix binding pair_id offer_hash transcript_hash device predecessor_epoch predecessor_hash expires label_hash';
const _schemas = {
  'group-create': '$_prefix request r6_request',
  'offer-request':
      '$_prefix $_record binding requester action_id predecessor_epoch predecessor_hash owner_key admin issued expires r6_record r6_action_id',
  'offer':
      '$_prefix $_record requester offer_action_id request_hash ticket_hash invitation issued expires commitment',
  'group-ready':
      '$_prefix binding request_hash r6_offer_hash r7_offer_hash issued expires published',
  'ticket':
      '$_prefix $_record ticket_id ticket_key bootstrap_enc issued expires',
  'record-header': '$_prefix $_record issued expires',
  'ticket-request':
      '$_prefix origin ticket_id ticket_hash request_id device issued expires',
  'ticket-result': '$_prefix request_id ticket_hash device offer offer_request',
  'hpke-header': '$_prefix origin ticket_id request_id',
  'hello': '$_prefix pair_id offer_hash device device_nonce',
  'auto-accept': _context,
  'auto-approve': '$_context acceptance_hash',
  // Also embedded as membership_plan.add_auto_start; the signed shape is unchanged.
  'plan-start': '$_context acceptance_hash approval_hash plan_id next_epoch',
  'plan-binding':
      '$_context acceptance_hash approval_hash plan_id next_epoch plan_start_hash list_hash',
  'commit-receipt':
      '$_context acceptance_hash approval_hash plan_id plan_binding_hash epoch list_hash state',
  'device-label':
      '$_prefix binding pair_id transcript_hash device name platform',
  'device-metadata':
      '$_prefix binding pair_id transcript_hash device name platform added_by added_at label_hash epoch list_hash',
  'device_added':
      '$_prefix binding pair_id transcript_hash device epoch list_hash added_at receipt_hash metadata_hash',
  'cancel':
      '$_prefix binding pair_id transcript_hash requester request_id reason',
  'terminal-receipt':
      '$_prefix binding selected_revision pair_id offer_hash transcript_hash predecessor_epoch predecessor_hash plans state reason',
  'evidence-request':
      '$_prefix binding pair_id transcript_hash device_id request_id recipient plan_id plan_start_hash predecessor_epoch predecessor_hash',
  'evidence-result':
      '$_prefix request state missing_survivors acceptance approval start plan list receipt terminal label metadata event',
};
final _ids =
    'group_id record_id record_salt requester action_id r6_action_id offer_action_id ticket_id request_id pair_id plan_id device_id added_by'
        .split(' ')
        .toSet();
final _hashes =
    'predecessor_hash owner_key request_hash ticket_hash commitment transcript_hash offer_hash acceptance_hash approval_hash plan_binding_hash plan_start_hash list_hash label_hash receipt_hash metadata_hash r6_offer_hash r7_offer_hash ticket_key bootstrap_enc device_nonce'
        .split(' ')
        .toSet();

void _bytes(dynamic value, int size) {
  if (value is! String || value.length != 2 * size) {
    protocolFail('invalid_shape');
  }
  requireHex(value, size);
}

void _binding(dynamic value) {
  if (value is! String ||
      !value.startsWith('gw-') ||
      value.length < 4 ||
      value.length > 83 ||
      RegExp(r'[^a-zA-Z0-9_-]').hasMatch(value.substring(3))) {
    protocolFail('invalid_shape');
  }
}

void _origin(dynamic s) {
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

void _device(Map<String, dynamic> d) {
  exact(d, ['id', 'key_id', 'sign_key', 'enc_key', 'admin']);
  _bytes(d['id'], 16);
  _bytes(d['key_id'], 16);
  _bytes(d['sign_key'], 32);
  _bytes(d['enc_key'], 32);
  if (d['admin'] != false) protocolFail('invalid_shape');
}

void _correlate(Map<String, dynamic> actual, Map<String, dynamic> expected) {
  for (final e in expected.entries) {
    if (canonicalString(actual[e.key]) != canonicalString(e.value)) {
      protocolFail('scope_mismatch');
    }
  }
}

List<int> _pad(Object? value, int bucket) {
  final bytes = canonical(value);
  if (bytes.length + 4 > bucket) protocolFail('limit_exceeded');
  return Uint8List(bucket)
    ..setAll(0, u32(bytes.length))
    ..setAll(4, bytes);
}

Object? _unpad(List<int> bytes) {
  if (bytes.length < 4) protocolFail('invalid_shape');
  final n = ByteData.sublistView(
    Uint8List.fromList(bytes.sublist(0, 4)),
  ).getUint32(0);
  if (n > bytes.length - 4 || bytes.sublist(4 + n).any((b) => b != 0)) {
    protocolFail('invalid_shape');
  }
  return parseCanonical(bytes.sublist(4, 4 + n));
}

void _invitation(Map<String, dynamic> i) {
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

void _mode(Map<String, dynamic> b, {bool transcript = false}) {
  if ((!transcript && b['extension'] != TrustedAddAuto.mode['extension']) ||
      b['revision'] != 7 ||
      b['confirmation'] != TrustedAddAuto.mode['confirmation'] ||
      b['capability'] != TrustedAddAuto.mode['capability']) {
    protocolFail('unsupported_version');
  }
  _bytes(b['group_id'], 16);
}

void _lifetime(Map<String, dynamic> b) =>
    TrustedAddAuto.lifetime(b, b['issued']);
void _recordBinding(Map<String, dynamic> b) {
  _origin(b['origin']);
  if (b['locator'] is! String ||
      !RegExp(r'^[A-HJ-NP-Z2-9]{2}$').hasMatch(b['locator'])) {
    protocolFail('invalid_shape');
  }
  _bytes(b['record_id'], 16);
  _bytes(b['record_salt'], 16);
}

void _signed(String kind, Map<String, dynamic> m) {
  exact(m, ['body', 'signature']);
  _bytes(m['signature'], 64);
  _checkBody(kind, protocolMap(m['body']));
}

void _checkBody(String kind, Map<String, dynamic> b) {
  if (kind == 'pair-transcript') {
    exact(
      b,
      'v url binding mode pair_id issued expires connector_id connector_key_id connector_sign connector_enc owner_key device device_nonce connector_nonce revision confirmation capability group_id offer_hash'
          .split(' '),
    );
    _mode(b, transcript: true);
    final q = Map<String, dynamic>.from(b);
    for (final k in [
      'revision',
      'confirmation',
      'capability',
      'group_id',
      'offer_hash',
      'owner_key',
      'device',
      'device_nonce',
      'connector_nonce',
    ]) {
      q.remove(k);
    }
    _invitation({
      'body': {
        'extension': 'trusted_add_v1',
        'qr': {...q, 'secret': '00' * 32},
        'owner_key': b['owner_key'],
        'admin': false,
        'epoch': 1,
        'list_hash': '00' * 32,
      },
      'signature': '00' * 64,
    });
    _device(protocolMap(b['device']));
    _bytes(b['device_nonce'], 32);
    _bytes(b['connector_nonce'], 32);
    _bytes(b['offer_hash'], 32);
    if (b['connector_id'] == b['device']['id'] ||
        b['connector_key_id'] == b['device']['key_id']) {
      protocolFail('invalid_shape');
    }
    return;
  }
  final schema = _schemas[kind];
  if (schema == null) protocolFail('unsupported_operation');
  exact(b, schema.split(' '));
  _mode(b);
  for (final e in b.entries) {
    final k = e.key, v = e.value;
    if (v == null &&
        ['cancel', 'terminal-receipt', 'evidence-request'].contains(kind) &&
        [
          'pair_id',
          'offer_hash',
          'transcript_hash',
          'plan_id',
          'plan_start_hash',
        ].contains(k)) {
      continue;
    }
    if (_ids.contains(k)) _bytes(v, 16);
    if (_hashes.contains(k)) _bytes(v, 32);
    if (['issued', 'expires', 'added_at', 'missing_survivors'].contains(k)) {
      requireInteger(v);
    }
    if (['predecessor_epoch', 'epoch', 'next_epoch'].contains(k)) {
      requireInteger(v, 1);
    }
  }
  if (b.containsKey('binding')) _binding(b['binding']);
  if (b.containsKey('origin')) _origin(b['origin']);
  if (b.containsKey('record_salt')) _recordBinding(b);
  if (b.containsKey('device')) _device(protocolMap(b['device']));
  if (b.containsKey('issued')) _lifetime(b);
  if (b.containsKey('name')) {
    final name = b['name'];
    if (name is! String ||
        name.trim() != name ||
        RegExp(r'[\x00-\x1f\x7f-\x9f]').hasMatch(name) ||
        name.runes.isEmpty ||
        name.runes.length > 64) {
      protocolFail('invalid_shape');
    }
    if (![
      'android',
      'ios',
      'macos',
      'windows',
      'linux',
    ].contains(b['platform'])) {
      protocolFail('invalid_shape');
    }
  }
  if (kind == 'offer-request') {
    if (b['admin'] != false) protocolFail('invalid_shape');
    final r = protocolMap(b['r6_record']);
    exact(r, _record.split(' '));
    _recordBinding(r);
    if (b['origin'] != r['origin'] ||
        b['locator'] != r['locator'] ||
        b['record_id'] == r['record_id'] ||
        b['record_salt'] == r['record_salt'] ||
        b['action_id'] == b['r6_action_id']) {
      protocolFail('scope_mismatch');
    }
  }
  if (kind == 'group-create') {
    _signed('offer-request', protocolMap(b['request']));
    final r = protocolMap(b['r6_request']);
    exact(r, ['body', 'signature']);
    _bytes(r['signature'], 64);
    TrustedAddCode.checkBody('offer-request', protocolMap(r['body']));
    _correlate(b, {'group_id': b['request']['body']['group_id']});
  }
  if (kind == 'offer') {
    _invitation(protocolMap(b['invitation']));
    _correlate(b, {
      'issued': b['invitation']['body']['qr']['issued'],
      'expires': b['invitation']['body']['qr']['expires'],
    });
  }
  if (kind == 'group-ready' && b['published'] != true) {
    protocolFail('invalid_shape');
  }
  if (kind == 'ticket-result') {
    _signed('offer', protocolMap(b['offer']));
    _signed('offer-request', protocolMap(b['offer_request']));
  }
  if (['plan-start', 'plan-binding'].contains(kind) &&
      b['next_epoch'] != b['predecessor_epoch'] + 1) {
    protocolFail('invalid_shape');
  }
  if (kind == 'commit-receipt' &&
      (b['state'] != 'committed' || b['epoch'] != b['predecessor_epoch'] + 1)) {
    protocolFail('invalid_shape');
  }
  if (kind == 'cancel' &&
      (b['reason'] != 'user_cancelled' ||
          b['pair_id'] == null && b['transcript_hash'] != null)) {
    protocolFail('invalid_shape');
  }
  if (kind == 'terminal-receipt') {
    const reasons = {
      'cancelled': 'user_cancelled',
      'expired': 'pair_expired',
      'stale': 'stale_epoch',
      'failed': 'invalid_proof',
    };
    if (!reasons.containsKey(b['state']) ||
        reasons[b['state']] != b['reason'] ||
        ![null, 6, 7].contains(b['selected_revision'])) {
      protocolFail('invalid_shape');
    }
    final plans = b['plans'];
    if (plans is! List || plans.length > 1) protocolFail('invalid_shape');
    for (final p in plans) {
      exact(p, ['plan_id', 'plan_start_hash']);
      _bytes(p['plan_id'], 16);
      _bytes(p['plan_start_hash'], 32);
    }
    if (b['selected_revision'] == null) {
      if (b['pair_id'] != null ||
          b['offer_hash'] != null ||
          b['transcript_hash'] != null ||
          plans.isNotEmpty) {
        protocolFail('invalid_shape');
      }
    } else if (b['pair_id'] == null || b['offer_hash'] == null) {
      protocolFail('invalid_shape');
    }
    if (plans.isNotEmpty &&
        (b['selected_revision'] != 7 || b['transcript_hash'] == null)) {
      protocolFail('invalid_shape');
    }
  }
  if (kind == 'evidence-request' &&
      (!['reserved', 'predecessor', 'proposal'].contains(b['recipient']) ||
          (b['plan_id'] == null) != (b['plan_start_hash'] == null))) {
    protocolFail('invalid_shape');
  }
  if (kind == 'evidence-result') _evidenceResult(b);
  if (canonical(b).length > (kind == 'evidence-result' ? 65536 : 32768)) {
    protocolFail('limit_exceeded');
  }
}

void _evidenceResult(Map<String, dynamic> b) {
  _checkBody('evidence-request', protocolMap(b['request']));
  _correlate(b, {'group_id': b['request']['group_id']});
  if (![
        'pending',
        'committed',
        'noncommitted',
        'unavailable',
      ].contains(b['state']) ||
      b['missing_survivors'] > 33) {
    protocolFail('invalid_shape');
  }
  const kinds = {
    'acceptance': 'auto-accept',
    'approval': 'auto-approve',
    'start': 'plan-start',
    'plan': 'plan-binding',
    'receipt': 'commit-receipt',
    'terminal': 'terminal-receipt',
    'label': 'device-label',
    'metadata': 'device-metadata',
    'event': 'device_added',
  };
  for (final e in kinds.entries) {
    if (b[e.key] != null) _signed(e.value, protocolMap(b[e.key]));
  }
  const fields = [
    'acceptance',
    'approval',
    'start',
    'plan',
    'list',
    'receipt',
    'terminal',
    'label',
    'metadata',
    'event',
  ];
  if (b['state'] == 'committed') {
    if (fields.where((k) => k != 'terminal').any((k) => b[k] == null) ||
        b['terminal'] != null ||
        b['missing_survivors'] != 0) {
      protocolFail('invalid_shape');
    }
    exact(b['list'], ['body', 'signer', 'signature']);
    _bytes(b['list']['signature'], 64);
  } else if (b['state'] == 'noncommitted') {
    if (b['terminal'] == null ||
        fields
            .where((k) => !['terminal', 'start', 'plan'].contains(k))
            .any((k) => b[k] != null) ||
        b['missing_survivors'] != 0) {
      protocolFail('invalid_shape');
    }
  } else if (fields.any((k) => b[k] != null) ||
      b['state'] == 'unavailable' && b['missing_survivors'] != 0) {
    protocolFail('invalid_shape');
  }
}
