// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import '../manual_pairing_clock.dart';
import 'protocol.dart';

const _qrKeys = [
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
];
const _transcriptKeys = [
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
];

void _endpoint(dynamic d) {
  exact(d, ['id', 'key_id', 'sign_key', 'enc_key', 'admin']);
  requireHex(d['id'], 16);
  requireHex(d['key_id'], 16);
  requireHex(d['sign_key'], 32);
  requireHex(d['enc_key'], 32);
  if (d['admin'] is! bool) protocolFail('invalid_shape');
}

void _common(Map<String, dynamic> t, int now) {
  if (t['mode'] != 'e2e_v1') protocolFail('downgrade_refused');
  if (t['v'] != 1) protocolFail('unsupported_version');
  requireBinding(t['binding']);
  requireHex(t['pair_id'], 16);
  requireInteger(t['issued']);
  requireInteger(t['expires']);
  requireInteger(now);
  final issued = t['issued'] as int, expires = t['expires'] as int;
  checkProtocolTime(issued, expires, now);
  if (t['url'] is! String) protocolFail('invalid_shape');
  final raw = t['url'] as String;
  final u = Uri.tryParse(raw);
  if (u == null ||
      !['https', 'wss'].contains(u.scheme) ||
      !u.hasAuthority ||
      u.host.isEmpty ||
      u.userInfo.isNotEmpty ||
      u.hasQuery ||
      u.hasFragment ||
      utf8.encode(raw).length > 2048 ||
      u.toString() != raw ||
      u.path.isEmpty ||
      u.host != u.host.toLowerCase() ||
      (u.scheme == 'https' && u.hasPort && u.port == 443) ||
      (u.scheme == 'wss' && u.hasPort && u.port == 443)) {
    protocolFail('invalid_shape');
  }
  requireHex(t['connector_id'], 16);
  requireHex(t['connector_key_id'], 16);
  requireHex(t['connector_sign'], 32);
  requireHex(t['connector_enc'], 32);
  if (canonical(t).length > 8192) protocolFail('limit_exceeded');
}

/// QR text is UCJ-1, not a URL carrying a secret in query or fragment.
Map<String, dynamic> parsePairingQr(List<int> wire, int now) {
  final qr = protocolMap(parseCanonical(wire, maxBytes: 8192));
  exact(qr, _qrKeys);
  _common(qr, now);
  requireHex(qr['secret'], 32);
  return qr;
}

/// Computes the frozen SAS and both role proofs for one exact transcript.
Future<Map<String, dynamic>> pairing(
  Map<String, dynamic> t,
  List<int> secret,
  int now,
) async {
  exact(t, _transcriptKeys);
  _common(t, now);
  _endpoint(t['device']);
  if (t['connector_id'] == t['device']['id'] ||
      t['connector_key_id'] == t['device']['key_id']) {
    protocolFail('invalid_shape');
  }
  requireHex(t['owner_key'], 32);
  requireHex(t['device_nonce'], 32);
  requireHex(t['connector_nonce'], 32);
  if (secret.length != 32) protocolFail('invalid_key');
  final digest = await sha256(canonical(t));
  final prk = await hmacSha256(digest, secret);
  final sas = hex(await hkdfExpand(prk, [...domain('sas'), ...digest], 6));
  return {
    'hash': hex(digest),
    'device_proof': hex(
      await hmacSha256(secret, [...domain('pair-device'), ...digest]),
    ),
    'connector_proof': hex(
      await hmacSha256(secret, [...domain('pair-connector'), ...digest]),
    ),
    'sas': '${sas.substring(0, 4)}-${sas.substring(4, 8)}-${sas.substring(8)}',
  };
}

/// Foreground pairing state. All terminal states erase the protected secret.
final class PairingSession {
  PairingSession({
    required this.store,
    required this.sign,
    required this.now,
    Duration Function()? elapsed,
  }) : _elapsed = elapsed;
  final SecureProtocolStore store;
  final Future<Signature> Function(List<int>) sign;

  /// Protocol freshness checks retain the caller's wall clock.
  final int Function() now;
  final Duration Function()? _elapsed;
  ManualPairingClock? _clock;
  String? _clockPairId;

  int _liveNow(Map<String, dynamic> pair) {
    if (_clockPairId != pair['id']) {
      // A restored session validates the original expiry against a new epoch.
      _clock = ManualPairingClock(wallNow: now, elapsed: _elapsed);
      _clockPairId = pair['id'] as String;
    }
    return _clock!.now();
  }

  Future<void> begin(
    List<int> qrWire,
    Map<String, dynamic> device,
    String ownerKey, {
    String? deviceNonce,
  }) => store.transaction((state) async {
    if (state['list'] != null) protocolFail('pair_used');
    final time = now();
    final clock = ManualPairingClock(wallNow: () => time, elapsed: _elapsed);
    final qr = parsePairingQr(qrWire, time);
    if (qr['binding'] != store.binding) protocolFail('invalid_shape');
    _endpoint(device);
    requireHex(ownerKey, 32);
    final pairs = List<dynamic>.from(state['pairs'] as List? ?? []);
    if (pairs.any((p) => p['id'] == qr['pair_id'])) protocolFail('pair_used');
    final active = state['pair'];
    if (active != null) protocolFail('pair_used');
    final nonce = deviceNonce ?? hex(randomBytes(32));
    requireHex(nonce, 32);
    state['pair'] = {
      'id': qr['pair_id'],
      'qr': qr,
      'device': jsonDecode(jsonEncode(device)),
      'owner': ownerKey,
      'nonce': nonce,
      'state': 'offered',
    };
    pairs.add({'id': qr['pair_id'], 'state': 'offered'});
    state['pairs'] = pairs;
    _clock = clock;
    _clockPairId = qr['pair_id'] as String;
  });

  /// Returns only the hello body; it never includes the QR secret.
  Future<Map<String, dynamic>> hello() => _withActive((state) async {
    final p = _active(state);
    return {
      'device': p['device'],
      'device_nonce': p['nonce'],
      'owner_key': p['owner'],
    };
  });

  Future<Map<String, dynamic>> challenge(Map<String, dynamic> challenge) async {
    try {
      return await _withActive((state) async {
        final p = _active(state);
        exact(challenge, [
          'transcript',
          'connector_proof',
          'connector_signature',
        ]);
        final t = protocolMap(challenge['transcript']);
        final qr = protocolMap(p['qr']);
        for (final key in _qrKeys.where((k) => k != 'secret')) {
          if (t[key] != qr[key]) protocolFail('invalid_shape');
        }
        if (canonicalString(t['device']) != canonicalString(p['device']) ||
            t['owner_key'] != p['owner'] ||
            t['device_nonce'] != p['nonce']) {
          protocolFail('invalid_shape');
        }
        final secret = Uint8List.fromList(unhex(qr['secret'] as String));
        try {
          // Signed timestamps retain protocol freshness against the wall clock.
          final derived = await pairing(t, secret, now());
          requireHex(challenge['connector_proof'], 32);
          requireHex(challenge['connector_signature'], 64);
          if (!constantTimeEqual(
            unhex(challenge['connector_proof']),
            unhex(derived['connector_proof']),
          )) {
            protocolFail('invalid_signature');
          }
          final signed = [...domain('pair-transcript'), ...canonical(t)];
          if (!await verifySignature(
            t['connector_sign'] as String,
            signed,
            challenge['connector_signature'] as String,
          )) {
            protocolFail('invalid_signature');
          }
          final signature = await sign(signed);
          if (!await verifySignature(
            t['device']['sign_key'],
            signed,
            hex(signature.bytes),
          )) {
            protocolFail('untrusted_signer');
          }
          p['transcript'] = t;
          p['hash'] = derived['hash'];
          p['sas'] = derived['sas'];
          p['fingerprint'] = hex(await sha256(unhex(t['connector_sign'])));
          p['state'] = 'comparing';
          p['proof'] = {
            'transcript': t,
            'device_proof': derived['device_proof'],
            'connector_proof': challenge['connector_proof'],
            'device_signature': hex(signature.bytes),
            'connector_signature': challenge['connector_signature'],
          };
          return {
            'sas': p['sas'],
            'fingerprint': p['fingerprint'],
            'proof': p['proof'],
          };
        } finally {
          secret.fillRange(0, secret.length, 0);
        }
      });
    } on Object {
      await cancel();
      rethrow;
    }
  }

  /// This can be called only by the explicit compare-and-confirm UI action.
  Future<Map<String, dynamic>> confirm() => _withActive((state) async {
    final p = _active(state);
    if (p['state'] != 'comparing') protocolFail('pair_used');
    p['state'] = 'authorizing';
    return {
      'pair_id': p['id'],
      'transcript_hash': p['hash'],
      'confirmed': true,
    };
  });

  /// Genesis authority is released only for the QR-bound, confirmed candidate.
  Future<Map<String, dynamic>> signGenesisCandidate(
    Map<String, dynamic> candidate,
    Future<Signature> Function(List<int>) ownerSign,
  ) => _withActive((state) async {
    final p = _active(state);
    if (p['state'] != 'authorizing') protocolFail('pair_used');
    exact(candidate, ['pair_id', 'transcript_hash', 'body']);
    if (candidate['pair_id'] != p['id'] ||
        candidate['transcript_hash'] != p['hash']) {
      protocolFail('invalid_shape');
    }
    final t = protocolMap(p['transcript']);
    final expected = {
      'v': 1,
      'binding': t['binding'],
      'epoch': 1,
      'previous': '00' * 32,
      'owner_key': t['owner_key'],
      'connector': {
        'id': t['connector_id'],
        'key_id': t['connector_key_id'],
        'sign_key': t['connector_sign'],
        'enc_key': t['connector_enc'],
        'admin': false,
      },
      'devices': [t['device']],
    };
    if (canonicalString(candidate['body']) != canonicalString(expected)) {
      protocolFail('invalid_shape');
    }
    final unsigned = {'body': expected, 'signer': 'owner'};
    final signature = await ownerSign([
      ...domain('device-list'),
      ...canonical(unsigned),
    ]);
    final list = {...unsigned, 'signature': hex(signature.bytes)};
    await verifyDeviceList(list, t['owner_key'] as String);
    return {'pair_id': p['id'], 'transcript_hash': p['hash'], 'list': list};
  });

  /// Chain includes genesis and all predecessors for an add at a later epoch.
  Future<void> acceptResult(
    Map<String, dynamic> list, {
    List<Map<String, dynamic>> chain = const [],
  }) async {
    await expire();
    await store.transaction((state) async {
      final terminal = (state['pairs'] as List? ?? []).where(
        (r) =>
            r['state'] == 'paired' &&
            r['receipt'] != null &&
            canonicalString(r['receipt']) == canonicalString(list),
      );
      if (state['pair'] == null && terminal.length == 1) return;
      // Expiry revokes the bearer, not evidence of a commit already made.
      final pending =
          state['pair'] ??
          (state['pairs'] as List? ?? [])
              .where(
                (r) => r['state'] == 'unknown' && r['reconciliation'] != null,
              )
              .map((r) => r['reconciliation'])
              .lastOrNull;
      if (pending == null) protocolFail('pair_used');
      final p = protocolMap(pending);
      if (p['state'] != 'authorizing') protocolFail('pair_used');
      final t = protocolMap(p['transcript']);
      final b = protocolMap(list['body']);
      final predecessors = p['trustedChain'] == null
          ? chain
          : (p['trustedChain'] as List).map(protocolMap).toList();
      final head = p['trustedHead'];
      if (b['epoch'] != predecessors.length + 1 ||
          (head != null &&
              (b['epoch'] != head['epoch'] + 1 ||
                  b['previous'] != head['hash']))) {
        protocolFail('list_rollback');
      }
      final devices = (b['devices'] as List).where(
        (d) => d['id'] == t['device']['id'],
      );
      if (devices.length != 1 ||
          canonicalString(devices.single) != canonicalString(t['device']) ||
          b['binding'] != t['binding'] ||
          b['owner_key'] != t['owner_key'] ||
          b['connector']['id'] != t['connector_id'] ||
          b['connector']['sign_key'] != t['connector_sign']) {
        protocolFail('untrusted_signer');
      }
      if (b['epoch'] == 1 &&
          ((b['devices'] as List).length != 1 ||
              b['connector']['enc_key'] != t['connector_enc'] ||
              b['connector']['key_id'] != t['connector_key_id'])) {
        protocolFail('invalid_shape');
      }
      for (final predecessor in predecessors) {
        await pinDeviceList(state, predecessor, t['owner_key'] as String);
      }
      await pinDeviceList(state, list, t['owner_key'] as String);
      _terminal(state, p, 'paired', receipt: list);
    });
  }

  /// Call on startup and on the foreground expiry timer before further work.
  Future<void> expire() => store.transaction((state) async {
    final p = state['pair'];
    if (p != null && _liveNow(protocolMap(p)) >= p['qr']['expires']) {
      if (p['state'] == 'authorizing') {
        final row = (state['pairs'] as List).singleWhere(
          (r) => r['id'] == p['id'],
        );
        row['state'] = 'unknown';
        row['hash'] = p['hash'];
        row['reconciliation'] = {
          'id': p['id'],
          'state': 'authorizing',
          'hash': p['hash'],
          'transcript': p['transcript'],
          if (p['trustedChain'] != null) 'trustedChain': p['trustedChain'],
          if (p['trustedHead'] != null) 'trustedHead': p['trustedHead'],
        };
        state.remove('pair');
        trustedAddEvent(
          'reconciliation_unknown',
          binding: store.binding,
          invitationId: p['id'] as String,
        );
      } else {
        _terminal(state, protocolMap(p), 'expired');
      }
    }
  });

  Future<void> cancel() => store.transaction((state) async {
    final p = state['pair'];
    if (p != null) _terminal(state, protocolMap(p), 'cancelled');
  });

  Future<T> _withActive<T>(
    Future<T> Function(Map<String, dynamic>) action,
  ) async {
    await expire();
    return store.transaction(action);
  }

  Map<String, dynamic> _active(Map<String, dynamic> state) {
    if (state['pair'] == null) protocolFail('pair_used');
    final p = protocolMap(state['pair']);
    if (_liveNow(p) >= p['qr']['expires']) protocolFail('pair_expired');
    return p;
  }

  void _terminal(
    Map<String, dynamic> state,
    Map<String, dynamic> p,
    String terminal, {
    Map<String, dynamic>? receipt,
  }) {
    final rows = state['pairs'] as List;
    final row = rows.singleWhere((r) => r['id'] == p['id']);
    row['state'] = terminal;
    if (p['hash'] != null) row['hash'] = p['hash'];
    if (receipt != null) {
      row['receipt'] = receipt;
      row.remove('reconciliation');
      trustedAddEvent(
        'reconciliation_committed',
        binding: store.binding,
        invitationId: p['id'] as String,
      );
    }
    state.remove('pair');
  }
}
