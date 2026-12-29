// SPDX-License-Identifier: MIT
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart'
    show SecretBoxAuthenticationError;

import '../../../services/e2e/protocol/protocol.dart';
import '../../../services/e2e/protocol/boot_pairing_window.dart';

/// Operation-bound boot trust. Legacy manual QR/SAS remains a separate path.
// A live owner supplies its anchored epoch for its exact original setup.
// Independent protocol admission/restart still uses wall time; the signed
// lifetime, future-issuance rejection and expiry bounds remain identical.
void checkBootSetup(Map<String, dynamic> s, int now) {
  exact(s, [
    'extension',
    'mode',
    'url',
    'operation_id',
    'binding',
    'pair_id',
    'issued',
    'expires',
    'owner_key',
    'device',
    'device_nonce',
    'provider',
  ]);
  if (s['extension'] != 'boot_pairing_v1' || s['mode'] != 'e2e_v1') {
    protocolFail('downgrade_refused');
  }
  requireBinding(s['binding']);
  requireHex(s['operation_id'], 16);
  requireHex(s['pair_id'], 16);
  requireHex(s['owner_key'], 32);
  requireHex(s['device_nonce'], 32);
  checkBootDevice(protocolMap(s['device']));
  requireInteger(s['issued']);
  requireInteger(s['expires']);
  final issued = s['issued'] as int, expires = s['expires'] as int;
  if (expires <= issued ||
      expires - issued > bootPairingWindow.inMilliseconds ||
      now < issued ||
      now >= expires) {
    protocolFail('pair_expired');
  }
  if (s['device']['admin'] != true ||
      !['hetzner', 'digitalOcean', 'manual'].contains(s['provider']) ||
      s['url'] is! String) {
    protocolFail('invalid_shape');
  }
  if (s['provider'] == 'manual' &&
      s['binding'] != 'gw-byoc-${s['operation_id']}') {
    protocolFail('invalid_shape');
  }
  final raw = s['url'] as String, u = Uri.tryParse(raw);
  if (u == null ||
      !['https', 'wss'].contains(u.scheme) ||
      !u.hasAuthority ||
      u.host.isEmpty ||
      u.host != u.host.toLowerCase() ||
      u.userInfo.isNotEmpty ||
      u.hasQuery ||
      u.hasFragment ||
      u.path != '/e2e/v1' ||
      u.toString() != raw ||
      raw.length > 2048 ||
      u.hasPort && u.port == 443) {
    protocolFail('invalid_shape');
  }
}

void checkBootDevice(Map<String, dynamic> d) {
  exact(d, ['id', 'key_id', 'sign_key', 'enc_key', 'admin']);
  requireHex(d['id'], 16);
  requireHex(d['key_id'], 16);
  requireHex(d['sign_key'], 32);
  requireHex(d['enc_key'], 32);
  if (d['admin'] is! bool) protocolFail('invalid_shape');
}

void checkBootTranscript(Map<String, dynamic> t, int now) {
  exact(t, ['setup', 'server_id', 'connector', 'connector_nonce']);
  final s = protocolMap(t['setup']), c = protocolMap(t['connector']);
  checkBootSetup(s, now);
  checkBootDevice(c);
  requireHex(t['connector_nonce'], 32);
  if (c['admin'] != false ||
      t['server_id'] is! String ||
      !RegExp(r'^[A-Za-z0-9_-]{1,80}$').hasMatch(t['server_id'])) {
    protocolFail('invalid_shape');
  }
  if (s['provider'] == 'manual' &&
      t['server_id'] != 'manual-${s['operation_id']}') {
    protocolFail('invalid_shape');
  }
  for (final key in ['id', 'key_id', 'sign_key', 'enc_key']) {
    if (c[key] == s['device'][key]) protocolFail('invalid_shape');
  }
  if (canonical(t).length > 8192) protocolFail('limit_exceeded');
}

Future<Map<String, dynamic>> bootProofs(
  Map<String, dynamic> transcript,
  List<int> secret,
  int now,
) async {
  checkBootTranscript(transcript, now);
  if (secret.length != 32) protocolFail('invalid_key');
  final h = await sha256(canonical(transcript));
  return {
    'hash': hex(h),
    'connector_proof': hex(
      await hmacSha256(secret, [...domain('boot-connector'), ...h]),
    ),
    'device_proof': hex(
      await hmacSha256(secret, [...domain('boot-device'), ...h]),
    ),
  };
}

Future<void> verifyBootProof(
  Map<String, dynamic> proof,
  List<int> secret,
  int now,
) async {
  final t = protocolMap(proof['transcript']);
  final derived = await bootProofs(t, secret, now);
  requireHex(proof['connector_proof'], 32);
  requireHex(proof['connector_signature'], 64);
  if (!constantTimeEqual(
        unhex(proof['connector_proof']),
        unhex(derived['connector_proof']),
      ) ||
      !await verifySignature(t['connector']['sign_key'], [
        ...domain('boot-transcript'),
        ...canonical(t),
      ], proof['connector_signature'])) {
    protocolFail('invalid_signature');
  }
}

Map<String, dynamic> bootListBody(Map<String, dynamic> t) => {
  'v': 1,
  'binding': t['setup']['binding'],
  'epoch': 1,
  'previous': '00' * 32,
  'owner_key': t['setup']['owner_key'],
  'connector': t['connector'],
  'devices': [t['setup']['device']],
};

/// Before an unknown connector key is trusted, decrypt only to inspect its
/// bounded descriptor, then verify the entire original signed envelope.
Future<Map<String, dynamic>> openBootAnnouncement(
  Map<String, dynamic> e,
  Map<String, dynamic> setup,
  HpkeRecipient recipient,
) async {
  try {
    return await _openBootAnnouncement(e, setup, recipient);
  } on SecretBoxAuthenticationError {
    // A native decrypt error can contain private data. The caller logs only
    // this fixed rejection and keeps inspecting the remaining candidates.
    throw const FormatException('candidate_rejected');
  }
}

Future<Map<String, dynamic>> _openBootAnnouncement(
  Map<String, dynamic> e,
  Map<String, dynamic> setup,
  HpkeRecipient recipient,
) async {
  if (canonical(e).length > 150000) protocolFail('limit_exceeded');
  exact(e, ['header', 'wraps', 'ciphertext', 'signature']);
  final h = protocolMap(e['header']);
  exact(h, [
    'v',
    'mode',
    'binding',
    'epoch',
    'sender',
    'seq',
    'id',
    'time',
    'notify_class',
    'bucket',
    'nonce',
    'recipients',
  ]);
  requireHex(h['sender'], 16);
  requireHex(h['id'], 16);
  requireHex(h['nonce'], 12);
  requireInteger(h['time']);
  if (h['v'] != 1 ||
      h['mode'] != 'e2e_v1' ||
      h['bucket'] is! int ||
      h['bucket'] < 1024 ||
      (h['bucket'] & (h['bucket'] - 1)) != 0) {
    protocolFail('invalid_shape');
  }
  if (h['binding'] != setup['binding'] ||
      h['epoch'] != 1 ||
      h['seq'] != 1 ||
      h['notify_class'] != 'silent' ||
      h['bucket'] > 65536 ||
      canonicalString(h['recipients']) !=
          canonicalString([
            {'id': setup['device']['id'], 'key_id': setup['device']['key_id']},
          ]) ||
      e['wraps'] is! List ||
      (e['wraps'] as List).length != 1) {
    protocolFail('invalid_shape');
  }
  final wrap = protocolMap(e['wraps'][0]);
  exact(wrap, ['id', 'enc', 'ct']);
  if (wrap['id'] != setup['device']['id']) protocolFail('recipient_mismatch');
  requireHex(wrap['enc'], 32);
  requireHex(wrap['ct'], 48);
  requireHex(e['ciphertext'], (h['bucket'] as int) + 16);
  final key = Uint8List.fromList(
    await hpkeOpen(
      recipient,
      unhex(wrap['enc']),
      [...domain('wrap'), ...await sha256(canonical(h))],
      canonical({'header': h, 'recipient': wrap['id']}),
      unhex(wrap['ct']),
    ),
  );
  try {
    final plain = Uint8List.fromList(
      await aesOpen(
        key,
        unhex(h['nonce']),
        canonical(h),
        unhex(e['ciphertext']),
      ),
    );
    try {
      if (plain.length != h['bucket']) protocolFail('invalid_shape');
      final n = ByteData.sublistView(plain).getUint32(0);
      if (n > plain.length - 4 || plain.skip(4 + n).any((b) => b != 0)) {
        protocolFail('invalid_shape');
      }
      final p = protocolMap(
        parseCanonical(plain.sublist(4, 4 + n), maxBytes: 8192),
      );
      exact(p, ['kind', 'operation', 'body']);
      if (p['kind'] != 'boot_pairing_v1' || p['operation'] != 'announce') {
        protocolFail('downgrade_refused');
      }
      final proof = protocolMap(p['body']);
      exact(proof, ['transcript', 'connector_proof', 'connector_signature']);
      final t = protocolMap(proof['transcript']);
      exact(t, ['setup', 'server_id', 'connector', 'connector_nonce']);
      // Inspect these fields before bootListBody indexes them. A sealed but
      // malformed transcript is still untrusted candidate input.
      final candidateSetup = protocolMap(t['setup']);
      requireInteger(candidateSetup['issued']);
      checkBootSetup(candidateSetup, candidateSetup['issued'] as int);
      final connector = protocolMap(t['connector']);
      checkBootDevice(connector);
      // The envelope verifier requires one signer per endpoint ID. Reject an
      // ambiguous descriptor before its lookup can throw a local StateError.
      if (connector['id'] == candidateSetup['device']['id']) {
        protocolFail('candidate_rejected');
      }
      final list = {'body': bootListBody(t)};
      await openEnvelope(e, setup['device']['id'], recipient, list);
      return proof;
    } finally {
      plain.fillRange(0, plain.length, 0);
    }
  } finally {
    key.fillRange(0, key.length, 0);
  }
}

Future<void> verifyBootCommit(
  Map<String, dynamic> p,
  List<int> secret,
  int now,
) async {
  exact(p, [
    'transcript',
    'connector_proof',
    'connector_signature',
    'device_proof',
    'device_signature',
    'list',
  ]);
  await verifyBootProof(p, secret, now);
  final t = protocolMap(p['transcript']);
  final proof = await bootProofs(t, secret, now);
  requireHex(p['device_proof'], 32);
  requireHex(p['device_signature'], 64);
  if (!constantTimeEqual(
        unhex(p['device_proof']),
        unhex(proof['device_proof']),
      ) ||
      !await verifySignature(t['setup']['device']['sign_key'], [
        ...domain('boot-transcript'),
        ...canonical(t),
      ], p['device_signature'])) {
    protocolFail('invalid_signature');
  }
  await verifyDeviceList(protocolMap(p['list']), t['setup']['owner_key']);
  if (canonicalString(p['list']['body']) != canonicalString(bootListBody(t))) {
    protocolFail('untrusted_signer');
  }
}
