// SPDX-License-Identifier: MIT
import 'protocol.dart';
import 'trusted_add_auto.dart';
import 'trusted_add_auto_adapter.dart';

/// Ticket-relative authentication with the saved bootstrap public key. HPKE
/// base mode and the shared code MAC alone cannot authenticate a refusal.
abstract final class TrustedAddAutoRefusal {
  static Future<void> verify(
    Map<String, dynamic> value, {
    required Map<String, dynamic> ticket,
    required Map<String, dynamic> packet,
    required Map<String, dynamic> request,
    required HpkeRecipient recipient,
  }) async {
    TrustedAddAutoAdapter.checkTicketRefusal(value);
    TrustedAddAuto.checkBody('ticket', ticket);
    TrustedAddAuto.checkPacket(packet, 'request');
    exact(request, ['body', 'signature']);
    requireHex(request['signature'], 64);
    final b = protocolMap(request['body']);
    TrustedAddAuto.checkBody('ticket-request', b);
    final ticketHash = await TrustedAddAuto.hash(ticket);
    final packetHash = await TrustedAddAuto.hash(packet);
    void same(Object? a, Object? b) {
      if (canonicalString(a) != canonicalString(b)) {
        protocolFail('scope_mismatch');
      }
    }

    same(hex(recipient.publicKey), b['device']['enc_key']);
    same(packet['header'], {
      ...TrustedAddAuto.mode,
      'group_id': b['group_id'],
      'origin': b['origin'],
      'ticket_id': b['ticket_id'],
      'request_id': b['request_id'],
    });
    for (final key in [
      'group_id',
      'origin',
      'ticket_id',
      'issued',
      'expires',
    ]) {
      same(b[key], ticket[key]);
    }
    same(b['ticket_hash'], ticketHash);
    same(value['body'], {
      ...TrustedAddAuto.mode,
      'group_id': ticket['group_id'],
      'request_id': b['request_id'],
      'ticket_hash': ticketHash,
      'packet_hash': packetHash,
      'device': b['device'],
      'state': 'refused',
      'reason': 'pair_used',
    });
    final shared = [...await recipient.agree(unhex(ticket['bootstrap_enc']))];
    List<int>? prk, key;
    try {
      if (shared.length != 32 || shared.every((byte) => byte == 0)) {
        protocolFail('invalid_key');
      }
      final salt = await sha256([
        ...TrustedAddAuto.domainBytes('ticket-refusal-salt'),
        ...unhex(ticketHash),
      ]);
      prk = [...await hmacSha256(salt, shared)];
      key = await hkdfExpand(prk, [
        ...TrustedAddAuto.domainBytes('ticket-refusal-key'),
        ...unhex(packetHash),
      ], 32);
      final auth = await hmacSha256(key, [
        ...TrustedAddAuto.domainBytes('ticket-refusal-auth'),
        ...canonical(value['body']),
      ]);
      if (!constantTimeEqual(auth, unhex(value['auth']))) {
        protocolFail('invalid_proof');
      }
    } finally {
      shared.fillRange(0, shared.length, 0);
      prk?.fillRange(0, prk.length, 0);
      key?.fillRange(0, key.length, 0);
    }
  }
}
