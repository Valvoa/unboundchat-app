// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import '../../../helpers/overgrown_protocol_state_fixture.dart';
import 'cross_stack/hosted_test.dart' show HostedSendEvidence;

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_transport.dart';
import 'package:unboundchat/services/storage/secure_storage_read_cache.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final f = protocolMap(
    jsonDecode(File('test/fixtures/protocol/e2e-v1.json').readAsStringSync()),
  );
  final list = protocolMap(f['list']), p = protocolMap(f['pairing']);
  SecureProtocolStore store() => SecureProtocolStore(
    identity: const LocalDataIdentity.guest(),
    binding: 'gw-vector',
    requireCurrent: () {},
  );
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  Future<ProtocolClient> client({int device = 0}) async {
    final keys = f['keys']['devices'][device];
    final pair = await Ed25519().newKeyPairFromSeed(unhex(keys['sign_seed']));
    return ProtocolClient(
      store: store(),
      endpoint: keys['id'],
      recipientKey: await HpkeRecipient.fromSeed(unhex(keys['enc_seed'])),
      sign: (bytes) => Ed25519().sign(bytes, keyPair: pair),
      validatePayload: (payload, sender) {},
    );
  }

  Future<Map<String, dynamic>> envelope(
    int seq,
    String id, {
    Map<String, dynamic>? payload,
  }) async {
    final pair = await Ed25519().newKeyPairFromSeed(
      unhex(f['keys']['connector_sign_seed']),
    );
    final item = f['envelopes'][1];
    return buildEnvelope(
      {
        ...protocolMap(item['envelope']['header']),
        'seq': seq,
        'id': id,
        'nonce': hex(randomBytes(12)),
      },
      payload ?? item['payload'],
      list,
      (bytes) => Ed25519().sign(bytes, keyPair: pair),
    );
  }

  Matcher code(String code) =>
      throwsA(isA<FormatException>().having((e) => e.message, 'code', code));

  test(
    'a predecessor scope cannot confirm a newly pinned revoke candidate',
    () async {
      final c = await client();
      await c.installList(list, list['body']['owner_key']);
      await store().transaction((s) async {
        s['appScope'] = {'deviceId': 'previous_scope'};
        s['deviceChange'] = {'candidate': f['revocation']};
      });
      await c.installList(
        protocolMap(f['revocation']),
        list['body']['owner_key'],
      );
      await c.reconcileMembershipFromScope();
      final state = await store().readSnapshot();
      expect(state['appScope'], isNull);
      expect(state['membershipConfirmed'], isNull);
      expect(state['deviceChange'], isNotNull);
    },
  );

  for (final matching in [false, true]) {
    test(
      'revoke requires exact candidate and authenticated connector matching=$matching',
      () async {
        final c = await client();
        await c.installList(list, list['body']['owner_key']);
        final change = {
          'planId': 'ee' * 16,
          'candidate': matching ? list : f['revocation'],
        };
        await store().transaction((s) async => s['deviceChange'] = change);
        // Merely re-reading the signed list cannot prove server adoption.
        await c.installList(list, list['body']['owner_key']);
        expect((await store().readSnapshot())['membershipConfirmed'], isNull);
        final packet = await envelope(1, '84' * 16);
        final corrupt = protocolMap(jsonDecode(jsonEncode(packet)));
        corrupt['signature'] = '00' * 64;
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        try {
          await expectLater(
            c.receive(canonical(corrupt)),
            throwsFormatException,
          );
          expect((await store().readSnapshot())['deviceChange'], change);
          expect(logs.join(), contains('event=api.hermes_connect.degraded'));
          expect(logs.join(), isNot(contains('state=membership_reconciled')));
          await c.receive(canonical(packet));
          final state = await store().readSnapshot();
          expect(state['deviceChange'], matching ? isNull : change);
          expect(
            state['membershipConfirmed'],
            matching ? state['listHash'] : isNull,
          );
          expect(logs.join().contains('state=membership_reconciled'), matching);
        } finally {
          AppLogger.instance.clearSessionSink();
        }
      },
    );
  }

  test(
    'durable client rejects reorder, replay, changed bytes and ID reuse after restart',
    () async {
      final c = await client();
      await c.installList(list, list['body']['owner_key']);
      final first = canonical(await envelope(1, '81' * 16));
      await expectLater(
        c.receive(canonical(await envelope(2, '82' * 16))),
        code('sequence_gap'),
      );
      expect(await c.receive(first), isNotNull);
      expect(await (await client()).receive(first), isNull);
      await expectLater(
        (await client()).receive(canonical(await envelope(1, '81' * 16))),
        code('idempotency_conflict'),
      );
      await expectLater(
        c.receive(canonical(await envelope(2, '81' * 16))),
        code('idempotency_conflict'),
      );
      await c.receive(canonical(await envelope(2, '82' * 16)));
      await expectLater(
        (await client()).receive(first),
        code('replay_rejected'),
      );
      final state = await store().transaction((s) async => s);
      expect(state['inbox'], hasLength(2));
      expect(state['streams'][list['body']['connector']['id']]['through'], 2);
      await c.installList(
        protocolMap(f['revocation']),
        list['body']['owner_key'],
      );
      await expectLater(
        (await client()).installList(list, list['body']['owner_key']),
        code('list_rollback'),
      );
      final replay = ReplayState.fromJson(
        protocolMap(
          (await store().transaction(
            (s) async => s,
          ))['streams'][list['body']['connector']['id']],
        ),
      );
      expect(
        () => replay.accept(2, 1, '81' * 16, '83' * 32),
        code('idempotency_conflict'),
      );
    },
  );
  test(
    'cached replay index recovers after an aborted batch and another writer',
    () async {
      final c = await client();
      await c.installList(list, list['body']['owner_key']);
      final first = canonical(await envelope(1, '91' * 16));
      final second = canonical(await envelope(2, '92' * 16));
      await c.receive(first);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await expectLater(
        c.receiveBatch([second, canonical(await envelope(4, '94' * 16))]),
        code('sequence_gap'),
      );
      expect(logs.join(), contains('event=api.hermes_connect.degraded'));
      expect(logs.join(), contains('stage=stream_shape'));
      expect((await store().readSnapshot())['inbox'], hasLength(1));
      expect(await c.receive(second), isNotNull);
      await (await client()).receive(canonical(await envelope(3, '93' * 16)));
      expect(
        await c.receive(canonical(await envelope(4, '94' * 16))),
        isNotNull,
      );
      expect(
        await c.receive(canonical(await envelope(5, '95' * 16))),
        isNotNull,
      );
      await expectLater(c.receive(second), code('replay_rejected'));
      expect((await store().readSnapshot())['inbox'], hasLength(5));
    },
  );
  test('concurrent handles allocate contiguous durable sends', () async {
    final c = await client();
    await c.installList(list, list['body']['owner_key']);
    final payload = protocolMap(f['envelopes'][0]['payload']);
    final results = await Future.wait([
      c.queue(payload, now: 1),
      (await client()).queue({...payload, 'request_id': 'cd' * 16}, now: 2),
    ]);
    expect(
      [
        for (final wire in results)
          protocolMap(parseCanonical(wire))['header']['seq'],
      ],
      [1, 2],
    );
    final restored = await store().transaction((s) async => s);
    expect(restored['outbox'], hasLength(2));
    expect(hex(results[0]), restored['outbox'][0]['wire']);
  });
  test('offer retry reseals the same action after restart', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final c = await client();
    await c.installList(list, list['body']['owner_key']);
    final payload = {
      ...protocolMap(f['envelopes'][0]['payload']),
      'operation': 'pair_offer',
      'body': {'clientActionId': 'ab' * 16, 'admin': false},
    };
    final first = protocolMap(parseCanonical(await c.queue(payload, now: 1)));
    final retry = protocolMap(
      parseCanonical(await (await client()).queue(payload, now: 2)),
    );
    expect(retry['header']['seq'], 2);
    expect(retry['header']['id'], isNot(first['header']['id']));
    final saved = (await store().readSnapshot())['outbox'] as List;
    expect(saved.map((r) => r['requestId']).toSet(), {payload['request_id']});
    expect(saved[1]['requestHash'], saved[0]['requestHash']);
    expect(logs.join(), contains('state=offer_retried'));
    await expectLater(
      c.queue({
        ...payload,
        'body': {'clientActionId': 'ab' * 16, 'admin': true},
      }, now: 3),
      code('idempotency_conflict'),
    );
    expect((await store().readSnapshot())['outbox'], hasLength(2));
  });
  test(
    'recovery hint survives reload without moving stream progress',
    () async {
      final c = await client();
      await c.installList(list, list['body']['owner_key']);
      await c.receive(canonical(await envelope(1, '81' * 16)));
      final hint = protocolMap(
        (f['review'] as List).singleWhere(
          (v) => v['name'] == 'recovery passes missing prefix',
        )['input']['hint'],
      );
      expect(await c.recovery(hint), 'owner_rotation_requested');
      expect(await (await client()).recovery(hint), 'duplicate');
      final state = await store().transaction((s) async => s);
      expect(state['streams'][list['body']['connector']['id']]['through'], 1);
      expect(state['listHash'], hex(await sha256(canonical(list))));
    },
  );
  test(
    'an ACK for another device still commits the shared connector stream',
    () async {
      final c = await client(device: 1);
      await c.installList(list, list['body']['owner_key']);
      final ack = <String, dynamic>{
        'kind': 'delivery_ack',
        'epoch': 1,
        'sender': f['keys']['devices'][0]['id'],
        'through': 1,
        'envelope_id': '81' * 16,
        'envelope_hash': '82' * 32,
      };
      await c.receive(canonical(await envelope(1, '83' * 16, payload: ack)));
      expect(
        await c.receive(canonical(await envelope(2, '84' * 16))),
        isNotNull,
      );
      final state = await store().transaction((s) async => s);
      expect(state['streams'][list['body']['connector']['id']]['through'], 2);
      expect(state['acked'], isNull);
    },
  );
  for (final subcheck in [
    'no_matching_outbound',
    'ambiguous_outbound',
    'id_mismatch',
    'hash_mismatch',
    'recipient_mismatch',
  ]) {
    test('reopened ACK logs $subcheck without envelope values', () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final c = await client();
      await c.installList(list, list['body']['owner_key']);
      await c.queue(protocolMap(f['envelopes'][0]['payload']), now: 1);
      final saved = await store().readSnapshot();
      final row = protocolMap(saved['outbox'][0]);
      final ack = <String, dynamic>{
        'kind': 'delivery_ack',
        'epoch': 1,
        'sender': c.endpoint,
        'through': row['seq'],
        'envelope_id': row['id'],
        'envelope_hash': row['hash'],
      };
      await store().transaction((state) async {
        final outbound = state['outbox'][0];
        switch (subcheck) {
          case 'no_matching_outbound':
            state['outbox'] = <Object?>[];
          case 'ambiguous_outbound':
            state['outbox'] = [outbound, outbound];
          case 'id_mismatch':
            ack['envelope_id'] = 'ef' * 16;
          case 'hash_mismatch':
            ack['envelope_hash'] = 'ef' * 32;
          case 'recipient_mismatch':
            outbound['recipients'] = <String>[];
        }
      });
      await expectLater(
        (await client()).receive(
          canonical(await envelope(1, 'ac' * 16, payload: ack)),
        ),
        code('invalid_shape'),
      );
      final log = logs.singleWhere(
        (line) => line.contains('stage=stream_shape'),
      );
      expect(log, contains('subcheck=$subcheck'));
      expect(log, contains('errorRuntimeType='));
      expect(log, contains('errorCode='));
      expect(log, isNot(contains(row['id'])));
      expect(log, isNot(contains(row['hash'])));
      expect((await store().readSnapshot())['acked'], isNull);
    });
  }
  for (final subcheck in [
    'kind_mismatch',
    'epoch_mismatch',
    'sender_mismatch',
    'decreasing_receipt',
  ]) {
    test('delivery validation preserves verdict and logs $subcheck', () {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final recipient = '11' * 16;
      final ack = <String, dynamic>{
        'kind': 'delivery_ack',
        'epoch': 1,
        'sender': '22' * 16,
        'through': 1,
        'envelope_id': '33' * 16,
        'envelope_hash': '44' * 32,
      };
      final delivery = DeliveryState(1, '22' * 16, [
        {
          'seq': 1,
          'id': '33' * 16,
          'hash': '44' * 32,
          'recipients': [recipient],
        },
      ], acked: subcheck == 'decreasing_receipt' ? {recipient: 2} : null);
      switch (subcheck) {
        case 'kind_mismatch':
          ack['kind'] = 'app_v3';
        case 'epoch_mismatch':
          ack['epoch'] = 2;
        case 'sender_mismatch':
          ack['sender'] = '55' * 16;
        case 'decreasing_receipt':
          break;
      }
      try {
        delivery.accept(recipient, ack);
        fail('invalid ACK accepted');
      } on FormatException catch (error) {
        expect(error.message, 'replay_rejected');
        e2eConnectDegraded('stream_shape', error, 'gw-vector');
      }
      expect(logs.single, contains('subcheck=$subcheck'));
    });
  }
  test('peer ACK for an unknown device logs its subcheck', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final c = await client();
    await c.installList(list, list['body']['owner_key']);
    await expectLater(
      c.receive(
        canonical(
          await envelope(
            1,
            'ac' * 16,
            payload: {
              'kind': 'delivery_ack',
              'epoch': 1,
              'sender': 'ef' * 16,
              'through': 1,
              'envelope_id': 'ab' * 16,
              'envelope_hash': 'cd' * 32,
            },
          ),
        ),
      ),
      code('invalid_shape'),
    );
    final log = logs.singleWhere((line) => line.contains('stage=stream_shape'));
    expect(log, contains('subcheck=unknown_ack_device'));
  });
  test(
    'device ACK naming a peer logs ack_sender_mismatch at connector',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final connector = protocolMap(list['body']['connector']);
      final signing = await Ed25519().newKeyPairFromSeed(
        unhex(f['keys']['connector_sign_seed']),
      );
      final c = ProtocolClient(
        store: store(),
        endpoint: connector['id'],
        recipientKey: await HpkeRecipient.fromSeed(
          unhex(f['keys']['connector_enc_seed']),
        ),
        sign: (bytes) => Ed25519().sign(bytes, keyPair: signing),
        validatePayload: (_, _) {},
      );
      await c.installList(list, list['body']['owner_key']);
      final deviceSigning = await Ed25519().newKeyPairFromSeed(
        unhex(f['keys']['devices'][0]['sign_seed']),
      );
      final wire = await buildEnvelope(
        protocolMap(f['envelopes'][0]['envelope']['header']),
        {
          'kind': 'delivery_ack',
          'epoch': 1,
          'sender': f['keys']['devices'][1]['id'],
          'through': 1,
          'envelope_id': 'ab' * 16,
          'envelope_hash': 'cd' * 32,
        },
        list,
        (bytes) => Ed25519().sign(bytes, keyPair: deviceSigning),
      );
      await expectLater(c.receive(canonical(wire)), code('invalid_shape'));
      final log = logs.singleWhere(
        (line) => line.contains('stage=stream_shape'),
      );
      expect(log, contains('subcheck=ack_sender_mismatch'));
    },
  );
  test('ACK rejects wrong hash, future and decreasing receipts', () {
    final outbox = [
      for (var i = 1; i <= 2; i++)
        {
          'seq': i,
          'id': '0$i' * 16,
          'hash': '0$i' * 32,
          'recipients': ['11' * 16],
        },
    ];
    final delivery = DeliveryState(1, '22' * 16, outbox);
    Map<String, dynamic> ack(int n) => {
      'kind': 'delivery_ack',
      'epoch': 1,
      'sender': '22' * 16,
      'through': n,
      'envelope_id': '0$n' * 16,
      'envelope_hash': '0$n' * 32,
    };
    delivery.accept('11' * 16, ack(2));
    delivery.accept('11' * 16, ack(2));
    expect(() => delivery.accept('11' * 16, ack(1)), throwsFormatException);
    expect(() => delivery.accept('11' * 16, ack(3)), throwsFormatException);
    expect(
      () => delivery.accept('11' * 16, {...ack(2), 'envelope_hash': 'ff' * 32}),
      throwsFormatException,
    );
  });
  test(
    'durable connector ACK prunes wire and IDs without resetting allocation',
    () async {
      final c = await client();
      await c.installList(list, list['body']['owner_key']);
      final payload = protocolMap(f['envelopes'][0]['payload']);
      final first = await c.queue(payload, now: 1);
      final h = protocolMap(parseCanonical(first))['header'];
      final ack = {
        'kind': 'delivery_ack',
        'epoch': 1,
        'sender': c.endpoint,
        'through': 1,
        'envelope_id': h['id'],
        'envelope_hash': hex(await sha256(first)),
      };
      final receipt = canonical(await envelope(1, 'a1' * 16, payload: ack));
      await c.receive(receipt);
      final saved = await store().readSnapshot();
      expect(saved['outbox'], isEmpty);
      expect(saved['sentIds'], isEmpty);
      expect(await (await client()).receive(receipt), isNull);
      // A fresh envelope may repeat the exact receipt after its wire was pruned.
      await c.receive(canonical(await envelope(2, 'a2' * 16, payload: ack)));
      await expectLater(
        c.receive(
          canonical(
            await envelope(
              3,
              'a3' * 16,
              payload: {...ack, 'envelope_hash': 'ff' * 32},
            ),
          ),
        ),
        throwsFormatException,
      );
      final next = await (await client()).queue({
        ...payload,
        'request_id': 'ab' * 16,
      }, now: 2);
      expect(protocolMap(parseCanonical(next))['header']['seq'], 2);
    },
  );

  test(
    'reconnect send evidence survives durable ACK pruning after socket cut',
    () async {
      final evidence = HostedSendEvidence();
      final c = await client();
      await c.installList(list, list['body']['owner_key']);
      final payload = protocolMap(f['envelopes'][0]['payload']);
      final beforeCut = await c.queue(payload, now: 1);
      final cut = _CutMailbox();
      await expectLater(
        HermesE2eTransport(protocol: c, mailbox: cut).flush(),
        throwsA(isA<SocketException>()),
      );
      expect((await store().readSnapshot())['outbox'], hasLength(1));

      final reconnected = _CutMailbox()..connected = true;
      final restored = await client();
      final transport = HermesE2eTransport(
        protocol: restored,
        mailbox: reconnected,
      );
      await transport.flush();
      expect(reconnected.published.single, beforeCut);
      Future<void> acknowledge(List<int> wire, int receiptSequence) async {
        final header = protocolMap(parseCanonical(wire))['header'];
        await transport.receive(
          canonical(
            await envelope(
              receiptSequence,
              receiptSequence.toRadixString(16).padLeft(32, '0'),
              payload: {
                'kind': 'delivery_ack',
                'epoch': 1,
                'sender': restored.endpoint,
                'through': header['seq'],
                'envelope_id': header['id'],
                'envelope_hash': hex(await sha256(wire)),
              },
            ),
          ),
        );
      }

      await acknowledge(beforeCut, 1);
      final nextPayload = {...payload, 'request_id': 'ab' * 16};
      final next = await restored.queue(nextPayload, now: 2);
      // The component fixture uses in-memory secure storage. Feed the same
      // committed bytes that the hosted file-storage observer receives.
      evidence.observeWrite(
        'unboundchat.guest.e2e_v1.gw-vector.state',
        jsonEncode(await store().readSnapshot()),
      );
      await transport.flush();
      expect(reconnected.published, [beforeCut, next]);
      await acknowledge(next, 2);
      await transport.receive(
        canonical(
          await envelope(
            3,
            'ac' * 16,
            payload: {
              ...protocolMap(f['envelopes'][1]['payload']),
              'request_id': nextPayload['request_id'],
            },
          ),
        ),
      );
      expect(
        (await transport.pending()).single['request_id'],
        nextPayload['request_id'],
      );
      final saved = await store().readSnapshot();
      expect(saved['outbox'], isEmpty);
      final sequence = evidence.sequence(saved, nextPayload['request_id']);
      expect(sequence, 2);
      expect(saved['acked'][list['body']['connector']['id']], sequence);
    },
  );

  for (final stateBytes in [8388568, 8 * 1024 * 1024 + 4096]) {
    test(
      'first upgraded transaction heals legacy state bytes=$stateBytes',
      () async {
        final c = await client();
        await c.installList(list, list['body']['owner_key']);
        final payload = protocolMap(f['envelopes'][0]['payload']);
        await c.queue(payload, now: 1);
        final saved = await store().readSnapshot();
        final connector = list['body']['connector']['id'] as String;
        String id(int i) => i.toRadixString(16).padLeft(32, '0');
        final raw = overgrownProtocolStateFixture(saved, bytes: stateBytes);
        expect(utf8.encode(raw).length, stateBytes);
        FlutterSecureStorage.setMockInitialValues({
          'unboundchat.guest.e2e_v1.gw-vector.state': raw,
        });
        SecureStorageReadCache.clearAll();
        final next = await (await client()).queue({
          ...payload,
          'request_id': 'ac' * 16,
        }, now: 2);
        expect(protocolMap(parseCanonical(next))['header']['seq'], 1339);
        final healed = await store().readSnapshot();
        expect(healed['outbox'], hasLength(1));
        expect(healed['sentIds'], hasLength(1));
        expect(healed['list'], saved['list']);
        expect(healed['owner'], saved['owner']);
        expect(utf8.encode(jsonEncode(healed)).length, lessThan(400000));
        final repeated = {
          'kind': 'delivery_ack',
          'epoch': 1,
          'sender': c.endpoint,
          'through': 1338,
          'envelope_id': id(1338),
          'envelope_hash': 'cd' * 32,
        };
        await c.receive(
          canonical(await envelope(2724, 'ed' * 16, payload: repeated)),
        );
        await expectLater(
          c.receive(
            canonical(
              await envelope(
                2725,
                'ee' * 16,
                payload: {...repeated, 'envelope_hash': 'ff' * 32},
              ),
            ),
          ),
          throwsFormatException,
        );
        final restored = ReplayState.fromJson(
          protocolMap(healed['streams'][connector]),
        );
        expect(
          () => restored.accept(1, 2724, id(1), 'ef' * 32),
          code('idempotency_conflict'),
        );
        expect(
          () => restored.accept(1, 1, id(1), 'cd' * 32),
          code('replay_rejected'),
        );
      },
    );
  }

  test(
    '3000 exchanged envelopes retain only pending wires and compact receipts',
    () async {
      var c = await client();
      await c.installList(list, list['body']['owner_key']);
      final payload = protocolMap(f['envelopes'][0]['payload']);
      List<int>? firstReceipt;
      for (var i = 1; i <= 1000; i++) {
        if (i % 100 == 0) c = await client();
        final wire = await c.queue({
          ...payload,
          'request_id': i.toRadixString(16).padLeft(32, '0'),
        }, now: i);
        final h = protocolMap(parseCanonical(wire))['header'];
        expect(h['seq'], i);
        final receipt = canonical(
          await envelope(
            i * 2 - 1,
            (i * 2 + 10000).toRadixString(16).padLeft(32, '0'),
            payload: {
              'kind': 'delivery_ack',
              'epoch': 1,
              'sender': c.endpoint,
              'through': i,
              'envelope_id': h['id'],
              'envelope_hash': hex(await sha256(wire)),
            },
          ),
        );
        firstReceipt ??= receipt;
        await c.receive(receipt);
        final response = canonical(
          await envelope(
            i * 2,
            (i * 2 + 10001).toRadixString(16).padLeft(32, '0'),
            payload: {
              ...protocolMap(f['envelopes'][1]['payload']),
              'request_id': i.toRadixString(16).padLeft(32, '0'),
            },
          ),
        );
        final result = await c.receive(response);
        await HermesE2eTransport(
          protocol: c,
          mailbox: _DiscardMailbox(),
        ).applied(result!);
        if (i % 100 == 0) {
          final saved = await store().readSnapshot();
          expect(saved['outbox'], isEmpty);
          expect(saved['sentIds'], isEmpty);
          expect(saved['pendingRequests'], isEmpty);
          expect(utf8.encode(jsonEncode(saved)).length, lessThan(200000));
          expect(await c.receive(response), isNull);
        }
      }
      await expectLater(c.receive(firstReceipt!), code('replay_rejected'));
      final saved = await store().readSnapshot();
      final replay = ReplayState.fromJson(
        protocolMap(saved['streams'][list['body']['connector']['id']]),
      );
      expect(
        () => replay.accept(
          1,
          2001,
          10002.toRadixString(16).padLeft(32, '0'),
          'ef' * 32,
        ),
        code('idempotency_conflict'),
      );
      final rotated = ReplayState.fromJson(replay.rotated(2).toJson());
      expect(
        () => rotated.accept(
          2,
          1,
          10002.toRadixString(16).padLeft(32, '0'),
          'ef' * 32,
        ),
        code('idempotency_conflict'),
      );
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );

  test('packed lifetime receipts preserve counters beyond 32 bits', () {
    final replay = ReplayState(epoch: 0x100000001)..through = 9007199254740990;
    replay.accept(0x100000001, 9007199254740991, 'ab' * 16, 'cd' * 32);
    final restored = ReplayState.fromJson(replay.toJson());
    expect(restored.toJson(compact: false), replay.toJson(compact: false));
    expect(
      restored.accept(0x100000001, 9007199254740991, 'ab' * 16, 'cd' * 32),
      'duplicate',
    );
  });

  test('uncompactable state blocks visibly and logs only sizes', () async {
    final c = await client();
    await c.installList(list, list['body']['owner_key']);
    final before = await const FlutterSecureStorage().readAll();
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final failures = <ProtocolStateLimitException?>[];
    final subscription = store().failures.listen(failures.add);
    addTearDown(subscription.cancel);
    final otherFailures = <ProtocolStateLimitException?>[];
    final other = SecureProtocolStore.watchFailures(
      LocalDataIdentity.authenticated('another-account'),
      'gw-vector',
    ).listen(otherFailures.add);
    addTearDown(other.cancel);
    await expectLater(
      store().transaction((s) async {
        s['unacknowledgedCanary'] = 'PRIVATE-CONTENT-' * 650000;
      }),
      throwsA(isA<ProtocolStateLimitException>()),
    );
    await pumpEventQueue();
    expect(failures.last?.errorCode, 'e2e_state_full');
    expect(otherFailures, [null]);
    expect(
      await const FlutterSecureStorage().readAll(),
      before,
      reason: 'A refused transaction never truncates unrecoverable work',
    );
    final log = logs.singleWhere((l) => l.contains('stage=protocol_state'));
    expect(log, contains('event=api.hermes_connect.degraded'));
    expect(log, contains('errorCode=e2e_state_full'));
    expect(log, contains('outboxBytes='));
    expect(log, contains('streamsBytes='));
    expect(log, contains('inboxBytes='));
    expect(logs.join(), isNot(contains('PRIVATE-CONTENT')));
    await store().transaction((s) async {});
    await pumpEventQueue();
    expect(failures.last, isNull);
  });

  test('broadcast wire survives until every intended recipient ACKs', () async {
    final c = await client();
    await c.installList(list, list['body']['owner_key']);
    await store().transaction((s) async {
      s['outbox'] = [
        {
          'seq': 7,
          'id': '11' * 16,
          'hash': '22' * 32,
          'wire': 'PRIVATE-UNACKED',
          'recipients': ['33' * 16, '44' * 16],
        },
      ];
      s['sentIds'] = ['11' * 16];
      s['acked'] = {'33' * 16: 7, '44' * 16: 6};
    });
    expect((await store().readSnapshot())['outbox'], hasLength(1));
    await store().transaction((s) async => s['acked']['44' * 16] = 7);
    final saved = await store().readSnapshot();
    expect(saved['outbox'], isEmpty);
    expect(saved['sentIds'], isEmpty);
    expect(saved['sendThrough'], 7);
  });

  Future<PairingSession> session({int? now}) async {
    final pair = await Ed25519().newKeyPairFromSeed(
      unhex(f['keys']['devices'][0]['sign_seed']),
    );
    return PairingSession(
      store: store(),
      sign: (bytes) => Ed25519().sign(bytes, keyPair: pair),
      now: () => now ?? p['now'],
    );
  }

  Map<String, dynamic> qr() => {
    for (final k in [
      'v',
      'url',
      'binding',
      'mode',
      'pair_id',
      'issued',
      'expires',
      'connector_id',
      'connector_key_id',
      'connector_sign',
      'connector_enc',
    ])
      k: p['transcript'][k],
    'secret': p['secret'],
  };
  Future<PairingSession> offered() async {
    final s = await session();
    await s.begin(
      canonical(qr()),
      protocolMap(p['transcript']['device']),
      p['transcript']['owner_key'],
      deviceNonce: p['transcript']['device_nonce'],
    );
    return s;
  }

  Map<String, dynamic> challenge() => {
    'transcript': p['transcript'],
    'connector_proof': p['connector_proof'],
    'connector_signature': p['signatures']['connector'],
  };
  test(
    'pairing SAS matches vector and tampered transcript erases secret',
    () async {
      final s = await offered();
      final result = await s.challenge(challenge());
      expect(result['sas'], p['sas']);
      expect(result['proof']['device_signature'], p['signatures']['device']);
      await expectLater(
        s.challenge({
          ...challenge(),
          'transcript': {
            ...protocolMap(p['transcript']),
            'url': 'https://evil.example/',
          },
        }),
        throwsFormatException,
      );
      final state = await store().transaction((s) async => s);
      expect(state.containsKey('pair'), isFalse);
      expect(state['pairs'][0]['state'], 'cancelled');
      await expectLater(offered(), code('pair_used'));
    },
  );
  test('pairing never installs a list before explicit confirmation', () async {
    final s = await offered();
    await s.challenge(challenge());
    final body = {
      ...protocolMap(list['body']),
      'devices': [p['transcript']['device']],
    };
    final owner = await Ed25519().newKeyPairFromSeed(
      unhex(f['keys']['owner_seed']),
    );
    final unsigned = {'body': body, 'signer': 'owner'};
    final committed = {
      ...unsigned,
      'signature': hex(
        (await Ed25519().sign([
          ...domain('device-list'),
          ...canonical(unsigned),
        ], keyPair: owner)).bytes,
      ),
    };
    await expectLater(s.acceptResult(committed), code('pair_used'));
    expect((await store().transaction((s) async => s))['list'], isNull);
    final candidate = {
      'pair_id': p['transcript']['pair_id'],
      'transcript_hash': p['hash'],
      'body': body,
    };
    var ownerSignatures = 0;
    Future<Signature> signOwner(List<int> bytes) async {
      ownerSignatures++;
      return Ed25519().sign(bytes, keyPair: owner);
    }

    await expectLater(
      s.signGenesisCandidate(candidate, signOwner),
      code('pair_used'),
    );
    expect(ownerSignatures, 0);
    await s.confirm();
    await expectLater(
      s.signGenesisCandidate({
        ...candidate,
        'body': {...body, 'epoch': 2},
      }, signOwner),
      throwsFormatException,
    );
    expect(ownerSignatures, 0);
    expect(
      (await s.signGenesisCandidate(candidate, signOwner))['list'],
      committed,
    );
    expect(ownerSignatures, 1);
    await (await session(now: p['transcript']['expires'])).expire();
    await (await session(
      now: p['transcript']['expires'],
    )).acceptResult(committed);
    await (await session()).acceptResult(committed);
    final state = await store().transaction((s) async => s);
    expect(state['list'], committed);
    expect(state.containsKey('pair'), isFalse);
    expect(state['pairs'][0]['state'], 'paired');
    expect(state['pairs'][0]['receipt'], committed);
  });
  test(
    'expiry is durable and destroys the pairing secret before restart',
    () async {
      await offered();
      final expired = await session(now: p['transcript']['expires']);
      await expectLater(expired.hello(), throwsFormatException);
      final state = await store().transaction((s) async => s);
      expect(state.containsKey('pair'), isFalse);
      expect(state['pairs'][0]['state'], 'expired');
      await expectLater(offered(), code('pair_used'));
    },
  );
  test(
    'rendered approval keeps its exact version when live prompt changes',
    () {
      final input = (f['review'] as List).first['input'];
      final shown = ReviewedPrompt(
        protocolMap(input['review']),
        input['version'],
      );
      final live = PromptStore()
        ..publish(protocolMap(input['review']), input['version']);
      live.publish({
        ...protocolMap(input['review']),
        'body': 'changed',
      }, 'ee' * 32);
      final answer = shown.answer('yes', 'answer');
      expect(answer['promptVersion'], input['version']);
      expect(shown.action('yes', 'answer')['promptVersion'], input['version']);
      expect(shown.action('yes', 'answer').containsKey('binding'), isFalse);
      expect(() => live.accept(answer), code('prompt_outdated'));
    },
  );
}

final class _DiscardMailbox implements HermesMailbox {
  @override
  Future<void> publish(List<int> envelope) async {}
}

final class _CutMailbox implements HermesMailbox {
  bool connected = false;
  final published = <List<int>>[];

  @override
  Future<void> publish(List<int> envelope) async {
    if (!connected) throw const SocketException('hosted_socket_cut');
    published.add(List.of(envelope));
  }
}
