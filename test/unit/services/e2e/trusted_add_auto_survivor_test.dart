// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/e2e/add_code_wire.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/protocol/trusted_add_auto.dart';
import 'package:unboundchat/services/e2e/trusted_add_auto_survivor.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final v = protocolMap(
    jsonDecode(
      File('protocol/vectors/trusted-add-auto-v1-r7.json').readAsStringSync(),
    ),
  );
  final frozen = protocolMap(
    jsonDecode(File('protocol/vectors/e2e-v1.json').readAsStringSync()),
  );
  Map<String, dynamic> copy(dynamic value) =>
      protocolMap(jsonDecode(jsonEncode(value)));
  late SecureProtocolStore store;
  late BindingKeys keys;
  late List<String> logs;
  final id = v['start']['body']['plan_id'] as String;
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    await SecureProtocolStore.wipeIdentity(
      const LocalDataIdentity.guest(),
      const FlutterSecureStorage(),
    );
    store = SecureProtocolStore(
      identity: const LocalDataIdentity.guest(),
      binding: 'gw-vector',
      requireCurrent: () {},
    );
    keys = BindingKeys(store.related(ProtocolRecord.authority));
    final before = (v['predecessor']['body']['devices'] as List).singleWhere(
      (d) => d['id'] == v['requester'],
    );
    final seed = (frozen['keys']['devices'] as List).singleWhere(
      (d) => d['id'] == before['id'],
    );
    await keys.store.transaction(
      (s) async => s.addAll({
        'signing': base64Encode(unhex(seed['sign_seed'])),
        'encryption': base64Encode(unhex(seed['enc_seed'])),
        'endpoint': before['id'],
        'keyId': before['key_id'],
        'admin': before['admin'],
      }),
    );
    await store.transaction((s) async {
      await pinDeviceList(
        s,
        copy(v['predecessor']),
        v['predecessor']['body']['owner_key'],
      );
      s['r7Negotiated'] = {'list_hash': s['listHash']};
    });
    await saveAddAutoPlanStart(store, copy(v['start']));
    final next = (v['successor']['body']['devices'] as List).singleWhere(
      (d) => d['id'] == before['id'],
    );
    final body = {
      'plan_id': id,
      'binding': store.binding,
      'next_epoch': 2,
      'previous': await TrustedAddAuto.hash(v['predecessor']),
      'endpoint_id': before['id'],
      'key_id': next['key_id'],
      'enc_key': next['enc_key'],
    };
    final proposal = {
      'body': body,
      'signature': hex(
        (await keys.sign([
          ...domain('key-proposal'),
          ...canonical(body),
        ])).bytes,
      ),
    };
    // Public fixture generator rotates the first survivor using seed 161.
    await keys.store.transaction(
      (s) async => s['staged'] = {
        'seed': base64Encode(List.filled(32, 161)),
        'keyId': next['key_id'],
        'proposal': proposal,
      },
    );
    await keys.proposeRotation(
      id,
      2,
      body['previous'] as String,
      retainAddCodeEvidence: true,
    );
    await store.transaction((s) async {
      s['r7Survivors'][id]['proposal'] = proposal;
      s['r7Survivors'][id]['state'] = 'staging';
      s['normalProposal'] = id;
      s['deviceChange'] = {'planId': id};
    });
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);

  Future<Map<String, dynamic>> reply(
    Map<String, dynamic> request, {
    required bool commit,
    bool wrongStart = false,
    bool plaintext = false,
  }) async {
    final body = copy(v['evidence_result']['body']);
    body['request'] = request['body'];
    if (!commit) {
      body['state'] = 'noncommitted';
      for (final key in [
        'acceptance',
        'approval',
        'plan',
        'list',
        'receipt',
        'label',
        'metadata',
        'event',
      ]) {
        body[key] = null;
      }
      final terminal = copy(v['terminal']['body']);
      if (wrongStart) terminal['plans'][0]['plan_start_hash'] = 'ff' * 32;
      body['terminal'] = await TrustedAddAuto.signMessage(
        'terminal-receipt',
        terminal,
        unhex(v['seeds']['connector']),
      );
    }
    final result = await TrustedAddAuto.signMessage(
      'evidence-result',
      body,
      unhex(v['seeds']['connector']),
    );
    if (plaintext) return result;
    final recipient = await keys.addCodeEvidenceRecipient(
      id,
      request['body']['recipient'] as String,
    );
    final context = await TrustedAddAuto.evidenceHpkeContext(request);
    final sealed = await hpkeSeal(
      recipient.publicKey,
      context['info']!,
      context['aad']!,
      padAddCode(result, 32768),
    );
    return {
      'type': 'add_auto_evidence_result',
      'request_id': request['body']['request_id'],
      'enc': hex(sealed.enc),
      'ciphertext': hex(sealed.ct),
    };
  }

  for (final commit in [false, true]) {
    test(
      'separate runtime survivors share one saved evidence request commit=$commit',
      () async {
        final entered = Completer<void>(), release = Completer<void>();
        var reads = 0;
        final survivor = TrustedAddAutoSurvivor(
          store: store,
          keys: keys,
          fetch: (request) async {
            reads++;
            if (!entered.isCompleted) entered.complete();
            await release.future;
            return reply(request, commit: commit);
          },
        );
        final first = survivor.reconcile();
        await entered.future;
        var secondCompleted = false;
        final second = TrustedAddAutoSurvivor(
          store: store,
          keys: keys,
          fetch: survivor.fetch,
        ).reconcile().then((_) => secondCompleted = true);
        await Future<void>.delayed(Duration.zero);
        expect(
          secondCompleted,
          false,
          reason: 'both callers must await saved terminalization',
        );
        release.complete();
        await Future.wait([first, second]);
        expect(reads, 1);
        expect(
          (await store.readSnapshot())['r7Survivors'][id]['state'],
          commit ? 'committed' : 'terminal',
        );
      },
    );
  }
  for (final commit in [false, true]) {
    test(
      'survivor rollback recovery verifies and settles commit=$commit',
      () async {
        var reads = 0;
        Future<Map<String, dynamic>> fetch(Map<String, dynamic> request) {
          reads++;
          expect(request['body']['device_id'], v['requester']);
          expect(request['body']['recipient'], 'proposal');
          return reply(request, commit: commit);
        }

        final original = await keys.publicDevice();
        await store.transaction((s) async {
          s.remove('r7Negotiated');
          s['addAuto'] = {
            'group': v['ticket']['group_id'],
            'creationDisabled': true,
          };
        });
        await TrustedAddAutoSurvivor(
          store: store,
          keys: keys,
          fetch: fetch,
        ).reconcile();
        final state = await store.readSnapshot();
        expect(
          state['r7Survivors'][id]['state'],
          commit ? 'committed' : 'terminal',
        );
        expect((await keys.store.readSnapshot())['staged'], isNull);
        if (commit) {
          expect(state['listHash'], await TrustedAddAuto.hash(v['successor']));
          expect(
            (await keys.publicDevice())['key_id'],
            isNot(original['key_id']),
          );
        } else {
          expect(await keys.publicDevice(), original);
          expect(
            (await keys.store.readSnapshot())['addCodeEvidenceKeys'][id],
            isNull,
          );
          expect(state['normalProposal'], isNull);
          expect(state['deviceChange'], isNull);
        }
        await TrustedAddAutoSurvivor(
          store: store.related(ProtocolRecord.state),
          keys: BindingKeys(keys.store.related(ProtocolRecord.authority)),
          fetch: fetch,
        ).reconcile();
        expect(reads, 1);
        expect(logs.join(), contains('event=add_auto.install.ok'));
        expect(logs.join(), isNot(contains(v['code'])));
        expect(logs.join(), isNot(contains(v['label']['body']['name'])));
      },
    );
  }
  for (final boundary in [
    'private_activation',
    'committed_receipt',
    'cleanup_intent',
    'private_erasure',
    'evidence_erasure',
    'terminal_receipt',
  ]) {
    for (final persist in [false, true]) {
      test(
        'survivor native interruption $boundary persisted=$persist',
        () async {
          final commit = {
            'private_activation',
            'committed_receipt',
          }.contains(boundary);
          Map<String, dynamic>? request;
          TrustedAddAutoSurvivor actor() => TrustedAddAutoSurvivor(
            store: store.related(ProtocolRecord.state),
            keys: BindingKeys(keys.store.related(ProtocolRecord.authority)),
            fetch: (signed) async {
              request = signed;
              throw StateError('synthetic_unknown_read');
            },
          );
          await expectLater(actor().reconcile(), throwsStateError);
          final result = await reply(request!, commit: commit, plaintext: true);
          final values = _SurvivorInterruptedValues(
            await const FlutterSecureStorage().readAll(),
            persist: persist,
            matches: (key, value) {
              final state = protocolMap(jsonDecode(value));
              if (key.endsWith('.state')) {
                final row = state['r7Survivors']?[id];
                return switch (boundary) {
                  'committed_receipt' => row?['state'] == 'committed',
                  'cleanup_intent' => row?['state'] == 'cleanup',
                  'terminal_receipt' => row?['state'] == 'terminal',
                  _ => false,
                };
              }
              if (!key.endsWith('.authority')) return false;
              return switch (boundary) {
                'private_activation' =>
                  state['keyId'] !=
                      v['predecessor']['body']['devices'][0]['key_id'],
                'private_erasure' => state['staged'] == null,
                'evidence_erasure' => state['addCodeEvidenceKeys']?[id] == null,
                _ => false,
              };
            },
          );
          FlutterSecureStorage.setMockInitialValues(values);
          await expectLater(actor().apply(id, result), throwsStateError);
          expect(values.interrupted, true);
          expect(logs.join(), contains('errorCode=local_store_failed'));
          // Replay is the saved signed observation, without another network
          // request, new proposal, nonce or private key generation.
          await actor().apply(id, result);
          final state = await store.readSnapshot();
          expect(
            state['r7Survivors'][id]['state'],
            commit ? 'committed' : 'terminal',
          );
          final authority = await keys.store.readSnapshot();
          expect(authority['staged'], isNull);
          expect(
            state['listHash'],
            await TrustedAddAuto.hash(v[commit ? 'successor' : 'predecessor']),
          );
          if (commit) {
            expect(
              (await keys.publicDevice())['key_id'],
              v['successor']['body']['devices'][0]['key_id'],
            );
          } else {
            expect(authority['addCodeEvidenceKeys']?[id], isNull);
          }
        },
      );
    }
  }
  test('wrong terminal plan-start cannot erase a staged private key', () async {
    final before = await keys.store.readSnapshot();
    await expectLater(
      TrustedAddAutoSurvivor(
        store: store,
        keys: keys,
        fetch: (request) => reply(request, commit: false, wrongStart: true),
      ).reconcile(),
      throwsFormatException,
    );
    expect((await keys.store.readSnapshot())['staged'], before['staged']);
    expect((await store.readSnapshot())['r7Survivors'][id]['state'], 'staging');
    expect(logs.join(), contains('event=add_auto.install.blocked'));
    expect(logs.join(), contains('errorCode=scope_mismatch'));
  });
}

final class _SurvivorInterruptedValues extends MapBase<String, String> {
  _SurvivorInterruptedValues(
    this.saved, {
    required this.persist,
    required this.matches,
  });
  final Map<String, String> saved;
  final bool persist;
  final bool Function(String, String) matches;
  bool interrupted = false;
  @override
  String? operator [](Object? key) => saved[key];
  @override
  void operator []=(String key, String value) {
    if (!interrupted && matches(key, value)) {
      interrupted = true;
      if (persist) saved[key] = value;
      throw StateError('synthetic_survivor_ack_lost');
    }
    saved[key] = value;
  }

  @override
  Iterable<String> get keys => saved.keys;
  @override
  void clear() => saved.clear();
  @override
  String? remove(Object? key) => saved.remove(key);
}
