// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';

Map<String, dynamic> _read(String path) =>
    protocolMap(jsonDecode(File(path).readAsStringSync()));
Map<String, dynamic> _copy(Object value) =>
    protocolMap(jsonDecode(jsonEncode(value)));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final f = _read('protocol/vectors/e2e-v1.json');
  final vectors = _read('test/fixtures/hermes_e2e_hardening/vectors.json');
  final manifest = _read('test/fixtures/hermes_e2e_hardening/cases.json');
  final contracts = {
    for (final c in manifest['cases']) c['id'] as String: protocolMap(c),
  };
  const storage = FlutterSecureStorage();
  SecureProtocolStore store() => SecureProtocolStore(
    identity: const LocalDataIdentity.guest(),
    binding: 'gw-vector',
    requireCurrent: () {},
  );
  // Compare hashes so a failed assertion cannot print private stored payloads.
  Future<String> snapshot() async =>
      hex(await sha256(protocolText(jsonEncode(await storage.readAll()))));
  Matcher code(String value) =>
      throwsA(isA<FormatException>().having((e) => e.message, 'code', value));
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  for (final fromConnector in [true, false]) {
    final direction = fromConnector ? 'connector_to_app' : 'app_to_connector';
    for (final vector in vectors['maliciousMailbox']) {
      final op = vector['operation'] as String;
      if (op == 'stale_version') continue;
      if (op == 'revoked_device' && fromConnector) continue;
      test(
        '${vector['id']} $direction: exact verdict and unchanged state',
        () async {
          final list = _copy(f['list']);
          final receiverKeys = fromConnector
              ? protocolMap(f['keys']['devices'][0])
              : <String, dynamic>{
                  'id': list['body']['connector']['id'],
                  'enc_seed': f['keys']['connector_enc_seed'],
                  'sign_seed': f['keys']['connector_sign_seed'],
                };
          final pair = await Ed25519().newKeyPairFromSeed(
            unhex(receiverKeys['sign_seed']),
          );
          Future<ProtocolClient> client() async => ProtocolClient(
            store: store(),
            endpoint: receiverKeys['id'],
            recipientKey: await HpkeRecipient.fromSeed(
              unhex(receiverKeys['enc_seed']),
            ),
            sign: (bytes) => Ed25519().sign(bytes, keyPair: pair),
            validatePayload: (payload, sender) {},
          );
          final c = await client();
          await c.installList(list, list['body']['owner_key']);
          final signing = await Ed25519().newKeyPairFromSeed(
            unhex(
              fromConnector
                  ? f['keys']['connector_sign_seed']
                  : f['keys']['devices'][0]['sign_seed'],
            ),
          );
          final template = protocolMap(
            f['envelopes'][fromConnector ? 1 : 0]['envelope']['header'],
          );
          final payload = <String, dynamic>{
            'kind': 'hardening_canary',
            'text': vectors['privacyCanaries'][0],
            'filename': vectors['privacyCanaries'][1],
          };
          final envelopes = <Map<String, dynamic>>[];
          for (var seq = 1; seq <= 3; seq++) {
            envelopes.add(
              await buildEnvelope(
                {
                  ...template,
                  'seq': seq,
                  'id': seq.toRadixString(16).padLeft(32, '0'),
                },
                payload,
                list,
                (bytes) => Ed25519().sign(bytes, keyPair: signing),
              ),
            );
          }
          await c.receive(canonical(envelopes[0]));
          var attack = _copy(envelopes[1]);
          switch (op) {
            case 'replay':
              await c.receive(canonical(envelopes[1]));
              attack = _copy(envelopes[0]);
            case 'duplicate':
              attack = _copy(envelopes[0]);
            case 'changed_bytes':
              attack = _copy(envelopes[0]);
              attack['header']['time']++;
              attack = await buildEnvelope(
                protocolMap(attack['header']),
                payload,
                list,
                (bytes) => Ed25519().sign(bytes, keyPair: signing),
              );
            case 'reorder':
              attack = _copy(envelopes[2]);
            case 'drop':
              break;
            case 'wrong_recipient':
              attack['header']['recipients'][0]['key_id'] = 'ff' * 16;
            case 'swapped_sender_key':
              final unsigned = {...attack}..remove('signature');
              final wrong = await Ed25519().newKeyPairFromSeed(
                unhex(f['keys']['owner_seed']),
              );
              attack['signature'] = hex(
                (await Ed25519().sign([
                  ...domain('envelope'),
                  ...canonical(unsigned),
                ], keyPair: wrong)).bytes,
              );
            case 'revoked_device':
              await c.installList(
                _copy(f['revocation']),
                list['body']['owner_key'],
              );
              attack['header']['epoch'] = f['revocation']['body']['epoch'];
              attack['header']['sender'] =
                  f['list']['body']['devices'][1]['id'];
              attack['header']['recipients'] = [
                {
                  'id': f['revocation']['body']['connector']['id'],
                  'key_id': f['revocation']['body']['connector']['key_id'],
                },
              ];
            case 'old_epoch':
              await c.installList(
                _copy(f['revocation']),
                list['body']['owner_key'],
              );
            case 'legacy':
              attack['header']['mode'] = 'legacy';
            case 'plaintext':
              attack = payload;
            case 'truncated':
              final ciphertext = attack['ciphertext'] as String;
              attack['ciphertext'] = ciphertext.substring(
                0,
                ciphertext.length - 2,
              );
            case 'oversized':
              attack['ciphertext'] = '00' * 300001;
            case 'signed_metadata':
              attack['header']['time']++;
            case 'binding':
              attack['header']['binding'] = 'gw-foreign';
            default:
              fail('unhandled_case');
          }
          final before = await snapshot();
          // A fresh production handle checks the persisted state on each attack.
          final restored = await client();
          final expected = contracts[vector['id']]!;
          if (expected['errorCode'] != null) {
            await expectLater(
              restored.receive(canonical(attack)),
              code(expected['errorCode'] as String),
            );
          } else if (op == 'duplicate') {
            expect(await restored.receive(canonical(attack)), isNull);
          }
          expect(await snapshot(), before);
          for (final e in envelopes) {
            final wire = utf8.decode(canonical(e));
            for (final canary in vectors['privacyCanaries']) {
              expect(
                wire.contains(canary as String),
                isFalse,
                reason: 'hosted wire must contain ciphertext only',
              );
            }
          }
          if (op == 'reorder' || op == 'drop') {
            expect(
              hex(
                await sha256(
                  canonical(await restored.receive(canonical(envelopes[1]))),
                ),
              ),
              hex(await sha256(canonical(payload))),
            );
            expect(
              hex(
                await sha256(
                  canonical(await restored.receive(canonical(envelopes[2]))),
                ),
              ),
              hex(await sha256(canonical(payload))),
            );
            final afterRepair = await snapshot();
            expect(
              await (await client()).receive(canonical(envelopes[2])),
              isNull,
            );
            expect(await snapshot(), afterRepair);
            final state = await store().transaction((s) async => _copy(s));
            expect(
              (state['inbox'] as List).map(
                (r) => r['envelope']['header']['seq'],
              ),
              [1, 2, 3],
            );
            expect(state['streams'][template['sender']]['through'], 3);
            expect(state['pendingAck']['through'], 3);
          }
        },
      );
    }
  }

  test(
    'M07.stale_version: production receive rolls back stream, inbox and ACK',
    () async {
      final list = protocolMap(f['list']);
      final input = (f['review'] as List).singleWhere(
        (v) => v['name'] == 'unchanged approval',
      )['input'];
      final prompts = PromptStore()
        ..publish(protocolMap(input['review']), input['version'])
        ..publish({
          ...protocolMap(input['review']),
          'body': 'changed reviewed action',
        }, 'ee' * 32);
      final saved = jsonEncode(prompts.toJson());
      final keys = f['keys'];
      final pair = await Ed25519().newKeyPairFromSeed(
        unhex(keys['devices'][0]['sign_seed']),
      );
      final c = ProtocolClient(
        store: store(),
        endpoint: list['body']['connector']['id'],
        recipientKey: await HpkeRecipient.fromSeed(
          unhex(keys['connector_enc_seed']),
        ),
        sign: (bytes) async => throw StateError('receive only'),
        validatePayload: (payload, sender) => prompts.accept(payload),
      );
      await c.installList(list, list['body']['owner_key']);
      final envelope = await buildEnvelope(
        protocolMap(f['envelopes'][0]['envelope']['header']),
        input['answer'],
        list,
        (bytes) => Ed25519().sign(bytes, keyPair: pair),
      );
      final before = await snapshot();
      await expectLater(
        c.receive(canonical(envelope)),
        code(contracts['M07.stale_version']!['errorCode'] as String),
      );
      expect(await snapshot(), before);
      expect(jsonEncode(prompts.toJson()), saved);
      expect(
        prompts.accept({
          ...protocolMap(input['answer']),
          'promptVersion': 'ee' * 32,
        }),
        'accepted',
      );
    },
  );
}
