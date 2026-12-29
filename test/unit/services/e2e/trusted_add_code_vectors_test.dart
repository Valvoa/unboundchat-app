// SPDX-License-Identifier: MIT
// Synthetic public fixtures are shared with the dependency-free TS reference.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/protocol/trusted_add_code.dart';

void main() {
  final v = protocolMap(
    jsonDecode(
      File('protocol/vectors/trusted-add-code-v1.json').readAsStringSync(),
    ),
  );
  final code = v['code']['canonical'] as String;
  final offer = protocolMap(v['offer']);
  final transcript = protocolMap(v['transcript']);
  final comparison = protocolMap(v['comparison']);
  final connector =
      offer['body']['invitation']['body']['qr']['connector_sign'] as String;

  test(
    '2/13/1 generation, canonical normalization, checksum and CSPRNG syntax',
    () async {
      expect(
        await TrustedAddCode.fromEntropy(unhex(v['code']['entropy'])),
        code,
      );
      expect(await TrustedAddCode.parse(v['code']['normalized_input']), {
        for (final k in ['canonical', 'locator', 'secret', 'display'])
          k: v['code'][k],
      });
      expect(
        (await TrustedAddCode.parse(
          await TrustedAddCode.generate(),
        ))['canonical']!.length,
        16,
      );
    },
  );
  for (final c in v['codes']) {
    test('symbol boundary code ${c['entropy']}', () async {
      expect(
        await TrustedAddCode.fromEntropy(unhex(c['entropy'])),
        c['canonical'],
      );
      expect(
        (await TrustedAddCode.parse(
          (c['display'] as String).toLowerCase(),
        ))['secret'],
        c['secret'],
      );
    });
  }
  for (final r in v['records']) {
    test('independent salt/KDF and record ${r['id']}', () async {
      expect(
        hex(await TrustedAddCode.deriveKey(code, protocolMap(r['context']))),
        r['key'],
      );
      expect(
        await TrustedAddCode.sealRecord(
          code,
          protocolMap(r['ticket']),
          nonce: unhex(r['record']['nonce']),
        ),
        r['record'],
      );
      expect(
        await TrustedAddCode.openRecord(
          code,
          protocolMap(r['record']),
          r['ticket']['origin'],
          v['now'],
        ),
        r['ticket'],
      );
    });
  }
  test(
    'HKDF exact context, extract salt, derived key and record AAD',
    () async {
      final context = protocolMap(v['kdf']['context']);
      expect(
        hex(await TrustedAddCode.kdfContext(code, context)),
        v['kdf']['canonical'],
      );
      expect(
        hex(
          await sha256([
            ...TrustedAddCode.domainBytes('code-salt'),
            ...canonical(context),
          ]),
        ),
        v['kdf']['salt'],
      );
      expect(
        hex(await TrustedAddCode.deriveKey(code, context)),
        v['kdf']['key'],
      );
      expect(
        hex(TrustedAddCode.recordAad(protocolMap(v['record']['header']))),
        v['kdf']['aad'],
      );
    },
  );
  test('record encryption and decryption agree byte for byte', () async {
    expect(
      await TrustedAddCode.sealRecord(
        code,
        protocolMap(v['ticket']),
        nonce: unhex(v['record']['nonce']),
      ),
      v['record'],
    );
    for (final now in [v['now'], (v['ticket']['issued'] as int) - 60000]) {
      expect(
        await TrustedAddCode.openRecord(
          code,
          protocolMap(v['record']),
          v['ticket']['origin'],
          now,
        ),
        v['ticket'],
      );
    }
  });
  test(
    'complete commitment, transcript, role proofs and twelve-digit SAS',
    () async {
      expect(
        await TrustedAddCode.createCommitment(
          protocolMap(v['offer_base']),
          v['connector_nonce'],
        ),
        offer['body']['sas_commitment'],
      );
      await TrustedAddCode.verifyCommitment(offer, v['connector_nonce']);
      expect(
        await TrustedAddCode.transcript(
          offer,
          protocolMap(v['device']),
          v['device_nonce'],
          v['connector_nonce'],
        ),
        transcript,
      );
      await TrustedAddCode.verifyTranscript(
        offer,
        transcript,
        protocolMap(v['device']),
        v['device_nonce'],
        v['now'],
      );
      expect(
        await TrustedAddCode.pairValues(
          transcript,
          offer['body']['invitation']['body']['qr']['secret'],
        ),
        v['values'],
      );
    },
  );
  for (final s in v['signatures']) {
    test('canonical signature ${s['id']}', () async {
      final message = protocolMap(s['message']),
          body = protocolMap(s['message']['body']);
      expect(hex(canonical(body)), s['canonical']);
      expect(
        hex(
          TrustedAddCode.signaturePayload(s['kind'], body, proof: s['proof']),
        ),
        s['payload'],
      );
      expect(await TrustedAddCode.hash(message), s['hash']);
      await TrustedAddCode.verifyMessage(
        s['kind'],
        message,
        s['public_key'],
        proof: s['proof'],
      );
      final signer = v['seeds'][s['signer']];
      expect(
        await TrustedAddCode.signMessage(
          s['kind'],
          body,
          unhex(signer),
          proof: s['proof'],
        ),
        message,
      );
      await expectLater(
        TrustedAddCode.verifyMessage(
          s['kind'],
          {...message, 'signature': '00' * 64},
          s['public_key'],
          proof: s['proof'],
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'code',
            'invalid_signature',
          ),
        ),
      );
    });
  }
  test(
    'ticket MACs, B-first confirmation, owner approval and terminal retries',
    () async {
      final request = (v['signatures'] as List).firstWhere(
        (s) => s['kind'] == 'ticket-redeem-signature',
      )['message']['body'];
      expect(
        await TrustedAddCode.ticketRequestProof(
          v['ticket']['ticket_key'],
          protocolMap(request),
        ),
        v['ticket_proof'],
      );
      expect(
        await TrustedAddCode.ticketResultMac(
          v['ticket']['ticket_key'],
          protocolMap(v['ticket_result_body']),
        ),
        v['ticket_result_mac'],
      );
      await verifyDeviceList(
        protocolMap(v['successor']),
        offer['body']['invitation']['body']['owner_key'],
        protocolMap(v['predecessor']),
      );
      await TrustedAddCode.verifyComparison(
        comparison,
        offer,
        transcript,
        v['now'],
      );
      await TrustedAddCode.verifyApproval(
        protocolMap(v['approval']),
        comparison,
        offer,
        transcript,
        v['now'],
      );
      for (var retry = 0; retry < 2; retry++) {
        await TrustedAddCode.verifyTerminalReceipt(
          protocolMap(v['terminal']),
          protocolMap(v['plan']),
          connector,
        );
      }
    },
  );
  for (final h in v['hpke']) {
    test('HPKE context and padded canonical bytes ${h['id']}', () async {
      final c = h['request'] != null
          ? await TrustedAddCode.survivorHpkeContext(protocolMap(h['request']))
          : TrustedAddCode.ticketHpkeContext(
              h['direction'],
              h['ticket_hash'],
              protocolMap(h['header']),
            );
      expect(hex(c['info']!), h['info']);
      expect(hex(c['aad']!), h['aad']);
      final plain = await hpkeOpen(
        await HpkeRecipient.fromSeed(unhex(h['recipient_seed'])),
        unhex(h['enc']),
        c['info']!,
        c['aad']!,
        unhex(h['ciphertext']),
      );
      final payload = canonical(h['plaintext']);
      final expected = Uint8List(h['bucket'])
        ..setAll(0, u32(payload.length))
        ..setAll(4, payload);
      expect(plain, expected);
      expect(
        parseCanonical(plain.sublist(4, 4 + payload.length)),
        h['plaintext'],
      );
    });
  }
  Future<void> negative(Map<String, dynamic> n) async {
    switch (n['operation']) {
      case 'parse':
        await TrustedAddCode.parse(n['input']);
      case 'record':
        await TrustedAddCode.openRecord(
          code,
          protocolMap(n['record'] ?? v['record']),
          v['ticket']['origin'],
          n['now'] ?? v['now'],
        );
      case 'commitment':
        await TrustedAddCode.verifyCommitment(offer, n['nonce']);
      case 'comparison':
        await TrustedAddCode.verifyComparison(
          protocolMap(n['message']),
          offer,
          transcript,
          v['now'],
        );
      case 'approval':
        await TrustedAddCode.verifyApproval(
          protocolMap(n['message']),
          comparison,
          offer,
          transcript,
          v['now'],
        );
      case 'terminal':
        await TrustedAddCode.verifyTerminalReceipt(
          protocolMap(n['message']),
          protocolMap(v['plan']),
          connector,
        );
      default:
        throw StateError('unknown_vector_operation');
    }
  }

  for (final n in v['negative']) {
    test('shared negative ${n['id']}', () async {
      if (n['source_plan'] != null) {
        await TrustedAddCode.verifyTerminalReceipt(
          protocolMap(n['message']),
          protocolMap(n['source_plan']),
          connector,
        );
      }
      await expectLater(
        negative(protocolMap(n)),
        n['error'] == null
            ? throwsA(isA<SecretBoxAuthenticationError>())
            : throwsA(
                isA<FormatException>().having(
                  (e) => e.message,
                  'code',
                  n['error'],
                ),
              ),
      );
    });
  }
}
