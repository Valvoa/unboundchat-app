// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'package:cryptography/cryptography.dart';

import 'package:unboundchat/services/e2e/add_code_refresh.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/protocol/trusted_add_auto.dart';
import 'package:unboundchat/services/e2e/protocol/trusted_add_code.dart';

/// Simulated connector publication; the production app verifies every signature,
/// route hash, record seal and Stored/Ready boundary before exposing a new code.
final class ReaddPublication {
  ReaddPublication(this.template, this.connectorSeed, this.store);
  final Map<String, dynamic> template;
  final List<int> connectorSeed;
  final SecureProtocolStore store;
  late Map<String, dynamic> ready;
  Map<String, dynamic> copy(dynamic x) =>
      protocolMap(jsonDecode(jsonEncode(x)));

  Future<Map<String, dynamic>> offer(Map<String, dynamic> creation) async {
    final request = protocolMap(creation['request']);
    final r = protocolMap(request['body']);
    final current = await store.readSnapshot();
    final connector = current['list']['body']['connector'];
    final result = copy(template);
    result['request'] = request;
    result['r6_request'] = creation['r6_request'];
    final tickets = <Map<String, dynamic>>[];
    final offers = <Map<String, dynamic>>[];
    for (final revision in [7, 6]) {
      final ticket = copy(result[revision == 7 ? 'ticket' : 'r6_ticket']);
      final record = revision == 7 ? r : protocolMap(r['r6_record']);
      ticket.addAll({
        for (final key in ['origin', 'locator', 'record_id', 'record_salt'])
          key: record[key],
        'issued': r['issued'],
        'expires': r['expires'],
        'ticket_id': hex(randomBytes(16)),
        'ticket_key': hex(randomBytes(32)),
      });
      if (revision == 7) ticket['group_id'] = r['group_id'];
      final old = copy(result[revision == 7 ? 'offer' : 'r6_offer']);
      final inviteBody = copy(old['body']['invitation']['body']);
      inviteBody.addAll({
        'epoch': r['predecessor_epoch'],
        'list_hash': r['predecessor_hash'],
      });
      inviteBody['qr'].addAll({
        'issued': r['issued'],
        'expires': r['expires'],
        'pair_id': hex(randomBytes(16)),
        'secret': hex(randomBytes(32)),
        'connector_key_id': connector['key_id'],
        'connector_enc': connector['enc_key'],
      });
      final invitation = {
        'body': inviteBody,
        'signature': hex(
          (await storeSignature([
            ...protocolText('UnboundChat/trusted_add_v1/invitation\x00'),
            ...canonical(inviteBody),
          ])).bytes,
        ),
      };
      final body = copy(old['body'])
        ..addAll({
          for (final key in ['origin', 'locator', 'record_id', 'record_salt'])
            key: record[key],
          'invitation': invitation,
          'ticket_hash': await TrustedAddAuto.hash(ticket),
          'offer_action_id': revision == 7 ? r['action_id'] : r['r6_action_id'],
        });
      if (revision == 7) {
        body.addAll({
          'group_id': r['group_id'],
          'issued': r['issued'],
          'expires': r['expires'],
          'request_hash': await TrustedAddAuto.hash(request),
        });
      }
      final offer = {
        'body': body,
        'signature': hex(
          (await storeSignature(
            revision == 7
                ? TrustedAddAuto.signaturePayload('offer', body)
                : TrustedAddCode.signaturePayload('offer', body),
          )).bytes,
        ),
      };
      tickets.add(ticket);
      offers.add(offer);
    }
    result.addAll({
      'ticket': tickets[0],
      'r6_ticket': tickets[1],
      'offer': offers[0],
      'r6_offer': offers[1],
    });
    Map<String, dynamic> header(Map<String, dynamic> t) => copy(t)
      ..remove('ticket_id')
      ..remove('ticket_key')
      ..remove('bootstrap_enc');
    result['route_hash'] = await TrustedAddAuto.hash({
      ...TrustedAddAuto.mode,
      'group_id': r['group_id'],
      'binding': r['binding'],
      'issued': r['issued'],
      'expires': r['expires'],
      'request_hash': await TrustedAddAuto.hash(request),
      'requester': (current['list']['body']['devices'] as List).singleWhere(
        (d) => d['id'] == r['requester'],
      ),
      'predecessor_epoch': r['predecessor_epoch'],
      'predecessor_hash': r['predecessor_hash'],
      'survivors': current['list']['body']['devices'],
      'r6': {
        'revision': 6,
        'ticket_id': tickets[1]['ticket_id'],
        'pair_id': offers[1]['body']['invitation']['body']['qr']['pair_id'],
        'header': header(tickets[1]),
      },
      'r7': {
        'revision': 7,
        'ticket_id': tickets[0]['ticket_id'],
        'pair_id': offers[0]['body']['invitation']['body']['qr']['pair_id'],
        'header': header(tickets[0]),
      },
    });
    ready = await TrustedAddAuto.signMessage('group-ready', {
      ...TrustedAddAuto.mode,
      'group_id': r['group_id'],
      'binding': r['binding'],
      'issued': r['issued'],
      'expires': r['expires'],
      'published': true,
      'request_hash': await TrustedAddAuto.hash(request),
      'r7_offer_hash': await TrustedAddAuto.hash(offers[0]),
      'r6_offer_hash': await TrustedAddAuto.hash(offers[1]),
    }, connectorSeed);
    return result;
  }

  Future<Map<String, dynamic>> stored(Map<String, dynamic> put) async {
    await store.transaction(
      (s) async => s['addAuto']['notices'] = {
        'group_ready': {'body': ready},
      },
    );
    AddCodeDelivery.delivered(
      store.binding,
      put['group_id'],
      hex(randomBytes(16)),
    );
    return {
      'type': 'add_auto_group_stored',
      'group_id': put['group_id'],
      'route_hash': put['route_hash'],
      'r6_record_hash': await TrustedAddAuto.hash(put['r6_record']),
      'r7_record_hash': await TrustedAddAuto.hash(put['r7_record']),
    };
  }

  Future<Signature> storeSignature(List<int> bytes) async {
    final key = await Ed25519().newKeyPairFromSeed(connectorSeed);
    try {
      return await Ed25519().sign(bytes, keyPair: key);
    } finally {
      key.destroy();
    }
  }
}
