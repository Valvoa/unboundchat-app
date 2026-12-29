// SPDX-License-Identifier: MIT
import 'protocol.dart';
import 'trusted_add_auto.dart';
import 'trusted_add_auto_adapter.dart';
import 'trusted_add_auto_packet_terminal.dart';

/// Public evidence stays verifiable after bearer and private-key erasure.
abstract final class TrustedAddAutoTerminal {
  static void _same(Object? a, Object? b) {
    if (canonicalString(a) != canonicalString(b)) {
      protocolFail('scope_mismatch');
    }
  }

  static Future<Map<String, dynamic>> anchor(
    Map<String, dynamic> ticket,
    Map<String, dynamic> packet,
  ) async {
    TrustedAddAuto.checkBody('ticket', ticket);
    TrustedAddAuto.checkPacket(packet, 'request');
    for (final key in ['group_id', 'origin', 'ticket_id']) {
      _same(ticket[key], packet['header'][key]);
    }
    return {
      'packet': packet,
      'packet_hash': await TrustedAddAuto.hash(packet),
      'ticket_hash': await TrustedAddAuto.hash(ticket),
      'issued': ticket['issued'],
      'expires': ticket['expires'],
    };
  }

  static Future<void> verifyNotice(Map<String, dynamic> notice) async {
    TrustedAddAutoAdapter.checkTerminalNotice(notice);
    final b = protocolMap(notice['body']);
    final commitment = await sha256([
      ...TrustedAddAuto.domainBytes('terminal-ticket-id'),
      ...canonical({
        ...TrustedAddAuto.mode,
        'group_id': b['group_id'],
        'origin': b['origin'],
        'verification_key': notice['verification_key'],
      }),
    ]);
    _same(b['ticket_id'], hex(commitment.sublist(0, 16)));
    if (!await verifySignature(notice['verification_key'], [
      ...TrustedAddAuto.domainBytes('group-terminal'),
      ...canonical(b),
    ], notice['signature'])) {
      protocolFail('invalid_signature');
    }
  }

  static Future<Map<String, dynamic>> verify(
    Map<String, dynamic> result,
    Map<String, dynamic> anchor,
  ) async {
    if (result['type'] == 'add_auto_packet_terminal') {
      await TrustedAddAutoPacketTerminal.verify(result, anchor);
      return result;
    }
    TrustedAddAutoAdapter.checkTerminalResult(result);
    exact(anchor, [
      'packet',
      'packet_hash',
      'ticket_hash',
      'issued',
      'expires',
    ]);
    final packet = protocolMap(anchor['packet']);
    TrustedAddAuto.checkPacket(packet, 'request');
    requireHex(anchor['packet_hash'], 32);
    requireHex(anchor['ticket_hash'], 32);
    TrustedAddAuto.lifetime(anchor, anchor['issued']);
    _same(anchor['packet_hash'], await TrustedAddAuto.hash(packet));
    _same(result['packet_hash'], anchor['packet_hash']);
    _same(result['header'], packet['header']);
    final notice = protocolMap(result['notice']),
        b = protocolMap(notice['body']);
    for (final key in ['ticket_hash', 'issued', 'expires']) {
      _same(b[key], anchor[key]);
    }
    await verifyNotice(notice);
    return notice;
  }
}
