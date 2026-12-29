// SPDX-License-Identifier: MIT
import 'protocol.dart';
import 'trusted_add_auto.dart';

/// Round-11 public, exact-packet evidence; no enrollment or private-key rights.
abstract final class TrustedAddAutoPacketTerminal {
  static void _same(Object? a, Object? b) {
    if (canonicalString(a) != canonicalString(b)) {
      protocolFail('scope_mismatch');
    }
  }

  static const _scope = [
    'extension',
    'revision',
    'confirmation',
    'capability',
    'group_id',
    'origin',
    'ticket_id',
    'ticket_hash',
    'issued',
    'expires',
  ];

  static Map<String, dynamic> _scopeOf(Map<String, dynamic> body) => {
    for (final key in _scope) key: body[key],
  };

  static void check(Map<String, dynamic> value) {
    exact(value, ['type', 'authority', 'body', 'signature']);
    _same(value['type'], 'add_auto_packet_terminal');
    final a = protocolMap(value['authority']);
    exact(a, ['body', 'verification_key', 'signature']);
    final ab = protocolMap(a['body']), b = protocolMap(value['body']);
    exact(ab, [..._scope, 'delegate_sign']);
    exact(b, [
      ..._scope,
      'header',
      'packet_hash',
      'disposition',
      'state',
      'reason',
    ]);
    requireHex(a['verification_key'], 32);
    requireHex(a['signature'], 64);
    requireHex(ab['delegate_sign'], 32);
    requireHex(value['signature'], 64);
    requireHex(b['packet_hash'], 32);
    requireHex(b['ticket_hash'], 32);
    TrustedAddAuto.lifetime(b, b['issued']);
    TrustedAddAuto.checkBody('hpke-header', protocolMap(b['header']));
    _same(_scopeOf(b), _scopeOf(ab));
    for (final key in [
      'extension',
      'revision',
      'confirmation',
      'capability',
      'group_id',
      'origin',
      'ticket_id',
    ]) {
      _same(b[key], b['header'][key]);
    }
    _same(b['disposition'], 'packet_noncommitted');
    if (!(b['state'] == 'cancelled' && b['reason'] == 'user_cancelled' ||
        b['state'] == 'expired' && b['reason'] == 'pair_expired')) {
      protocolFail('invalid_shape');
    }
    if (canonical(value).length > 4096) protocolFail('limit_exceeded');
  }

  static Future<void> verify(
    Map<String, dynamic> value,
    Map<String, dynamic> anchor,
  ) async {
    check(value);
    exact(anchor, [
      'packet',
      'packet_hash',
      'ticket_hash',
      'issued',
      'expires',
    ]);
    final a = protocolMap(value['authority']), ab = protocolMap(a['body']);
    final b = protocolMap(value['body']),
        packet = protocolMap(anchor['packet']);
    TrustedAddAuto.checkPacket(packet, 'request');
    _same(b['packet_hash'], await TrustedAddAuto.hash(packet));
    _same(b['header'], packet['header']);
    for (final key in ['packet_hash', 'ticket_hash', 'issued', 'expires']) {
      _same(b[key], anchor[key]);
    }
    final commitment = await sha256([
      ...TrustedAddAuto.domainBytes('terminal-ticket-id'),
      ...canonical({
        ...TrustedAddAuto.mode,
        'group_id': b['group_id'],
        'origin': b['origin'],
        'verification_key': a['verification_key'],
      }),
    ]);
    _same(b['ticket_id'], hex(commitment.sublist(0, 16)));
    if (!await verifySignature(a['verification_key'], [
          ...TrustedAddAuto.domainBytes('packet-authority'),
          ...canonical(ab),
        ], a['signature']) ||
        !await verifySignature(ab['delegate_sign'], [
          ...TrustedAddAuto.domainBytes('packet-terminal'),
          ...canonical(b),
        ], value['signature'])) {
      protocolFail('invalid_signature');
    }
  }
}
