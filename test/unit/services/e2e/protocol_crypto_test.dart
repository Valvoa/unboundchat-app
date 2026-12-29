// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';

void main() {
  final f = protocolMap(
    jsonDecode(File('test/fixtures/protocol/e2e-v1.json').readAsStringSync()),
  );
  test(
    'RFC base mode: all intermediate values, 257 records and exports',
    () async {
      final all =
          jsonDecode(
                File(
                  'test/fixtures/protocol/rfc9180-0020-0001-0002.json',
                ).readAsStringSync(),
              )
              as List;
      final v = all.singleWhere((v) => v['mode'] == 0);
      final c = await hpkeContext(
        await HpkeRecipient.fromSeed(unhex(v['skEm'])),
        unhex(v['pkRm']),
        unhex(v['enc']),
        unhex(v['pkRm']),
        unhex(v['info']),
      );
      expect(
        [
          hex(c.shared),
          hex(c.context),
          hex(c.secret),
          hex(c.key),
          hex(c.nonce),
          hex(c.exporter),
        ],
        [
          v['shared_secret'],
          v['key_schedule_context'],
          v['secret'],
          v['key'],
          v['base_nonce'],
          v['exporter_secret'],
        ],
      );
      var i = 0;
      for (final e in v['encryptions']) {
        final nonce = hpkeNonce(c.nonce, BigInt.from(i++));
        expect(hex(nonce), e['nonce']);
        expect(
          hex(await aesSeal(c.key, nonce, unhex(e['aad']), unhex(e['pt']))),
          e['ct'],
        );
        expect(
          hex(await aesOpen(c.key, nonce, unhex(e['aad']), unhex(e['ct']))),
          e['pt'],
        );
      }
      expect(i, 257);
      for (final e in v['exports']) {
        expect(
          hex(await c.export(unhex(e['exporter_context']), e['L'])),
          e['exported_value'],
        );
      }
    },
  );
  test(
    'even a valid new owner signature cannot roll the existing root',
    () async {
      final owner = await Ed25519().newKeyPairFromSeed(List.filled(32, 99));
      final key = hex((await owner.extractPublicKey()).bytes);
      final body = {...protocolMap(f['revocation']['body']), 'owner_key': key};
      final unsigned = {'body': body, 'signer': 'owner'};
      final forged = {
        ...unsigned,
        'signature': hex(
          (await Ed25519().sign([
            ...domain('device-list'),
            ...canonical(unsigned),
          ], keyPair: owner)).bytes,
        ),
      };
      await expectLater(
        verifyDeviceList(forged, key, protocolMap(f['list'])),
        throwsFormatException,
      );
    },
  );
  test('production seal fanout opens for every authorized recipient', () async {
    final list = protocolMap(f['list']);
    final pair = await Ed25519().newKeyPairFromSeed(
      unhex(f['keys']['connector_sign_seed']),
    );
    final item = f['envelopes'][1];
    final envelope = await buildEnvelope(
      protocolMap(item['envelope']['header']),
      item['payload'],
      list,
      (data) => Ed25519().sign(data, keyPair: pair),
    );
    for (final d in f['keys']['devices']) {
      expect(
        await openEnvelope(
          envelope,
          d['id'],
          await HpkeRecipient.fromSeed(unhex(d['enc_seed'])),
          list,
        ),
        item['payload'],
      );
    }
  });
  test(
    'media is released only after every chunk and whole-file digest verify',
    () async {
      final m = protocolMap(f['media']['manifest']);
      final chunks = [for (final c in f['media']['ciphertexts']) unhex(c)];
      final verified = await VerifiedMedia.open(m, chunks);
      expect(verified.bytes.length, m['size']);
      expect(hex(await sha256(verified.bytes)), m['sha256']);
      await expectLater(
        VerifiedMedia.open({...m, 'sha256': '00' * 32}, chunks),
        throwsFormatException,
      );
      await expectLater(
        VerifiedMedia.open(m, chunks.reversed.toList()),
        throwsA(anything),
      );
      await expectLater(
        VerifiedMedia.open(m, chunks.sublist(1)),
        throwsFormatException,
      );
      for (final v in f['mediaBoundaries']['vectors']) {
        final manifest = protocolMap(f['mediaBoundaries']['manifest']);
        expect(hex(mediaNonce(manifest, v['index'])), v['nonce']);
        final plain = await mediaOpen(
          manifest,
          v['index'],
          unhex(v['ciphertext']),
        );
        expect(hex(await sha256(plain)), v['sha256']);
        expect(
          hex(await mediaSeal(manifest, v['index'], plain)),
          v['ciphertext'],
        );
      }
    },
  );
}
