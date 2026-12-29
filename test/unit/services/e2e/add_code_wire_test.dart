// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/e2e/add_code_wire.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/protocol/trusted_add_code.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final v = protocolMap(
    jsonDecode(
      File('protocol/vectors/trusted-add-code-v1.json').readAsStringSync(),
    ),
  );
  for (final fixture in v['hpke']) {
    test('fixed padding matches shared ${fixture['id']} HPKE bytes', () async {
      final plain = await hpkeOpen(
        await HpkeRecipient.fromSeed(unhex(fixture['recipient_seed'])),
        unhex(fixture['enc']),
        unhex(fixture['info']),
        unhex(fixture['aad']),
        unhex(fixture['ciphertext']),
      );
      expect(padAddCode(fixture['plaintext'], fixture['bucket']), plain);
      expect(unpadAddCode(plain, fixture['bucket']), fixture['plaintext']);
      final tampered = [...plain]..last = 1;
      expect(
        () => unpadAddCode(tampered, fixture['bucket']),
        throwsFormatException,
      );
      expect(
        () => unpadAddCode(plain.sublist(1), fixture['bucket']),
        throwsFormatException,
      );
    });
  }
  test('fixed padding rejects noncanonical plaintext and overflow', () {
    expect(() => padAddCode({'x': 'a' * 20}, 16), throwsFormatException);
    final payload = utf8.encode('{"b":2,"a":1}');
    final plain = <int>[
      ...u32(payload.length),
      ...payload,
      ...List.filled(32 - payload.length - 4, 0),
    ];
    expect(() => unpadAddCode(plain, 32), throwsFormatException);
  });
  late AddCodeWire wire;
  late SecureProtocolStore store;
  late BindingKeys connector;
  late int now;
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    SecureProtocolStore storage(String binding, ProtocolRecord record) =>
        SecureProtocolStore(
          identity: const LocalDataIdentity.guest(),
          binding: binding,
          record: record,
          requireCurrent: () {},
        );
    store = storage('gw-vector', ProtocolRecord.state);
    final keys = BindingKeys(storage('gw-vector', ProtocolRecord.authority));
    connector = BindingKeys(storage('gw-connector', ProtocolRecord.authority));
    final device = await keys.create();
    final c = await connector.create();
    final offer = protocolMap(jsonDecode(jsonEncode(v['offer'])));
    offer['body']['invitation']['body']['qr'].addAll({
      'connector_id': c['id'],
      'connector_key_id': c['key_id'],
      'connector_sign': c['sign_key'],
      'connector_enc': c['enc_key'],
    });
    wire = AddCodeWire(store: store, keys: keys, offer: offer, device: device);
    now = v['now'];
  });
  Map<String, dynamic> page(int cursor) => {
    'device': wire.device,
    'invitation_hash': 'ab' * 32,
    'after_epoch': cursor,
  };
  test(
    'frozen envelope carries explicit r6 and saved retries are byte identical',
    () async {
      final first = await wire.seal('chain_request', page(0), now);
      final retry = await wire.seal('chain_request', page(0), now + 1);
      expect(canonicalString(retry), canonicalString(first));
      final c = await connector.publicDevice();
      expect(
        await openEnvelope(
          protocolMap(first['envelope']),
          c['id'],
          await connector.recipient(),
          wire.bootstrap,
        ),
        {
          'kind': 'trusted_add_code_v1',
          'revision': 6,
          'operation': 'chain_request',
          'body': page(0),
        },
      );
      await expectLater(
        wire.seal('chain_request', {...page(0), 'extra': true}, now),
        throwsFormatException,
      );
      await expectLater(
        wire.seal('chain_request', page(0), wire.qr['expires']),
        throwsFormatException,
      );
    },
  );
  test(
    'incoming envelope authenticates connector and rejects old revision',
    () async {
      final request = await wire.seal('chain_request', page(0), now);
      Future<Map<String, dynamic>> response(int revision) async => {
        'type': 'pair',
        'pair_id': wire.qr['pair_id'],
        'envelope': await buildEnvelope(
          {
            ...protocolMap(request['envelope']['header']),
            'id': hex(randomBytes(16)),
            'nonce': hex(randomBytes(12)),
            'sender': wire.qr['connector_id'],
            'recipients': [
              {'id': wire.device['id'], 'key_id': wire.device['key_id']},
            ],
          },
          {
            'kind': 'trusted_add_code_v1',
            'revision': revision,
            'operation': 'chain_result',
            'body': {'lists': []},
          },
          wire.bootstrap,
          connector.sign,
        ),
      };
      expect((await wire.open(await response(6)))['revision'], 6);
      await expectLater(wire.open(await response(5)), throwsFormatException);
      final bad = await response(6);
      bad['envelope']['signature'] = '00' * 64;
      await expectLater(wire.open(bad), throwsFormatException);
    },
  );
  test(
    'Pair route budget and protected rejection fence cannot be bypassed',
    () async {
      for (var i = 0; i < 16; i++) {
        await wire.seal('chain_request', page(i), now);
      }
      await expectLater(
        wire.seal('chain_request', page(16), now),
        throwsFormatException,
      );
      expect((await store.readSnapshot())['addCodePackets'].length, 16);
      await store.transaction((s) async {
        s['addCode'] = {'fence': 'sas_mismatch'};
      });
      await expectLater(
        wire.seal('chain_request', page(0), now),
        throwsFormatException,
      );
    },
  );

  Future<Map<String, dynamic>> statusRequest() async {
    final body = <String, dynamic>{
      'extension': 'trusted_add_code_v1',
      'revision': 6,
      'binding': wire.qr['binding'],
      'pair_id': wire.qr['pair_id'],
      'offer_hash': await TrustedAddCode.hash(wire.offer),
      'transcript_hash': await TrustedAddCode.hash(v['transcript']),
      'device_id': wire.device['id'],
      'request_id': hex(randomBytes(16)),
    };
    return {
      'type': 'add_code_join_status',
      'request': {
        'body': body,
        'signature': hex(
          (await wire.keys.sign(
            TrustedAddCode.signaturePayload('join-status', body),
          )).bytes,
        ),
      },
    };
  }

  Map<String, dynamic> statusBody(Map<String, dynamic> request) => {
    'request_id': request['request']['body']['request_id'],
    'offer_hash': request['request']['body']['offer_hash'],
    'transcript_hash': request['request']['body']['transcript_hash'],
    'state': 'joiner_confirmed',
    'missing_survivors': 0,
    'approval': null,
    'plan_binding': null,
    'list': null,
    'receipt': null,
    'terminal': null,
  };

  Future<Map<String, dynamic>> statusResponse(
    Map<String, dynamic> request,
    Map<String, dynamic> body, {
    bool badSignature = false,
    bool oldContext = false,
  }) async {
    final ctx = await AddCodeStatusWire.context(request);
    final signature = hex(
      (await connector.sign([
        ...TrustedAddCode.domainBytes('status-result'),
        ...canonical(body),
      ])).bytes,
    );
    final sealed = await hpkeSeal(
      unhex(wire.device['enc_key']),
      ctx['info']!,
      oldContext ? canonical(request['request']) : ctx['aad']!,
      padAddCode({
        'body': body,
        'signature': badSignature ? '00' * 64 : signature,
      }, 65536),
    );
    return {
      'type': 'add_code_status_result',
      'request_id': request['request']['body']['request_id'],
      'enc': hex(sealed.enc),
      'ciphertext': hex(sealed.ct),
    };
  }

  test(
    'status HPKE binds exact wrapper and does not install consent',
    () async {
      final request = await statusRequest();
      final ctx = await AddCodeStatusWire.context(request);
      expect(ctx['aad'], canonical(request));
      expect(ctx['info'], [
        ...TrustedAddCode.domainBytes('status-response'),
        ...await sha256(canonical(request)),
      ]);
      final body = statusBody(request);
      expect(
        await AddCodeStatusWire.open(
          request,
          await statusResponse(request, body),
          recipient: await wire.keys.recipient(),
          connectorSign: wire.qr['connector_sign'],
        ),
        body,
      );
      expect((await store.readRecord()).snapshot?['mode'], isNull);
      expect((await store.readRecord()).snapshot?['addCode'], isNull);
      expect(
        await AddCodeStatusWire.open(
          request,
          {
            'type': 'add_code_read_pending',
            'request_id': request['request']['body']['request_id'],
          },
          recipient: await wire.keys.recipient(),
          connectorSign: wire.qr['connector_sign'],
        ),
        isNull,
      );
    },
  );

  test(
    'status rejects swapped replies, old context and invalid signatures',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final request = await statusRequest();
      final body = statusBody(request);
      final valid = await statusResponse(request, body);
      for (final response in [
        {...valid, 'request_id': '00' * 16},
        await statusResponse(request, body, badSignature: true),
        await statusResponse(request, body, oldContext: true),
        await statusResponse(request, {...body, 'offer_hash': '00' * 32}),
        await statusResponse(request, {...body, 'missing_survivors': 34}),
        await statusResponse(request, {...body, 'extra': true}),
      ]) {
        await expectLater(
          AddCodeStatusWire.open(
            request,
            response,
            recipient: await wire.keys.recipient(),
            connectorSign: wire.qr['connector_sign'],
          ),
          throwsA(isA<Exception>()),
        );
        expect(
          logs.last,
          allOf(
            contains('event=api.add_code.degraded'),
            contains('operation=reconcile'),
            contains('errorRuntimeType='),
            contains('errorCode=e2e_code_unavailable'),
          ),
        );
      }
      final exported = logs.join();
      for (final secret in [
        request['request']['signature'],
        body['offer_hash'],
        body['transcript_hash'],
        valid['ciphertext'],
        wire.qr['secret'],
      ]) {
        expect(exported, isNot(contains(secret)));
      }
    },
  );
}
