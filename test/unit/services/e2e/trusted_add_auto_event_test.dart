// SPDX-License-Identifier: MIT
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/trusted_add_auto_event.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_payload.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final v = protocolMap(
    jsonDecode(
      File(
        'protocol/vectors/trusted-add-auto-v1-r7-adapter.json',
      ).readAsStringSync(),
    ),
  );
  final crypto = protocolMap(
    jsonDecode(
      File('protocol/vectors/trusted-add-auto-v1-r7.json').readAsStringSync(),
    ),
  );
  Map<String, dynamic> copy(dynamic x) =>
      protocolMap(jsonDecode(jsonEncode(x)));
  final app = copy(v['device_added_delivery']['app']);
  Future<bool> receive(Map<String, dynamic> state, Map<String, dynamic> p) =>
      TrustedAddAutoEvent.receive(
        state,
        p,
        sender: crypto['predecessor']['body']['connector']['id'],
        endpoint: crypto['requester'],
      );
  Future<Map<String, dynamic>> state() async {
    final s = <String, dynamic>{'v': 1};
    await pinDeviceList(
      s,
      copy(crypto['predecessor']),
      crypto['predecessor']['body']['owner_key'],
    );
    await pinDeviceList(
      s,
      copy(crypto['successor']),
      crypto['predecessor']['body']['owner_key'],
    );
    s['r7AcceptedIdentity'] = {
      'endpoint': crypto['requester'],
      'sign_key': (crypto['predecessor']['body']['devices'] as List)
          .singleWhere((d) => d['id'] == crypto['requester'])['sign_key'],
    };
    s['r7VerifiedLists'] = [
      copy(crypto['predecessor']),
      copy(crypto['successor']),
    ];
    return s;
  }

  test(
    'verified event projects once, restart and receipt-first share dedup',
    () async {
      final s = await state();
      expect(await receive(s, app), isTrue);
      final restored = copy(s);
      expect(await receive(restored, app), isFalse);
      final before = await state();
      await TrustedAddAutoEvent.project(
        before,
        copy(app['body']),
        ordinary: false,
      );
      expect(await receive(before, app), isFalse);
      expect(jsonEncode(before), jsonEncode(s));
    },
  );
  for (final negative in v['device_added_negatives']) {
    test('shared event negative ${negative['id']} cannot project', () async {
      final s = await state();
      final before = canonicalString(s), bad = copy(app);
      dynamic target = bad;
      final path = negative['path'] as List;
      for (final k in path.take(path.length - 1)) {
        target = target[k];
      }
      target[path.last] = negative['value'];
      await expectLater(receive(s, bad), throwsFormatException);
      expect(canonicalString(s), before);
    });
  }
  test(
    'changed logical body conflicts and event never changes membership',
    () async {
      final s = await state();
      final head = s['listHash'];
      expect(await receive(s, app), isTrue);
      expect(s['listHash'], head);
      final bad = copy(app)..['request_id'] = 'aa' * 16;
      expect(await receive(s, bad), isFalse);
      final noChain = await state();
      noChain['r7VerifiedLists'] = [];
      await expectLater(receive(noChain, app), throwsFormatException);
    },
  );
  test(
    'a generic capability flag cannot authorize another signing identity',
    () async {
      final s = await state();
      s['r7AcceptedIdentity'] = {
        'endpoint': crypto['requester'],
        'sign_key': '00' * 32,
      };
      await expectLater(receive(s, app), throwsFormatException);
      s['r7AcceptedIdentity'] = true;
      await expectLater(receive(s, app), throwsFormatException);
    },
  );
  for (final batched in [false, true]) {
    test(
      'ordinary event commits projection and receipt together before ACK (batch=$batched)',
      () async {
        FlutterSecureStorage.setMockInitialValues({});
        await SecureProtocolStore.wipeIdentity(
          const LocalDataIdentity.guest(),
          const FlutterSecureStorage(),
        );
        final store = SecureProtocolStore(
          identity: const LocalDataIdentity.guest(),
          binding: 'gw-vector',
          requireCurrent: () {},
        );
        await store.transaction((s) async => s.addAll(await state()));
        final delivery = v['device_added_delivery'];
        final recipient = delivery['recipients'][0];
        // The normative envelope follows two already admitted ordinary envelopes.
        await store.transaction((s) async {
          final stream = ReplayState(epoch: 2)
            ..accept(2, 1, '01' * 16, '01' * 32)
            ..accept(2, 2, '02' * 16, '02' * 32);
          s['streams'] = {
            crypto['predecessor']['body']['connector']['id']: stream.toJson(),
          };
        });
        final client = ProtocolClient(
          store: store,
          endpoint: recipient['id'],
          recipientKey: await HpkeRecipient.fromSeed(unhex(recipient['seed'])),
          sign: (_) => throw StateError('receive must not sign'),
          validatePayload: (p, sender) => validateHermesE2ePayload(
            p,
            sender: sender,
            endpoint: recipient['id'],
            connector: crypto['predecessor']['body']['connector']['id'],
            binding: 'gw-vector',
          ),
        );
        Future<Map<String, dynamic>?> admit(List<int> wire) async => batched
            ? (await client.receiveBatch([wire])).single
            : client.receive(wire);
        final wire = canonical(delivery['envelope']);
        await store.transaction((s) async => s.remove('r7VerifiedLists'));
        await expectLater(admit(wire), throwsFormatException);
        expect((await store.readSnapshot())['pendingAck'], isNull);
        final pinned = (await store.readSnapshot())['listHash'];
        await expectLater(
          client.saveListHistory([copy(crypto['successor'])]),
          throwsFormatException,
        );
        expect((await store.readSnapshot())['listHash'], pinned);
        await client.saveListHistory([
          copy(crypto['predecessor']),
          copy(crypto['successor']),
        ]);
        expect(await admit(wire), app);
        final saved = await store.readSnapshot();
        expect(
          saved['r7DeviceMetadata'][crypto['device']['id']],
          crypto['metadata'],
        );
        expect(
          saved['pendingAck']['through'],
          delivery['envelope']['header']['seq'],
        );
        expect(await admit(wire), isNull);
        final before = jsonEncode(await store.readSnapshot());
        final invalid = copy(app);
        invalid['body']['metadata']['signature'] = '00' * 64;
        final header = copy(delivery['envelope']['header']);
        header['seq'] = (header['seq'] as int) + 1;
        header['id'] = 'ed' * 16;
        final key = await Ed25519().newKeyPairFromSeed(
          unhex(crypto['seeds']['connector']),
        );
        final bad = canonical(
          await buildEnvelope(
            header,
            invalid,
            copy(crypto['successor']),
            (bytes) => Ed25519().sign(bytes, keyPair: key),
          ),
        );
        header['id'] = 'ec' * 16;
        final retry = canonical(
          await buildEnvelope(
            header,
            app,
            copy(crypto['successor']),
            (bytes) => Ed25519().sign(bytes, keyPair: key),
          ),
        );
        key.destroy();
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        try {
          if (batched) {
            await expectLater(
              client.receiveBatch([retry, bad]),
              throwsFormatException,
            );
            expect(jsonEncode(await store.readSnapshot()), before);
            expect(logs.join('\n'), contains('event=add_auto.notice.blocked'));
            expect(
              logs.join('\n'),
              isNot(contains('event=add_auto.notice.ok')),
            );
            logs.clear();
          }
          await expectLater(admit(bad), throwsFormatException);
          expect(jsonEncode(await store.readSnapshot()), before);
          expect(logs.join('\n'), contains('event=add_auto.notice.blocked'));
          expect(
            logs.join('\n'),
            isNot(contains(crypto['label']['body']['name'])),
          );
          logs.clear();
          final values = _FailingCommit(
            await const FlutterSecureStorage().readAll(),
          );
          FlutterSecureStorage.setMockInitialValues(values);
          await expectLater(admit(retry), throwsStateError);
          expect(jsonEncode(await store.readSnapshot()), before);
          expect(logs.join('\n'), contains('event=add_auto.notice.blocked'));
          expect(logs.join('\n'), contains('errorCode=local_store_failed'));
          expect(logs.join('\n'), isNot(contains('event=add_auto.notice.ok')));
          expect(await admit(retry), app);
        } finally {
          AppLogger.instance.clearSessionSink();
        }
      },
    );
  }
  test(
    'new r7 routes require configuration and current-head negotiation',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      await SecureProtocolStore.wipeIdentity(
        const LocalDataIdentity.guest(),
        const FlutterSecureStorage(),
      );
      final store = SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: 'gw-vector',
        requireCurrent: () {},
      );
      await store.transaction((s) async => s.addAll(await state()));
      final recipient = v['device_added_delivery']['recipients'][0];
      await store.transaction((s) async => s.remove('r7AcceptedIdentity'));
      final key = await Ed25519().newKeyPairFromSeed(
        unhex(crypto['seeds']['survivor']),
      );
      final recipientKey = await HpkeRecipient.fromSeed(
        unhex(recipient['seed']),
      );
      ProtocolClient makeClient(bool enabled) => ProtocolClient(
        store: store,
        endpoint: recipient['id'],
        recipientKey: recipientKey,
        sign: (bytes) => Ed25519().sign(bytes, keyPair: key),
        addAutoEnabled: enabled,
        validatePayload: (p, sender) => validateHermesE2ePayload(
          p,
          sender: sender,
          endpoint: recipient['id'],
          connector: crypto['predecessor']['body']['connector']['id'],
          binding: 'gw-vector',
          addAutoEnabled: true,
        ),
      );
      final client = makeClient(false);
      final offer = copy((v['apps'] as List).first['value']);
      offer.addAll({
        'kind': 'app_v3',
        'request_id': 'dc' * 16,
        'scope': {
          'deviceId': 'aaaaaaaa-aaaa-4aaa-aaaa-aaaaaaaaaaaa',
          'deviceGeneration': 'bbbbbbbb-bbbb-4bbb-bbbb-bbbbbbbbbbbb',
          'capabilityRevision': 1,
        },
        'preview': null,
      });
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      try {
        makeClient(false);
        expect(logs.join('\n'), contains('phase=configured count=0'));
        logs.clear();
        makeClient(true);
        expect(logs.join('\n'), contains('phase=configured count=1'));
        logs.clear();
        await expectLater(client.queue(offer, now: 1), throwsFormatException);
        expect(logs.join('\n'), contains('event=add_auto.negotiate.blocked'));
        expect(logs.join('\n'), contains('errorCode=upgrade_required'));
        expect((await store.readSnapshot())['sendThrough'], 0);
        for (final operation in [
          'trusted_add_auto_authorization_get',
          'trusted_add_auto_cancel',
        ]) {
          final request = copy(offer)
            ..['operation'] = operation
            ..['body'] = copy(
              (v['apps'] as List).firstWhere(
                (row) => row['value']['operation'] == operation,
              )['value']['body'],
            );
          await expectLater(
            client.queue(request, now: 1),
            throwsFormatException,
          );
        }
        expect(logs.join('\n'), contains('errorCode=intent_invalidated'));
        final malformed = copy(offer)
          ..['operation'] = 'protocol'
          ..['body'] = 'malformed';
        await expectLater(
          () => client.queue(malformed, now: 1),
          throwsFormatException,
        );
        final configured = makeClient(true);
        await expectLater(
          configured.queue(offer, now: 1),
          throwsFormatException,
        );
        final negotiation = copy(offer)
          ..['operation'] = 'protocol'
          ..['request_id'] = 'dd' * 16
          ..['body'] = {
            'maxVersion': 3,
            'accept': ['trusted_add_auto_v1_r7'],
          };
        await expectLater(
          client.queue(negotiation, now: 1),
          throwsFormatException,
        );
        expect((await store.readSnapshot())['r7AcceptedIdentity'], isNull);
        FlutterSecureStorage.setMockInitialValues(
          _FailingCommit(await const FlutterSecureStorage().readAll()),
        );
        logs.clear();
        await expectLater(
          configured.queue(negotiation, now: 1),
          throwsStateError,
        );
        expect((await store.readSnapshot())['r7AcceptedIdentity'], isNull);
        expect(logs.join('\n'), contains('errorCode=local_store_failed'));
        expect(logs.join('\n'), isNot(contains('event=add_auto.negotiate.ok')));
        // First opt-in requires the creation switch; saved decoder rights survive rollback.
        await configured.queue(negotiation, now: 1);
        await client.queue(negotiation, now: 1);
        final accepted = (await store.readSnapshot())['r7AcceptedIdentity'];
        expect(accepted['endpoint'], recipient['id']);
        expect(accepted['sign_key'], hex((await key.extractPublicKey()).bytes));
        await expectLater(
          configured.queue(offer, now: 1),
          throwsFormatException,
        );
        final connectorKey = await Ed25519().newKeyPairFromSeed(
          unhex(crypto['seeds']['connector']),
        );
        try {
          final header = copy(v['device_added_delivery']['envelope']['header'])
            ..['seq'] = 1
            ..['id'] = 'ee' * 16;
          final reply = {
            'kind': 'app_v3',
            'operation': 'protocol_result',
            'request_id': negotiation['request_id'],
            'scope': null,
            'body': {
              'protocolVersion': 3,
              'capabilities': [
                'typed_text_actions',
                'typed_text_events',
                'history_gaps',
                'conversation_threads',
                'trusted_add_auto_v1_r7',
              ],
              'actions': ['send_text'],
              'eventTypes': ['message_created', 'message_edited'],
            },
            'preview': null,
          };
          final stale = copy(reply)..['request_id'] = 'da' * 16;
          await configured.receive(
            canonical(
              await buildEnvelope(
                header,
                stale,
                copy(crypto['successor']),
                (bytes) => Ed25519().sign(bytes, keyPair: connectorKey),
              ),
            ),
          );
          await expectLater(
            configured.queue(offer, now: 1),
            throwsFormatException,
          );
          header['seq'] = 2;
          header['id'] = 'ed' * 16;
          await configured.receive(
            canonical(
              await buildEnvelope(
                header,
                reply,
                copy(crypto['successor']),
                (bytes) => Ed25519().sign(bytes, keyPair: connectorKey),
              ),
            ),
          );
          final wire = await makeClient(true).queue(offer, now: 1);
          expect(await makeClient(false).queue(offer, now: 1), wire);
          final withdrawal = copy(negotiation)
            ..['request_id'] = 'df' * 16
            ..['body']['accept'] = [];
          await configured.queue(withdrawal, now: 1);
          expect((await store.readSnapshot())['r7AcceptedIdentity'], accepted);
          final freshOffer = copy(offer)..['request_id'] = 'db' * 16;
          await expectLater(
            configured.queue(freshOffer, now: 1),
            throwsFormatException,
          );
          await store.transaction((s) async {
            s['addAuto'] = {
              'owner': true,
              'group': offer['body']['request']['body']['group_id'],
              'creation': offer['body'],
              'generation': 1,
              'intent': 1,
              'fence': null,
            };
          });
          final read = copy(offer)
            ..['operation'] = 'trusted_add_auto_authorization_get'
            ..['request_id'] = 'd8' * 16
            ..['body'] = copy(
              (v['apps'] as List).firstWhere(
                (row) =>
                    row['value']['operation'] ==
                    'trusted_add_auto_authorization_get',
              )['value']['body'],
            );
          await makeClient(false).queue(read, now: 1);
          await store.transaction((s) async {
            s['addAuto']['generation'] = 2;
            s['addAuto']['intent'] = null;
            s['addAuto']['fence'] = 'user_cancelled';
          });
          final cancel = copy(offer)
            ..['operation'] = 'trusted_add_auto_cancel'
            ..['request_id'] = 'd9' * 16
            ..['body'] = copy(
              (v['apps'] as List).firstWhere(
                (row) => row['value']['operation'] == 'trusted_add_auto_cancel',
              )['value']['body'],
            );
          await makeClient(false).queue(cancel, now: 1);
          await expectLater(
            () => makeClient(false).queue(read, now: 1),
            throwsFormatException,
          );
        } finally {
          connectorKey.destroy();
        }
      } finally {
        key.destroy();
        AppLogger.instance.clearSessionSink();
      }
    },
  );
}

final class _FailingCommit extends MapBase<String, String> {
  _FailingCommit(this.valuesByKey);
  final Map<String, String> valuesByKey;
  bool fail = true;
  @override
  String? operator [](Object? key) => valuesByKey[key];
  @override
  void operator []=(String key, String value) {
    if (fail && key.endsWith('.state')) {
      fail = false;
      throw StateError('synthetic_commit_interruption');
    }
    valuesByKey[key] = value;
  }

  @override
  Iterable<String> get keys => valuesByKey.keys;
  @override
  void clear() => valuesByKey.clear();
  @override
  String? remove(Object? key) => valuesByKey.remove(key);
}
