// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/e2e/add_code_wire.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/protocol/trusted_add_auto.dart';
import 'package:unboundchat/services/e2e/protocol/trusted_add_auto_adapter.dart';
import 'package:unboundchat/services/e2e/protocol/trusted_add_auto_refusal.dart';

void main() {
  Map<String, dynamic> read(String file) => protocolMap(
    jsonDecode(File('protocol/vectors/$file').readAsStringSync()),
  );
  final v = read('trusted-add-auto-v1-r7.json');
  final a = read('trusted-add-auto-v1-r7-adapter.json');
  final loser = protocolMap(a['loser_refusal']);
  Map<String, dynamic> copy(dynamic value) =>
      protocolMap(jsonDecode(jsonEncode(value)));
  final ticket = protocolMap(v['ticket']);
  final request = protocolMap(loser['request']);
  final packet = protocolMap(loser['entries'][1]['packet']);
  final value = protocolMap(loser['plaintext']['value']);

  test(
    'round 8 refusal reproduces every authentication and HPKE byte',
    () async {
      final recipient = await HpkeRecipient.fromSeed(
        unhex(loser['device_seed']),
      );
      final auth = loser['authentication'];
      final ticketHash = await TrustedAddAuto.hash(ticket);
      final packetHash = await TrustedAddAuto.hash(packet);
      final shared = await recipient.agree(unhex(ticket['bootstrap_enc']));
      expect(hex(shared), auth['shared']);
      final salt = await sha256([
        ...TrustedAddAuto.domainBytes('ticket-refusal-salt'),
        ...unhex(ticketHash),
      ]);
      expect(hex(salt), auth['salt']);
      final info = [
        ...TrustedAddAuto.domainBytes('ticket-refusal-key'),
        ...unhex(packetHash),
      ];
      expect(hex(info), auth['info']);
      final key = await hkdfExpand(await hmacSha256(salt, shared), info, 32);
      expect(hex(key), auth['key']);
      final input = [
        ...TrustedAddAuto.domainBytes('ticket-refusal-auth'),
        ...canonical(value['body']),
      ];
      expect(hex(input), auth['input']);
      expect(hex(await hmacSha256(key, input)), value['auth']);
      final ctx = TrustedAddAuto.ticketHpkeContext(
        'result',
        ticketHash,
        protocolMap(packet['header']),
      );
      expect(hex(ctx['info']!), auth['hpke_info']);
      expect(hex(ctx['aad']!), auth['hpke_aad']);
      final ephemeral = await HpkeRecipient.fromSeed(
        unhex(loser['result_ephemeral']),
      );
      final hpke = await hpkeContext(
        ephemeral,
        recipient.publicKey,
        ephemeral.publicKey,
        recipient.publicKey,
        ctx['info']!,
      );
      final sealed = {
        'header': packet['header'],
        'enc': hex(ephemeral.publicKey),
        'ciphertext': hex(
          await aesSeal(
            hpke.key,
            hpke.nonce,
            ctx['aad']!,
            padAddCode(value, 32768),
          ),
        ),
      };
      final store = {...protocolMap(loser['store']['value']), 'packet': sealed};
      expect(hex(canonical(store)), loser['store']['canonical']);
      expect(await TrustedAddAuto.hash(store), loser['store']['hash']);
      TrustedAddAutoAdapter.checkFrame(store);
      final opened = unpadAddCode(
        await hpkeOpen(
          recipient,
          unhex(sealed['enc']),
          ctx['info']!,
          ctx['aad']!,
          unhex(sealed['ciphertext']),
        ),
        32768,
      );
      expect(hex(canonical(opened)), loser['plaintext']['canonical']);
      expect(await TrustedAddAuto.hash(opened), loser['plaintext']['hash']);
      await TrustedAddAutoRefusal.verify(
        opened,
        ticket: ticket,
        packet: packet,
        request: request,
        recipient: recipient,
      );
    },
  );

  test('refusal plaintext is a closed nonadmin adapter body', () {
    TrustedAddAutoAdapter.checkTicketRefusal(value);
    for (final mutate in <void Function(Map<String, dynamic>)>[
      (v) => v['extra'] = false,
      (v) => v.remove('auth'),
      (v) => v['body']['winner'] = request['body']['device'],
      (v) => v['body']['device']['admin'] = true,
      (v) => v['body']['state'] = 'committed',
      (v) => v['body']['reason'] = 'user_cancelled',
    ]) {
      final bad = copy(value);
      mutate(bad);
      expect(
        () => TrustedAddAutoAdapter.checkTicketRefusal(bad),
        throwsFormatException,
      );
    }
  });

  test(
    'refusal binds exact saved ticket request packet Device and recipient',
    () async {
      final recipient = await HpkeRecipient.fromSeed(
        unhex(loser['device_seed']),
      );
      for (final field in [
        'group_id',
        'request_id',
        'ticket_hash',
        'packet_hash',
        'device',
        'auth',
      ]) {
        final bad = copy(value);
        if (field == 'auth') {
          bad['auth'] = '00' * 32;
        } else if (field == 'device') {
          bad['body'][field] = v['device'];
        } else {
          bad['body'][field] = 'aa' * (field.endsWith('_id') ? 16 : 32);
        }
        await expectLater(
          TrustedAddAutoRefusal.verify(
            bad,
            ticket: ticket,
            packet: packet,
            request: request,
            recipient: recipient,
          ),
          throwsFormatException,
        );
      }
      for (final changed in [
        'ticket',
        'request',
        'packet',
        'recipient',
        'zeroDh',
      ]) {
        final t = copy(ticket), p = copy(packet), r = copy(request);
        var who = recipient;
        if (changed == 'ticket') t['bootstrap_enc'] = 'aa' * 32;
        if (changed == 'request') r['body']['request_id'] = 'aa' * 16;
        if (changed == 'packet') p['ciphertext'] = '00' * 4112;
        if (changed == 'recipient') {
          who = await HpkeRecipient.fromSeed(unhex('aa' * 32));
        }
        if (changed == 'zeroDh') {
          who = HpkeRecipient(
            publicKey: recipient.publicKey,
            agree: (_) async => List.filled(32, 0),
          );
        }
        await expectLater(
          TrustedAddAutoRefusal.verify(
            value,
            ticket: t,
            packet: p,
            request: r,
            recipient: who,
          ),
          throwsFormatException,
          reason: changed,
        );
      }
    },
  );

  test('four round 8 operations retain RPC direction and strict bounds', () {
    for (final item in a['frames']) {
      final f = protocolMap(item['value']);
      if (![
        'add_auto_ticket_fence',
        'add_auto_ticket_fenced',
        'add_auto_ticket_refusal',
        'add_auto_ticket_refusal_stored',
      ].contains(f['type'])) {
        continue;
      }
      final outgoing = TrustedAddAutoAdapter.connectorRequests.contains(
        f['type'],
      );
      final rpc = {
        'type': outgoing ? 'add_auto_rpc' : 'add_auto_rpc_result',
        'request_id': '11' * 16,
        outgoing ? 'frame' : 'response': f,
      };
      TrustedAddAutoAdapter.checkFrame(rpc);
      expect(
        () => TrustedAddAutoAdapter.checkFrame({
          'type': outgoing ? 'add_auto_rpc_result' : 'add_auto_rpc',
          'request_id': '11' * 16,
          outgoing ? 'response' : 'frame': f,
        }),
        throwsFormatException,
      );
      for (final type in ['x${f['type']}', '${f['type']}_x']) {
        expect(
          () => TrustedAddAutoAdapter.checkFrame({...f, 'type': type}),
          throwsFormatException,
        );
      }
      if (f['type'] == 'add_auto_ticket_fenced') {
        for (final n in [-1, 31]) {
          expect(
            () => TrustedAddAutoAdapter.checkFrame({...f, 'through': n}),
            throwsFormatException,
          );
        }
      }
      if (f['type'] == 'add_auto_ticket_refusal') {
        final bad = copy(f);
        bad['packet']['header']['group_id'] = 'aa' * 16;
        expect(
          () => TrustedAddAutoAdapter.checkFrame(bad),
          throwsFormatException,
        );
      }
    }
  });
}
