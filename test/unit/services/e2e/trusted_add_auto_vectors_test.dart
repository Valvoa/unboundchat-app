// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/protocol/trusted_add_auto.dart';
import 'package:unboundchat/services/e2e/protocol/trusted_add_code.dart';

void main() {
  final v = protocolMap(
    jsonDecode(
      File('protocol/vectors/trusted-add-auto-v1-r7.json').readAsStringSync(),
    ),
  );
  Map<String, dynamic> m(String key) => protocolMap(v[key]);
  final code = v['code'] as String;

  for (final o in v['objects']) {
    test('r7 exact object ${o['kind']}', () async {
      TrustedAddAuto.checkBody(o['kind'], protocolMap(o['body']));
      expect(hex(canonical(o['body'])), o['canonical']);
      expect(await TrustedAddAuto.hash(o['body']), o['hash']);
      expect(
        () => TrustedAddAuto.checkBody(o['kind'], {
          ...protocolMap(o['body']),
          'extra': true,
        }),
        throwsFormatException,
      );
    });
  }
  for (final o in v['encoded_objects']) {
    test('r7 exact composite ${o['id']}', () async {
      expect(hex(canonical(o['value'])), o['canonical']);
      expect(await TrustedAddAuto.hash(o['value']), o['hash']);
    });
  }
  for (final s in v['signatures']) {
    test('r7 exact signature ${s['id']}', () async {
      final body = protocolMap(s['message']['body']);
      expect(hex(canonical(body)), s['canonical']);
      expect(
        hex(
          TrustedAddAuto.signaturePayload(s['kind'], body, proof: s['proof']),
        ),
        s['payload'],
      );
      expect(await TrustedAddAuto.hash(s['message']), s['hash']);
      expect(
        await TrustedAddAuto.signMessage(
          s['kind'],
          body,
          unhex(v['seeds'][s['signer']]),
          proof: s['proof'],
        ),
        s['message'],
      );
      await TrustedAddAuto.verifyMessage(
        s['kind'],
        protocolMap(s['message']),
        s['public_key'],
        proof: s['proof'],
      );
      await expectLater(
        TrustedAddAuto.verifyMessage(
          s['kind'],
          {...protocolMap(s['message']), 'signature': '00' * 64},
          s['public_key'],
          proof: s['proof'],
        ),
        throwsFormatException,
      );
    });
  }
  test('r7 raw commitment, transcript, KDF and role MAC inputs', () async {
    final inputs = protocolMap(v['inputs']);
    expect(
      hex([
        ...TrustedAddAuto.domainBytes('commitment'),
        ...canonical({
          'offer': v['offer_base'],
          'connector_nonce': v['connector_nonce'],
        }),
      ]),
      inputs['commitment'],
    );
    expect(hex(canonical(v['transcript'])), inputs['transcript_hash']);
    for (final role in ['device', 'connector']) {
      expect(
        hex([
          ...TrustedAddAuto.domainBytes('pair-$role'),
          ...unhex(v['values']['transcript_hash']),
        ]),
        inputs['${role}_proof'],
      );
    }
    expect(
      hex([
        ...TrustedAddAuto.domainBytes('ticket-redeem'),
        ...canonical(v['ticket_request']['body']),
      ]),
      inputs['ticket_proof'],
    );
    expect(
      hex([
        ...TrustedAddAuto.domainBytes('ticket-result-mac'),
        ...canonical(v['ticket_result']['body']),
      ]),
      inputs['ticket_result_mac'],
    );
    final saltInput = [
      ...TrustedAddAuto.domainBytes('code-salt'),
      ...canonical(v['kdf']['context']),
    ];
    expect(hex(saltInput), inputs['code_salt']);
    expect(hex(await sha256(saltInput)), v['kdf']['salt']);
    expect(
      hex(protocolText((await TrustedAddCode.parse(code))['secret']!)),
      inputs['code_extract_ikm'],
    );
    expect(
      hex(TrustedAddAuto.domainBytes('code-key')),
      inputs['code_expand_info'],
    );
    expect(
      hex(
        canonical(
          TrustedAddAuto.kdfContext(protocolMap(v['record']['header'])),
        ),
      ),
      v['kdf']['canonical'],
    );
    expect(hex(canonical(v['record']['header'])), v['kdf']['aad']);
  });
  test(
    'r7 KDF and record reproduce bytes; both modes reject the other record',
    () async {
      expect(
        hex(
          await TrustedAddAuto.deriveKey(
            code,
            protocolMap(v['kdf']['context']),
          ),
        ),
        v['kdf']['key'],
      );
      expect(
        await TrustedAddAuto.sealRecord(
          code,
          m('ticket'),
          nonce: unhex(v['record']['nonce']),
        ),
        v['record'],
      );
      expect(
        await TrustedAddAuto.openRecord(
          code,
          m('record'),
          v['ticket']['origin'],
          v['now'],
        ),
        v['ticket'],
      );
      await expectLater(
        TrustedAddAuto.openRecord(
          code,
          protocolMap(v['sibling']['record']),
          v['ticket']['origin'],
          v['now'],
        ),
        throwsFormatException,
      );
      await expectLater(
        TrustedAddCode.openRecord(
          code,
          m('record'),
          v['ticket']['origin'],
          v['now'],
        ),
        throwsFormatException,
      );
      expect(
        await TrustedAddCode.openRecord(
          code,
          protocolMap(v['sibling']['record']),
          v['ticket']['origin'],
          v['now'],
        ),
        v['sibling']['ticket'],
      );
    },
  );
  test(
    'r7 commitment, flat transcript and role MACs reproduce bytes without SAS',
    () async {
      expect(
        await TrustedAddAuto.commitment(m('offer_base'), v['connector_nonce']),
        v['commitment'],
      );
      expect(
        await TrustedAddAuto.transcript(
          m('offer'),
          m('device'),
          v['device_nonce'],
          v['connector_nonce'],
        ),
        v['transcript'],
      );
      expect(
        await TrustedAddAuto.pairValues(
          m('transcript'),
          v['offer']['body']['invitation']['body']['qr']['secret'],
        ),
        v['values'],
      );
      expect(
        await TrustedAddAuto.ticketProof(
          v['ticket']['ticket_key'],
          protocolMap(v['ticket_request']['body']),
        ),
        v['ticket_proof'],
      );
      expect(
        await TrustedAddAuto.ticketResultMac(
          v['ticket']['ticket_key'],
          protocolMap(v['ticket_result']['body']),
        ),
        v['ticket_result']['mac'],
      );
    },
  );
  for (final h in v['hpke']) {
    test('r7 exact HPKE context and ciphertext ${h['id']}', () async {
      final ctx = h['request'] != null
          ? await TrustedAddAuto.evidenceHpkeContext(protocolMap(h['request']))
          : TrustedAddAuto.ticketHpkeContext(
              h['direction'],
              h['ticket_hash'],
              protocolMap(h['header']),
            );
      expect(hex(ctx['info']!), h['info']);
      expect(hex(ctx['aad']!), h['aad']);
      final payload = canonical(h['plaintext']);
      final padded = Uint8List(h['bucket'])
        ..setAll(0, u32(payload.length))
        ..setAll(4, payload);
      final recipient = await HpkeRecipient.fromSeed(
        unhex(h['recipient_seed']),
      );
      final ephemeral = await HpkeRecipient.fromSeed(unhex(h['ephemeral']));
      final context = await hpkeContext(
        ephemeral,
        recipient.publicKey,
        ephemeral.publicKey,
        recipient.publicKey,
        ctx['info']!,
      );
      final enc = h['packet']?['enc'] ?? h['enc'];
      final ct = h['packet']?['ciphertext'] ?? h['ciphertext'];
      expect(hex(ephemeral.publicKey), enc);
      expect(
        hex(await aesSeal(context.key, context.nonce, ctx['aad']!, padded)),
        ct,
      );
      expect(
        await hpkeOpen(
          recipient,
          unhex(enc),
          ctx['info']!,
          ctx['aad']!,
          unhex(ct),
        ),
        padded,
      );
      if (h['packet'] != null) {
        TrustedAddAuto.checkPacket(protocolMap(h['packet']), h['direction']);
      }
      if (h['id'] == 'evidence') {
        expect(payload.length + 4, 11797);
        expect(TrustedAddAuto.evidenceBucket(h['plaintext']), 16384);
        expect(unhex(ct).length, 16400);
      }
    });
  }
}
