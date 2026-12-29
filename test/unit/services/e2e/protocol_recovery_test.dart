// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final f = protocolMap(
    jsonDecode(File('test/fixtures/protocol/e2e-v1.json').readAsStringSync()),
  );
  final list = protocolMap(f['list']);
  final flow = protocolMap(f['recoveryFlow']);
  final frames = (flow['frames'] as List).map(protocolMap).toList();
  final planId = frames.first['body']['plan_id'] as String;
  final owner = list['body']['owner_key'] as String;
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  SecureProtocolStore store({bool authority = false}) => SecureProtocolStore(
    identity: const LocalDataIdentity.guest(),
    binding: 'gw-vector',
    record: authority ? ProtocolRecord.authority : ProtocolRecord.state,
    requireCurrent: () {},
  );
  Future<Signature> sign(List<int> bytes, String seed) async => Ed25519().sign(
    bytes,
    keyPair: await Ed25519().newKeyPairFromSeed(unhex(seed)),
  );
  Future<ProtocolClient> client({
    bool fresh = false,
    BindingKeys? keys,
  }) async => ProtocolClient(
    store: store(),
    endpoint: keys == null
        ? f['keys']['devices'][0]['id']
        : (await keys.publicDevice())['id'],
    recipientKey: keys == null
        ? await HpkeRecipient.fromSeed(
            unhex(
              fresh
                  ? f['newEpoch']['seeds'][0]['seed']
                  : f['keys']['devices'][0]['enc_seed'],
            ),
          )
        : await keys.recipient(),
    keys: keys,
    sign: keys == null
        ? (bytes) => sign(bytes, f['keys']['devices'][0]['sign_seed'])
        : (bytes) => keys.sign(bytes),
    validatePayload: (payload, sender) {},
  );
  Matcher code(String value) =>
      throwsA(isA<FormatException>().having((e) => e.message, 'code', value));
  Future<Map<String, dynamic>> exchange(
    Map<String, dynamic> body, {
    bool owner = false,
  }) async => {
    'body': body,
    'signature': hex(
      (await sign(
        [...domain('recovery-exchange'), ...canonical(body)],
        owner ? f['keys']['owner_seed'] : f['keys']['connector_sign_seed'],
      )).bytes,
    ),
  };
  Future<Map<String, dynamic>> signedList(Map<String, dynamic> body) async {
    final unsigned = {'body': body, 'signer': 'owner'};
    return {
      ...unsigned,
      'signature': hex(
        (await sign([
          ...domain('device-list'),
          ...canonical(unsigned),
        ], f['keys']['owner_seed'])).bytes,
      ),
    };
  }

  test(
    'gap -> owner rotation -> snapshot/history survives each reload',
    () async {
      final c = await client();
      await c.installList(list, owner);
      final connector = list['body']['connector']['id'] as String;
      final template = protocolMap(f['envelopes'][1]['envelope']['header']);
      Future<List<int>> oldWire(int seq) async => canonical(
        await buildEnvelope(
          {
            ...template,
            'seq': seq,
            'id': seq.toRadixString(16).padLeft(32, '0'),
          },
          protocolMap(f['envelopes'][1]['payload']),
          list,
          (bytes) => sign(bytes, f['keys']['connector_sign_seed']),
        ),
      );
      final first = await oldWire(1);
      await c.receive(first);
      for (var i = 2; i <= 9; i++) {
        await c.receive(await oldWire(i));
      }
      final gap = await oldWire(20);
      await expectLater(c.receive(gap), code('sequence_gap'));
      final before = await store().transaction(
        (s) async => jsonEncode(s['streams']),
      );
      expect(
        await c.recovery(protocolMap(flow['hint'])),
        'owner_rotation_requested',
      );
      for (final frame in frames) {
        final reloaded = await client();
        expect(
          await reloaded.receiveRecovery(
            canonical({'type': 'recovery_exchange', 'exchange': frame}),
          ),
          frame['body']['kind'] == 'commit' ? 'committed' : 'staged',
        );
        expect(await reloaded.recoveryExchange(frame), 'duplicate');
        expect(await (await client()).recoveryExchange(frame), 'duplicate');
        if (frame['body']['kind'] != 'commit') {
          expect(
            await store().transaction((s) async => jsonEncode(s['streams'])),
            before,
          );
          expect((await store().transaction((s) async => s))['list'], list);
          await expectLater(reloaded.receive(gap), code('sequence_gap'));
        }
      }
      expect((await c.recoveryFetch(1, planId: planId))['exchanges'], frames);
      expect((await c.recoveryFetch(2))['exchanges'], isEmpty);
      await expectLater(
        c.recoveryFetch(2, planId: planId),
        code('stale_epoch'),
      );
      await expectLater(
        (await client(fresh: true)).receive(gap),
        code('stale_epoch'),
      );
      for (final step in flow['repair']) {
        final wire = canonical(step['envelope']);
        final reloaded = await client(fresh: true);
        expect(await reloaded.receive(wire), step['payload']);
        expect(await reloaded.receive(wire), isNull);
        expect(await (await client(fresh: true)).receive(wire), isNull);
      }
      final state = await store().transaction((s) async => s);
      expect(state['streams'][connector]['through'], 3);
      expect(state['inbox'].skip(9).map((r) => r['payload']['operation']), [
        'membership_result',
        'conversations_result',
        'events_result',
      ]);
      expect(
        state['inbox'].last['payload']['body']['events'][0]['eventId'],
        'original-event',
      );
      expect(state['inbox'].last['payload']['body']['nextCursor'], 77);
      final replay = ReplayState.fromJson(
        protocolMap(state['streams'][connector]),
      );
      final firstHash = hex(await sha256(first));
      expect(
        () => replay.accept(2, 4, '1'.padLeft(32, '0'), firstHash),
        code('idempotency_conflict'),
      );
    },
  );

  test(
    'one predecessor lock blocks another plan and ordinary list install',
    () async {
      final c = await client();
      await c.installList(list, owner);
      await c.recoveryExchange(frames.first);
      await expectLater(
        c.installList(protocolMap(f['revocation']), owner),
        code('revision_conflict'),
      );
      final changed = await exchange({
        ...protocolMap(frames.first['body']),
        'id': 'fa' * 16,
        'plan_id': 'fb' * 16,
        'payload': {
          ...protocolMap(frames.first['body']['payload']),
          'clientActionId': 'fc' * 16,
        },
      });
      await expectLater(
        (await client()).recoveryExchange(changed),
        code('revision_conflict'),
      );
      expect((await c.recoveryFetch(1))['exchanges'], [frames.first]);
    },
  );

  test(
    'cancel is terminal, and new attempt needs fresh plan and action IDs',
    () async {
      final c = await client();
      await c.installList(list, owner);
      await c.recoveryExchange(frames.first);
      final cancel = await exchange({
        ...protocolMap(frames.first['body']),
        'id': 'ed' * 16,
        'sender': 'owner',
        'kind': 'cancel',
        'payload': <String, dynamic>{},
      }, owner: true);
      expect(await c.recoveryExchange(cancel), 'cancelled');
      expect(await (await client()).recoveryExchange(cancel), 'duplicate');
      await expectLater(
        c.recoveryExchange(frames[1]),
        code('revision_conflict'),
      );
      final reusedAction = await exchange({
        ...protocolMap(frames.first['body']),
        'id': 'ea' * 16,
        'plan_id': 'eb' * 16,
      });
      await expectLater(
        c.recoveryExchange(reusedAction),
        code('idempotency_conflict'),
      );
      final next = await exchange({
        ...protocolMap(reusedAction['body']),
        'payload': {
          ...protocolMap(frames.first['body']['payload']),
          'clientActionId': 'ec' * 16,
        },
      });
      expect(await (await client()).recoveryExchange(next), 'staged');
      expect((await c.recoveryFetch(1, planId: planId))['exchanges'], [
        frames.first,
        cancel,
      ]);
      expect((await c.recoveryFetch(1))['exchanges'], [next]);
      expect(await c.recoveryExchange(cancel), 'duplicate');
    },
  );

  test(
    'bounded batch is atomic and reload returns exact terminal frames',
    () async {
      final c = await client();
      await c.installList(list, owner);
      await expectLater(
        c.receiveRecovery(List.filled(66 * 1024 + 1, 0)),
        code('limit_exceeded'),
      );
      await expectLater(
        c.receiveRecoveryBatch(List.filled(1048577, 0)),
        code('limit_exceeded'),
      );
      await expectLater(
        c.receiveRecoveryBatch(
          canonical({
            'type': 'recovery_batch',
            'exchanges': List.filled(36, frames.first),
          }),
        ),
        code('limit_exceeded'),
      );
      await expectLater(
        c.receiveRecoveryBatch(
          canonical({
            'type': 'recovery_batch',
            'exchanges': [frames.first, frames.last],
          }),
        ),
        code('revision_conflict'),
      );
      expect((await c.recoveryFetch(1))['exchanges'], isEmpty);
      final batch = canonical({'type': 'recovery_batch', 'exchanges': frames});
      expect(await c.receiveRecoveryBatch(batch), [
        'staged',
        'staged',
        'staged',
        'staged',
        'committed',
      ]);
      expect(
        await (await client()).receiveRecoveryBatch(batch),
        List.filled(5, 'duplicate'),
      );
      expect((await c.recoveryFetch(1, planId: planId))['exchanges'], frames);
    },
  );

  test('approval marks the first answer and preserves that fact on reload', () {
    final x = (f['review'] as List).first['input'];
    final p = PromptStore()..publish(protocolMap(x['review']), x['version']);
    final answer = protocolMap(x['answer']);
    expect(p.accept(answer), 'accepted');
    expect(() => p.accept(answer), code('prompt_outdated'));
    final loaded = PromptStore.fromJson(
      protocolMap(jsonDecode(jsonEncode(p.toJson()))),
    );
    loaded.publish(protocolMap(x['review']), x['version']);
    expect(() => loaded.accept(answer), code('prompt_outdated'));
    expect(
      () => loaded.accept({...answer, 'answerId': 'other'}),
      code('prompt_outdated'),
    );
  });

  test(
    'own proposal persists its key; owner commit activates it after reload',
    () async {
      final authority = BindingKeys(store(authority: true));
      final device = await authority.create(admin: true);
      final oldRecipient = await authority.recipient();
      final genesis = await signedList({
        ...protocolMap(list['body']),
        'devices': [device],
      });
      final c = await client(keys: authority);
      await c.installList(genesis, owner);
      final previous = hex(await sha256(canonical(genesis)));
      final plan = await exchange({
        ...protocolMap(frames.first['body']),
        'list_hash': previous,
        'payload': {
          ...protocolMap(frames.first['body']['payload']),
          'previous': previous,
          'remove': <String>[],
        },
      });
      await c.recoveryExchange(plan);
      final proposed = await c.proposeRecovery(planId);
      final reloadedKeys = BindingKeys(store(authority: true));
      final reloaded = await client(keys: reloadedKeys);
      expect(await reloaded.proposeRecovery(planId), proposed);
      final staged = await store(
        authority: true,
      ).transaction((s) async => s['staged']);
      expect(staged['proposal'], proposed['body']['payload']);
      expect((await authority.publicDevice())['key_id'], device['key_id']);
      final q = protocolMap(proposed['body']['payload']['body']);
      final connectorQ = {
        'plan_id': planId,
        'binding': 'gw-vector',
        'next_epoch': 2,
        'previous': previous,
        'endpoint_id': list['body']['connector']['id'],
        'key_id': 'ae' * 16,
        'enc_key': f['revocation']['body']['connector']['enc_key'],
      };
      final connectorProposal = {
        'body': connectorQ,
        'signature': hex(
          (await sign([
            ...domain('key-proposal'),
            ...canonical(connectorQ),
          ], f['keys']['connector_sign_seed'])).bytes,
        ),
      };
      await reloaded.recoveryExchange(
        await exchange({
          ...protocolMap(plan['body']),
          'id': 'ad' * 16,
          'kind': 'proposal',
          'payload': connectorProposal,
        }),
      );
      final rotated = await signedList({
        ...protocolMap(genesis['body']),
        'epoch': 2,
        'previous': previous,
        'connector': {
          ...protocolMap(genesis['body']['connector']),
          'key_id': connectorQ['key_id'],
          'enc_key': connectorQ['enc_key'],
        },
        'devices': [
          {...device, 'key_id': q['key_id'], 'enc_key': q['enc_key']},
        ],
      });
      final commit = await exchange({
        ...protocolMap(plan['body']),
        'id': 'ac' * 16,
        'sender': 'owner',
        'kind': 'commit',
        'payload': rotated,
      }, owner: true);
      // Model a crash after the list commit but before the authority write.
      expect(await (await client()).recoveryExchange(commit), 'committed');
      expect((await authority.publicDevice())['key_id'], device['key_id']);
      final repair = protocolMap(flow['repair'][1]['payload']);
      final envelope = await buildEnvelope(
        {
          ...protocolMap(flow['repair'][1]['envelope']['header']),
          'seq': 1,
          'recipients': [
            {'id': device['id'], 'key_id': q['key_id']},
          ],
        },
        repair,
        rotated,
        (bytes) => sign(bytes, f['keys']['connector_sign_seed']),
      );
      expect(await c.receive(canonical(envelope)), repair);
      expect((await authority.publicDevice())['key_id'], q['key_id']);
      expect(
        await store(authority: true).transaction((s) async => s['staged']),
        isNull,
      );
      expect(await reloaded.recoveryExchange(commit), 'duplicate');
      await expectLater(
        openEnvelope(envelope, device['id'], oldRecipient, rotated),
        throwsFormatException,
      );
      expect(
        await (await client(keys: reloadedKeys)).receive(canonical(envelope)),
        isNull,
      );
    },
  );

  test(
    'cancel erases staged key; old cancel retry cannot erase the next key',
    () async {
      final authority = BindingKeys(store(authority: true));
      final device = await authority.create();
      final genesis = await signedList({
        ...protocolMap(list['body']),
        'devices': [device],
      });
      final c = await client(keys: authority);
      await c.installList(genesis, owner);
      final previous = hex(await sha256(canonical(genesis)));
      final plan = await exchange({
        ...protocolMap(frames.first['body']),
        'list_hash': previous,
        'payload': {
          ...protocolMap(frames.first['body']['payload']),
          'previous': previous,
          'remove': <String>[],
        },
      });
      await c.recoveryExchange(plan);
      await c.proposeRecovery(planId);
      final cancel = await exchange({
        ...protocolMap(plan['body']),
        'sender': 'owner',
        'id': 'ab' * 16,
        'kind': 'cancel',
        'payload': <String, dynamic>{},
      }, owner: true);
      expect(await c.recoveryExchange(cancel), 'cancelled');
      expect(
        await store(authority: true).transaction((s) async => s['staged']),
        isNull,
      );
      final nextId = 'aa' * 16;
      final next = await exchange({
        ...protocolMap(plan['body']),
        'plan_id': nextId,
        'id': 'a9' * 16,
        'payload': {
          ...protocolMap(plan['body']['payload']),
          'clientActionId': 'a8' * 16,
        },
      });
      await c.recoveryExchange(next);
      final proposal = await c.proposeRecovery(nextId);
      expect(
        await (await client(keys: authority)).recoveryExchange(cancel),
        'duplicate',
      );
      expect(await c.proposeRecovery(nextId), proposal);
      expect(
        (await store(
          authority: true,
        ).transaction((s) async => s['staged']))['proposal'],
        proposal['body']['payload'],
      );
    },
  );
}
