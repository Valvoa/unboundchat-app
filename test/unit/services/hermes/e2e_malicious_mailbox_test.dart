// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:unboundchat/core/database/database_encryption.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/services/hermes/hermes_media_vault.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_preview.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_interactive_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_prompt.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_mailbox.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/hermes_runtime_fixture.dart';

String _snapshot(Object? value) =>
    crypto.sha256.convert(utf8.encode(jsonEncode(value))).toString();

Map<String, dynamic> _copy(Object value) =>
    protocolMap(jsonDecode(jsonEncode(value)));
final _vectors = protocolMap(
  jsonDecode(File('test/fixtures/protocol/e2e-v1.json').readAsStringSync()),
);
Matcher _code(String code) => throwsA(
  isA<FormatException>().having((e) => e.message, 'protocol code', code),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // Every attack enters the actual gateway/transport and repository path.
  // The fake owns routing and storage only; valid signatures need test keys.
  Future<void> reject(
    RuntimeTestMailbox mailbox,
    HermesE2eGateway actor,
    Future<int> Function() rows,
    String code,
  ) async {
    final store = actor.transport.protocol.store;
    final before = _snapshot(await store.readSnapshot());
    final rowCount = await rows();
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    try {
      await expectLater(actor.poll(), _code(code));
      expect(_snapshot(await store.readSnapshot()), before);
      expect(await rows(), rowCount);
      expect(logs.join(), contains('api.hermes_connect.degraded'));
      expect(logs.join(), contains('errorRuntimeType='));
      expect(logs.join(), contains('errorCode='));
      expect(logs.join(), isNot(contains('PRIVATE-MATRIX')));
    } finally {
      AppLogger.instance.clearSessionSink();
    }
  }

  for (final field in ['owner_key', 'sign_key', 'enc_key']) {
    test(
      'M01 key swap $field leaves durable pins and content unchanged',
      () async {
        final f = await runtimeTestFixture();
        addTearDown(() async {
          await f.runtime.close();
          await f.db.close();
        });
        final state = SecureProtocolStore(
          identity: const LocalDataIdentity.guest(),
          binding: 'gw-vector',
          requireCurrent: () {},
        );
        final before = await state.readSnapshot();
        final list = _copy(before['list']);
        if (field == 'owner_key') {
          list['body'][field] = 'ee' * 32;
        } else {
          list['body']['connector'][field] = 'ee' * 32;
        }
        f.mailbox.offeredLists = [list];
        await f.runtime.start(runtimeTestRoutes);
        final after = await state.readSnapshot();
        for (final key in ['owner', 'listHash', 'list']) {
          expect(_snapshot(after[key]), _snapshot(before[key]));
        }
        expect(await f.db.select(f.db.messages).get(), isEmpty);
        expect(
          f.mailbox.requests.where((r) => r['operation'] == 'actions'),
          isEmpty,
        );
      },
    );
  }

  test(
    'M01 changed QR-bound pairing proof never pairs or exposes preview',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      final v = _copy(_vectors['pairing']);
      final t = protocolMap(v['transcript']);
      final store = SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: 'gw-vector',
        requireCurrent: () {},
      );
      final session = PairingSession(
        store: store,
        sign: (_) async => throw StateError('must not sign'),
        now: () => t['issued'] as int,
      );
      final qr = {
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
          k: t[k],
        'secret': v['secret'],
      };
      await session.begin(
        canonical(qr),
        protocolMap(t['device']),
        t['owner_key'],
        deviceNonce: t['device_nonce'],
      );
      await expectLater(
        session.challenge({
          'transcript': {...t, 'connector_sign': 'ee' * 32},
          'connector_proof': '00' * 32,
          'connector_signature': '00' * 64,
        }),
        _code('invalid_shape'),
      );
      final s = await store.readSnapshot();
      expect(s['list'], isNull);
      expect(s['pair'], isNull);
      expect(s['inbox'], isNull);
      expect(
        await HermesE2eGatewayStore(
          identity: const LocalDataIdentity.guest(),
          requireCurrent: () {},
        ).gateways(),
        isEmpty,
      );
    },
  );

  test(
    'M02 duplicate after reopen commits one row; changed bytes conflict; older replay rejected',
    () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      await f.runtime.start(runtimeTestRoutes);
      var actor = await f.runtime.gateway('gw-vector');
      await f.mailbox.reply('event', mailboxTextEvent(1));
      final original = _copy(f.mailbox.envelopes.last);
      await actor.poll();
      final saved = await actor.transport.protocol.store.readSnapshot();
      final receipt = _snapshot(saved['streams']);
      // A fresh production protocol handle reads the same durable receipt.
      final protocol = actor.transport.protocol;
      final reopened = ProtocolClient(
        store: SecureProtocolStore(
          identity: const LocalDataIdentity.guest(),
          binding: 'gw-vector',
          requireCurrent: () {},
        ),
        endpoint: protocol.endpoint,
        recipientKey: protocol.recipientKey,
        sign: protocol.sign,
        validatePayload: protocol.validatePayload,
        keys: BindingKeys(
          SecureProtocolStore(
            identity: const LocalDataIdentity.guest(),
            binding: 'gw-vector',
            record: ProtocolRecord.authority,
            requireCurrent: () {},
          ),
        ),
      );
      expect(await reopened.receive(canonical(original)), isNull);
      expect(
        _snapshot((await protocol.store.readSnapshot())['streams']),
        receipt,
      );
      await mailboxCatchUp(actor);
      expect(await f.db.select(f.db.messages).get(), hasLength(1));
      final altered = await buildEnvelope(
        {...protocolMap(original['header']), 'time': 2},
        {
          'kind': 'app_v3',
          'operation': 'event',
          'request_id': 'aa' * 16,
          'scope': null,
          'body': mailboxTextEvent(1),
          'preview': null,
        },
        protocolMap(saved['list']),
        f.mailbox.connector.sign,
      );
      f.mailbox.nextBatch = [altered];
      await reject(
        f.mailbox,
        actor,
        () async => (await f.db.select(f.db.messages).get()).length,
        'idempotency_conflict',
      );
      // Retained identity but no exact last receipt must never project again.
      await f.mailbox.reply('event', mailboxTextEvent(2));
      await f.runtime.close();
      await reopened.receive(canonical(f.mailbox.envelopes.last));
      await expectLater(
        reopened.receive(canonical(original)),
        _code('replay_rejected'),
      );
      expect(await f.db.select(f.db.messages).get(), hasLength(1));
    },
  );

  test('M03 reorder holds prefix and repairs in exact order once', () async {
    final f = await runtimeTestFixture();
    addTearDown(() async {
      await f.runtime.close();
      await f.db.close();
    });
    await f.runtime.start(runtimeTestRoutes);
    final actor = await f.runtime.gateway('gw-vector');
    final before = await actor.transport.protocol.store.readSnapshot();
    final sender = before['list']['body']['connector']['id'];
    final through = before['streams'][sender]['through'];
    await f.mailbox.reply('event', mailboxTextEvent(1));
    await f.mailbox.reply('event', mailboxTextEvent(2));
    f.mailbox.nextBatch = [f.mailbox.envelopes.last];
    await reject(
      f.mailbox,
      actor,
      () async => (await f.db.select(f.db.messages).get()).length,
      'sequence_gap',
    );
    expect(
      (await actor.transport.protocol.store
          .readSnapshot())['streams'][sender]['through'],
      through,
    );
    expect(f.mailbox.erasedThrough, through);
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    // The first tick retires the closed actor; the next reopens from durable state.
    await f.runtime.tick();
    expect(logs.join(), isNot(contains('stage=mailbox_backoff')));
    await f.runtime.tick();
    final rows = await f.db.select(f.db.messages).get();
    expect(rows.map((r) => r.content), [
      'PRIVATE-MATRIX-1',
      'PRIVATE-MATRIX-2',
    ]);
    await f.runtime.tick();
    expect(await f.db.select(f.db.messages).get(), hasLength(2));
  });

  test(
    'M04 empty mailbox cannot settle queued send; retained log repairs once',
    () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      await f.runtime.start(runtimeTestRoutes);
      final actor = await f.runtime.gateway('gw-vector');
      final conversation = (await f.runtime.repository
          .findLatestE2eConversationId('gw-vector'))!;
      await f.runtime.repository.queueText(
        conversationId: conversation,
        text: 'private-runtime-canary',
      );
      f.mailbox.withhold = true;
      final before = _snapshot(
        (await actor.transport.protocol.store.readSnapshot())['acked'],
      );
      for (var i = 0; i < 3; i++) {
        await actor.poll();
      }
      expect(
        _snapshot(
          (await actor.transport.protocol.store.readSnapshot())['acked'],
        ),
        before,
      );
      expect(await f.db.select(f.db.hermesOutboxItems).get(), hasLength(1));
      f.mailbox.withhold = false;
      await f.mailbox.reply('event', mailboxTextEvent(1));
      await actor.poll();
      await mailboxCatchUp(actor);
      await actor.poll();
      expect(
        (await f.db.select(f.db.messages).get()).where(
          (r) => r.content == 'PRIVATE-MATRIX-1',
        ),
        hasLength(1),
      );
    },
  );

  for (final variant in ['old', 'fork', 'self_authorized']) {
    test(
      '${variant == 'self_authorized' ? 'M06' : 'M05'} rejected list $variant preserves pins and membership',
      () async {
        final f = await runtimeTestFixture();
        addTearDown(() async {
          await f.runtime.close();
          await f.db.close();
        });
        final store = SecureProtocolStore(
          identity: const LocalDataIdentity.guest(),
          binding: 'gw-vector',
          requireCurrent: () {},
        );
        if (variant == 'old') {
          final next = _copy(_vectors['revocation']);
          await store.transaction((s) => pinDeviceList(s, next, s['owner']));
          final device = next['body']['devices'][0];
          final seed = (_vectors['newEpoch']['seeds'] as List).singleWhere(
            (d) => d['id'] == device['id'],
          )['seed'];
          await SecureProtocolStore(
            identity: const LocalDataIdentity.guest(),
            binding: 'gw-vector',
            record: ProtocolRecord.authority,
            requireCurrent: () {},
          ).transaction((s) async {
            s['encryption'] = base64Encode(unhex(seed));
            s['keyId'] = device['key_id'];
          });
        }
        final before = await store.readSnapshot();
        final attack = _copy(
          _vectors[variant == 'self_authorized' ? 'revocation' : 'list'],
        );
        if (variant == 'fork') {
          attack['body']['devices'].removeLast();
        }
        if (variant == 'self_authorized') {
          attack['signer'] = attack['body']['devices'][1]['id'];
          attack['signature'] = '00' * 64;
        }
        f.mailbox.offeredLists = [attack];
        await f.runtime.start(runtimeTestRoutes);
        expect(
          f.connections(),
          greaterThan(0),
          reason: 'attack must reach real mailbox list synchronization',
        );
        await expectLater(
          f.runtime.gateway('gw-vector'),
          _code(
            variant == 'self_authorized' ? 'untrusted_signer' : 'list_rollback',
          ),
        );
        final after = await store.readSnapshot();
        for (final key in ['owner', 'listHash', 'list']) {
          expect(_snapshot(after[key]), _snapshot(before[key]));
        }
        expect(await f.db.select(f.db.messages).get(), isEmpty);
        expect(f.mailbox.requests, isEmpty);
      },
    );
  }

  for (final state in [
    'response_window_closed',
    'outdated',
    'outcome_unknown',
    'submitted',
    'owner_changed',
    'wrong_option',
  ]) {
    test('M07 stale approval $state adds zero dispatches', () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      await f.runtime.start(runtimeTestRoutes);
      await f.mailbox.reply('event', mailboxApprovalEvent(1, 'a'));
      await f.runtime.tick();
      final conversation = (await f.runtime.repository
          .findLatestE2eConversationId('gw-vector'))!;
      final old =
          (await f.runtime.repository
                  .watchRichConversationMessages(conversation)
                  .first)
              .single;
      if (state != 'wrong_option') {
        final update = mailboxApprovalEvent(2, 'a');
        update['metadata']['prompt'][state == 'owner_changed'
            ? 'ownerEvidence'
            : 'state'] = state == 'owner_changed'
            ? 'different'
            : state;
        await f.mailbox.reply('event', update);
        await f.runtime.tick();
      }
      final result = await withHermesShownPrompt(
        old.prompt!,
        () => f.runtime.answerPrompt(
          promptLocalMessageId: old.message.id,
          optionId: state == 'wrong_option' ? 'not-offered' : 'once',
        ),
      );
      expect(result.state, HermesPromptAnswerActionState.notAttempted);
      expect(
        f.mailbox.requests.where((r) => r['operation'] == 'actions'),
        isEmpty,
      );
    });
  }

  test('M07 two racing answer IDs accept at most one answer', () async {
    final f = await runtimeTestFixture();
    addTearDown(() async {
      await f.runtime.close();
      await f.db.close();
    });
    await f.runtime.start(runtimeTestRoutes);
    await f.mailbox.reply('event', mailboxApprovalEvent(1, 'a'));
    await f.runtime.tick();
    final conversation = (await f.runtime.repository
        .findLatestE2eConversationId('gw-vector'))!;
    final current =
        (await f.runtime.repository
                .watchRichConversationMessages(conversation)
                .first)
            .single;
    await Future.wait([
      for (final option in ['once', 'deny'])
        withHermesShownPrompt(
          current.prompt!,
          () => f.runtime.answerPrompt(
            promptLocalMessageId: current.message.id,
            optionId: option,
          ),
        ),
    ]);
    expect(
      f.mailbox.requests.where((r) => r['operation'] == 'actions'),
      hasLength(1),
    );
  });

  final mutations = <String, void Function(Map<String, dynamic>)>{
    'binding': (h) => h['binding'] = 'gw-foreign',
    'sender': (h) => h['sender'] = 'ff' * 16,
    'recipient': (h) => h['recipients'][0]['key_id'] = 'ff' * 16,
    'recipient_id': (h) => h['recipients'][0]['id'] = 'ff' * 16,
    'epoch': (h) => h['epoch'] = 2,
    'sequence': (h) => h['seq']++,
    'time': (h) => h['time']++,
    'bucket': (h) => h['bucket'] *= 2,
    'nonce': (h) => h['nonce'] = 'ee' * 12,
    'notify_class': (h) => h['notify_class'] = 'answer',
  };
  for (final entry in mutations.entries) {
    test(
      'M08 signed metadata ${entry.key} exposes and commits nothing',
      () async {
        final f = await runtimeTestFixture();
        addTearDown(() async {
          await f.runtime.close();
          await f.db.close();
        });
        await f.runtime.start(runtimeTestRoutes);
        final actor = await f.runtime.gateway('gw-vector');
        await f.mailbox.reply('event', mailboxTextEvent(1));
        final h = protocolMap(f.mailbox.envelopes.last['header']);
        entry.value(h);
        f.mailbox.envelopes.last['header'] = h;
        final before = _snapshot(
          await actor.transport.protocol.store.readSnapshot(),
        );
        await expectLater(actor.poll(), throwsFormatException);
        expect(
          _snapshot(await actor.transport.protocol.store.readSnapshot()),
          before,
        );
        expect(await f.db.select(f.db.messages).get(), isEmpty);
      },
    );
  }

  for (final fault in [
    '404',
    'expired_auth',
    'legacy',
    'unknown_version',
    'broken_tag',
    'plaintext',
  ]) {
    test('M09 $fault never downgrades even after registry reopen', () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      await f.runtime.start(runtimeTestRoutes);
      final actor = await f.runtime.gateway('gw-vector');
      await f.mailbox.reply('event', mailboxTextEvent(1));
      final attack = f.mailbox.envelopes.last;
      switch (fault) {
        case '404':
        case 'expired_auth':
          f.mailbox.frames.insert(0, {'type': 'error', 'code': fault});
        case 'legacy':
          attack['header']['mode'] = 'legacy';
        case 'unknown_version':
          attack['header']['v'] = 99;
        case 'broken_tag':
          attack['ciphertext'] =
              '00' * ((attack['ciphertext'] as String).length ~/ 2);
        case 'plaintext':
          f.mailbox.nextBatch = [mailboxTextEvent(1)];
      }
      await expectLater(actor.poll(), throwsFormatException);
      await f.runtime.close();
      final pins = HermesE2eGatewayStore(
        identity: const LocalDataIdentity.guest(),
        requireCurrent: () {},
      );
      expect((await pins.gateways())['gw-vector']['mode'], 'e2e_v1');
      await expectLater(
        pins.requireLegacy('gw-vector'),
        _code('downgrade_refused'),
      );
      expect(await f.db.select(f.db.messages).get(), isEmpty);
      expect(
        f.mailbox.requests.where((r) => r['operation'] == 'actions'),
        isEmpty,
      );
    });
  }

  for (final field in [
    'through',
    'epoch',
    'envelope_id',
    'envelope_hash',
    'sender',
  ]) {
    test('M10 forged endpoint ACK $field cannot advance delivery', () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      await f.runtime.start(runtimeTestRoutes);
      final actor = await f.runtime.gateway('gw-vector');
      final s = await actor.transport.protocol.store.readSnapshot();
      final row = (s['outbox'] as List).last;
      final ack = <String, dynamic>{
        'kind': 'delivery_ack',
        'epoch': 1,
        'sender': actor.transport.protocol.endpoint,
        'through': row['seq'],
        'envelope_id': row['id'],
        'envelope_hash': row['hash'],
      };
      ack[field] = switch (field) {
        'through' => 999999,
        'epoch' => 2,
        'sender' => 'ff' * 16,
        'envelope_id' => 'ff' * 16,
        _ => 'ff' * 32,
      };
      f.mailbox.envelopes.add(
        protocolMap(
          parseCanonical(await f.mailbox.connector.queue(ack, now: 1)),
        ),
      );
      final before = _snapshot(
        await actor.transport.protocol.store.readSnapshot(),
      );
      await expectLater(actor.poll(), throwsFormatException);
      expect(
        _snapshot(await actor.transport.protocol.store.readSnapshot()),
        before,
      );
      expect(await f.db.select(f.db.hermesMessageMedia).get(), isEmpty);
    });
  }

  for (final claim in ['ack', 'erase', 'cursor', 'missing_range']) {
    test(
      'M10 unsigned mailbox $claim claim cannot settle endpoint delivery',
      () async {
        final f = await runtimeTestFixture();
        addTearDown(() async {
          await f.runtime.close();
          await f.db.close();
        });
        await f.runtime.start(runtimeTestRoutes);
        final actor = await f.runtime.gateway('gw-vector');
        f.mailbox.frames.add({'type': claim, 'through': 999999});
        await reject(
          f.mailbox,
          actor,
          () async => (await f.db.select(f.db.messages).get()).length,
          'invalid_shape',
        );
      },
    );
  }

  test('M10 decreasing signed receipt never moves delivery backward', () async {
    final f = await runtimeTestFixture();
    addTearDown(() async {
      await f.runtime.close();
      await f.db.close();
    });
    await f.runtime.start(runtimeTestRoutes);
    final actor = await f.runtime.gateway('gw-vector');
    final s = await actor.transport.protocol.store.readSnapshot();
    final rows = s['outbox'] as List;
    expect(rows.length, greaterThan(1));
    Map<String, dynamic> ack(Map row) => {
      'kind': 'delivery_ack',
      'epoch': 1,
      'sender': actor.transport.protocol.endpoint,
      'through': row['seq'],
      'envelope_id': row['id'],
      'envelope_hash': row['hash'],
    };
    await actor.transport.receive(
      await f.mailbox.connector.queue(ack(rows.last as Map), now: 1),
    );
    final before = _snapshot(
      await actor.transport.protocol.store.readSnapshot(),
    );
    await expectLater(
      actor.transport.receive(
        await f.mailbox.connector.queue(ack(rows.first as Map), now: 1),
      ),
      _code('replay_rejected'),
    );
    expect(
      _snapshot(await actor.transport.protocol.store.readSnapshot()),
      before,
    );
  });

  test(
    'M10 valid delivery ACK creates no ACK-only loop or execution claim',
    () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      await f.runtime.start(runtimeTestRoutes);
      final actor = await f.runtime.gateway('gw-vector');
      final s = await actor.transport.protocol.store.readSnapshot();
      await actor.transport.protocol.store.transaction(
        (s) async => s.remove('pendingAck'),
      );
      final row = (s['outbox'] as List).last;
      final publishedCount = f.mailbox.publishedWires.length;
      final requestCount = f.mailbox.requests.length;
      f.mailbox.envelopes.add(
        protocolMap(
          parseCanonical(
            await f.mailbox.connector.queue({
              'kind': 'delivery_ack',
              'epoch': 1,
              'sender': actor.transport.protocol.endpoint,
              'through': row['seq'],
              'envelope_id': row['id'],
              'envelope_hash': row['hash'],
            }, now: 1),
          ),
        ),
      );
      await actor.poll();
      final after = await actor.transport.protocol.store.readSnapshot();
      expect(after['pendingAck'], isNull);
      final connector = s['list']['body']['connector']['id'];
      expect(after['acked'][connector], row['seq']);
      expect(after['ackReceipts'][connector], {
        'through': row['seq'],
        'envelope_id': row['id'],
        'envelope_hash': row['hash'],
      });
      expect(after['sendThrough'], s['sendThrough']);
      // Polling may retry existing wires before reading the ACK. Pruning them
      // must not hide a newly allocated or published ACK-only envelope.
      expect(
        f.mailbox.publishedWires.skip(publishedCount).map(hex),
        everyElement(isIn([for (final row in s['outbox']) row['wire']])),
      );
      final settledPublishedCount = f.mailbox.publishedWires.length;
      await actor.poll();
      expect(f.mailbox.publishedWires, hasLength(settledPublishedCount));
      final settled = await actor.transport.protocol.store.readSnapshot();
      expect(settled['pendingAck'], isNull);
      expect(settled['sendThrough'], s['sendThrough']);
      expect(settled['ackReceipts'], after['ackReceipts']);
      expect(settled['pendingRequests'], s['pendingRequests']);
      expect(f.mailbox.requests, hasLength(requestCount));
      expect(await f.db.select(f.db.messages).get(), isEmpty);
      expect(await f.db.select(f.db.hermesOutboxItems).get(), isEmpty);
    },
  );

  test(
    'M11 removed phone opens zero post-commit envelopes with hidden revocation',
    () async {
      final f = await runtimeTestFixture(deviceIndex: 1);
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      await f.runtime.start(runtimeTestRoutes);
      final actor = await f.runtime.gateway('gw-vector');
      final endpoint = actor.transport.protocol.endpoint;
      final next = _copy(_vectors['newEpoch']['envelope']);
      expect(
        (_vectors['newEpoch']['list']['body']['devices'] as List).any(
          (d) => d['id'] == endpoint,
        ),
        isFalse,
      );
      expect((next['wraps'] as List).any((w) => w['id'] == endpoint), isFalse);
      f.mailbox.nextBatch = [next];
      await reject(
        f.mailbox,
        actor,
        () async => (await f.db.select(f.db.messages).get()).length,
        'stale_epoch',
      );
      expect(await f.db.select(f.db.hermesMediaAssets).get(), isEmpty);
    },
  );

  test(
    'M02 M11 trusted reseal in a new epoch keeps one message and queued action identity',
    () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      // This scenario rotates one endpoint's keys directly. Keep the runtime
      // scheduler manual so it cannot consume the injected one-shot batch or
      // submit the deliberately queued action while we inspect its identity.
      await runZoned(
        () => f.runtime.start(runtimeTestRoutes),
        zoneSpecification: ZoneSpecification(
          createPeriodicTimer: (self, parent, zone, duration, callback) {
            expect(duration, const Duration(seconds: 3));
            return _ManualPollTimer();
          },
        ),
      );
      await f.mailbox.reply('event', mailboxTextEvent(1));
      await f.runtime.tick();
      final actor = await f.runtime.gateway('gw-vector');
      final conversation = (await f.runtime.repository
          .findLatestE2eConversationId('gw-vector'))!;
      final queued = await f.runtime.repository.queueText(
        conversationId: conversation,
        text: 'private-runtime-canary',
      );
      final next = _copy(_vectors['newEpoch']['list']);
      await actor.transport.protocol.installList(
        next,
        next['body']['owner_key'],
      );
      // Trusted endpoint rotation supplies its fresh private key. The mailbox
      // cannot perform this step or reseal an authenticated duplicate itself.
      final device = (next['body']['devices'] as List).singleWhere(
        (d) => d['id'] == actor.transport.protocol.endpoint,
      );
      final seed = (_vectors['newEpoch']['seeds'] as List).singleWhere(
        (d) => d['id'] == device['id'],
      )['seed'];
      await SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: 'gw-vector',
        record: ProtocolRecord.authority,
        requireCurrent: () {},
      ).transaction((s) async {
        s['encryption'] = base64Encode(unhex(seed));
        s['keyId'] = device['key_id'];
      });
      // The connector must adopt the same epoch too: a delayed delivery ACK
      // from the phone is real protocol traffic, even in this inbound test.
      final connector = f.mailbox.connector;
      // Public vector generator rotates endpoint n with seed n + 30.
      final connectorSeed = List<int>.filled(
        32,
        int.parse(connector.endpoint, radix: 16) + 30,
      );
      final rotatedConnector = ProtocolClient(
        store: connector.store,
        endpoint: connector.endpoint,
        recipientKey: await HpkeRecipient.fromSeed(connectorSeed),
        sign: connector.sign,
        validatePayload: connector.validatePayload,
      );
      await rotatedConnector.installList(next, next['body']['owner_key']);
      f.mailbox.connector = rotatedConnector;
      final packets = <Map<String, dynamic>>[];
      for (final (seq, operation, body) in [
        (
          1,
          'device_scope',
          <String, dynamic>{'endpoint': device['id'], 'scope': mailboxScope},
        ),
        (2, 'event', mailboxTextEvent(1)),
        (
          3,
          'events_result',
          <String, dynamic>{
            'protocolVersion': 3,
            'deviceGeneration': mailboxGeneration,
            'kind': 'events',
            'events': [mailboxTextEvent(1)],
            'nextCursor': 1,
          },
        ),
      ]) {
        packets.add(
          protocolMap(
            parseCanonical(
              await rotatedConnector.queue({
                'kind': 'app_v3',
                'operation': operation,
                'request_id': seq.toRadixString(16).padLeft(32, 'a'),
                'scope': null,
                'body': body,
                'preview': null,
              }, now: seq),
            ),
          ),
        );
      }
      f.mailbox.nextBatch = packets;
      // Cross a real scheduler interval while the one-shot batch is installed.
      await Future<void>.delayed(const Duration(milliseconds: 3100));
      await actor.poll();
      expect(
        (await f.db.select(f.db.messages).get()).where(
          (m) => m.content == 'PRIVATE-MATRIX-1',
        ),
        hasLength(1),
      );
      expect(await f.db.select(f.db.hermesOutboxItems).get(), hasLength(1));
      final bindings = await f.db.select(f.db.hermesMessageBindings).get();
      expect(
        bindings
            .singleWhere((b) => b.localMessageId == queued.localMessageId)
            .clientMessageId,
        queued.clientMessageId,
      );
      expect(
        f.mailbox.requests.where((r) => r['operation'] == 'actions'),
        isEmpty,
      );
    },
  );

  test(
    'M05 restored phone without private authority cannot resume old enrollment',
    () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      await const FlutterSecureStorage().delete(
        key: 'unboundchat.guest.e2e_v1.gw-vector.authority',
      );
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      try {
        await f.runtime.start(runtimeTestRoutes);
        await expectLater(f.runtime.gateway('gw-vector'), throwsStateError);
        expect(f.connections(), 0);
        expect(
          await const FlutterSecureStorage().read(
            key: 'unboundchat.guest.e2e_v1.gw-vector.authority',
          ),
          isNull,
        );
        expect(await f.db.select(f.db.messages).get(), isEmpty);
        expect(logs.join(), contains('api.hermes_connect.degraded'));
        expect(logs.join(), contains('errorCode='));
      } finally {
        AppLogger.instance.clearSessionSink();
      }
    },
  );

  const families = ['unbound', 'wife', 'father', 'sergey'];
  for (final from in families) {
    for (final to in families.where((b) => b != from)) {
      test(
        'M12 foreign binding $from to $to rejects envelopes, history, blobs and auth',
        () async {
          final source = await runtimeTestFixture(binding: 'gw-$from');
          final target = await runtimeTestFixture(
            binding: 'gw-$to',
            reset: false,
          );
          addTearDown(() async {
            await source.runtime.close();
            await target.runtime.close();
            await source.db.close();
            await target.db.close();
          });
          await source.runtime.start({
            'gw-$from': runtimeTestRoutes['gw-vector'],
          });
          await target.runtime.start({
            'gw-$to': runtimeTestRoutes['gw-vector'],
          });
          await source.mailbox.reply(
            'event',
            mailboxTextEvent(1, binding: 'gw-$from'),
          );
          target.mailbox.nextBatch = [source.mailbox.envelopes.last];
          final actor = await target.runtime.gateway('gw-$to');
          final reads = target.mailbox.requests.length;
          final before = _snapshot(
            await actor.transport.protocol.store.readSnapshot(),
          );
          var signatures = 0;
          await expectLater(
            hermesDeviceKeyAuth(
              {
                'v': 1,
                'origin': 'https://mailbox.example',
                'binding': 'gw-$from',
                'endpoint': actor.transport.protocol.endpoint,
                'nonce': '22' * 32,
                'issued': 1,
                'expires': 60001,
              },
              origin: 'https://mailbox.example',
              binding: 'gw-$to',
              endpoint: actor.transport.protocol.endpoint,
              sign: (bytes) {
                signatures++;
                return actor.transport.protocol.sign(bytes);
              },
              now: 1,
            ),
            _code('binding_mismatch'),
          );
          expect(signatures, 0);
          // Even identical synthetic file keys cannot cross the authenticated
          // binding boundary in the production media decoder.
          final manifest = <String, dynamic>{
            'v': 1,
            'binding': 'gw-$from',
            'epoch': 1,
            'file_id': 'ab' * 16,
            'key': 'cd' * 32,
            'nonce_prefix': 'ef' * 8,
            'size': 3,
            'chunk_size': 65536,
            'chunks': 1,
            'sha256': hex(await sha256([1, 2, 3])),
            'filename': 'synthetic.bin',
            'mime': 'application/octet-stream',
          };
          final foreignChunk = await mediaSeal(manifest, 0, [1, 2, 3]);
          await expectLater(
            VerifiedMedia.open(
              {...manifest, 'binding': 'gw-$to'},
              [foreignChunk],
            ),
            throwsA(isA<Exception>()),
          );
          await source.mailbox.reply('events_result', {
            'protocolVersion': 3,
            'deviceGeneration': mailboxGeneration,
            'kind': 'events',
            'events': [mailboxTextEvent(1, binding: 'gw-$from')],
            'nextCursor': 1,
          });
          await expectLater(
            actor.transport.receive(canonical(source.mailbox.envelopes.last)),
            _code('stale_epoch'),
          );
          expect(
            _snapshot(await actor.transport.protocol.store.readSnapshot()),
            before,
          );
          await reject(
            target.mailbox,
            actor,
            () async =>
                (await target.db.select(target.db.messages).get()).length,
            'stale_epoch',
          );
          expect(target.mailbox.requests.length, reads);
          expect(await target.db.select(target.db.messages).get(), isEmpty);
        },
      );
    }
  }

  test(
    'M08 forged push hints cannot select a chat, advance ACK or dispatch',
    () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      await f.runtime.start(runtimeTestRoutes);
      final actor = await f.runtime.gateway('gw-vector');
      final store = actor.transport.protocol.store;
      final reader = HermesE2ePreviewReader(
        state: store,
        keys: BindingKeys(
          SecureProtocolStore(
            identity: const LocalDataIdentity.guest(),
            binding: 'gw-vector',
            record: ProtocolRecord.authority,
            requireCurrent: () {},
          ),
          readOnly: true,
        ),
      );
      final before = _snapshot(await store.readSnapshot());
      final requests = f.mailbox.requests.length;
      for (final hints in [
        {
          'cursor': 999999,
          'epoch': 2,
          'endpoint': actor.transport.protocol.endpoint,
        },
        {'cursor': 999999, 'epoch': 1, 'endpoint': 'ff' * 16},
      ]) {
        expect(
          await reader.fetch(
            f.mailbox,
            cursor: hints['cursor'] as int,
            epoch: hints['epoch'] as int,
            endpoint: hints['endpoint'] as String,
            mayShowContent: () => true,
          ),
          isNull,
        );
      }
      expect(_snapshot(await store.readSnapshot()), before);
      expect(f.mailbox.requests.length, requests);
      expect(await f.db.select(f.db.messages).get(), isEmpty);
    },
  );

  for (final fault in [
    'missing_chunk',
    'changed_bytes',
    'mixed_file',
    'wrong_hash',
  ]) {
    test('M13 $fault releases no file, playback or media-saved ACK', () async {
      final parent = Directory('build/m5-advapp/media')
        ..createSync(recursive: true);
      final root = parent.createTempSync('case-');
      final oldPaths = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _MatrixPaths(root.absolute.path);
      AppDirectories.clearCache();
      const identity = LocalDataIdentity.guest();
      late HermesMediaVaultPort vault;
      final f = await runtimeTestFixture(
        createMediaVault: (repository) => vault = repository.createMediaVault(
          identity: identity,
          allowGuestE2e: true,
          admission: LocalDataWorkAdmissionBarrier(identity),
          exports: LocalDataExportOperationBarrier(),
          isCurrent: () => true,
        ),
      );
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(() async {
        await f.runtime.close();
        await vault.quiesce();
        await HermesMediaVault.quiescePartition(identity);
        await f.db.close();
        await HermesMediaVault.releaseClosedPartition(identity);
        PathProviderPlatform.instance = oldPaths;
        AppDirectories.clearCache();
        AppLogger.instance.clearSessionSink();
        await root.delete(recursive: true);
      });
      await SecureDatabaseEncryptionKeyStore().write(identity, '12' * 32);
      await f.runtime.start(runtimeTestRoutes);
      final bytes = [1, 2, 3];
      final manifest = <String, dynamic>{
        'v': 1,
        'binding': 'gw-vector',
        'epoch': 1,
        'file_id': 'ab' * 16,
        'key': 'cd' * 32,
        'nonce_prefix': 'ef' * 8,
        'size': 3,
        'chunk_size': 65536,
        'chunks': 1,
        'sha256': fault == 'wrong_hash' ? 'ff' * 32 : hex(await sha256(bytes)),
        'filename': 'synthetic.bin',
        'mime': 'application/octet-stream',
      };
      final sealed = await mediaSeal(
        fault == 'mixed_file' ? {...manifest, 'file_id': 'ac' * 16} : manifest,
        0,
        bytes,
      );
      if (fault == 'changed_bytes') sealed[0] ^= 1;
      var fetches = 0;
      f.mailbox.fetchBlob = (file, index) async {
        fetches++;
        return fault == 'missing_chunk' ? null : sealed;
      };
      final event = mailboxTextEvent(1);
      event['metadata'] = {
        'version': 3,
        'contentKind': 'media',
        'textFormat': 'plain',
        'media': {
          'mediaId': manifest['file_id'],
          'kind': 'document',
          'mime': manifest['mime'],
          'filename': manifest['filename'],
          'size': manifest['size'],
          'sha256': manifest['sha256'],
        },
        'recipient': {
          'deviceId': mailboxRoot,
          'deviceGeneration': mailboxGeneration,
          'capabilityRevisionAtEvent': 1,
          'responsibility': 'media_required',
        },
        'replyToMessageId': null,
        'reactions': <Object?>[],
      };
      await f.mailbox.reply('media_manifest', {
        'eventId': event['eventId'],
        'manifest': manifest,
      });
      await f.mailbox.reply('event', event);
      final actor = await f.runtime.gateway('gw-vector');
      await actor.poll();
      await expectLater(mailboxCatchUp(actor), throwsA(isA<Exception>()));
      expect(
        fetches,
        1,
        reason: 'failure must exercise actual mailbox blob read',
      );
      final assets = await f.db.select(f.db.hermesMediaAssets).get();
      expect(assets, hasLength(1));
      expect(
        assets.every((a) => a.state != HermesMediaAssetState.ready),
        isTrue,
      );
      final version = HermesMediaAssetVersion(
        assets.single.assetId,
        assets.single.generation,
      );
      for (final consumer in ['export', 'playback']) {
        var releases = 0;
        await expectLater(
          vault.withTemporaryFile<void>(
            version: version,
            extension: 'bin',
            onCancel: () {},
            action: (_) async {
              releases++;
            },
          ),
          throwsA(isA<HermesMediaUnavailableException>()),
        );
        expect(releases, 0, reason: '$consumer must receive no unchecked file');
      }
      final receipts = await f.db.select(f.db.hermesMessageMedia).get();
      expect(
        receipts.every(
          (r) =>
              r.localDisposition != HermesMediaLocalDisposition.saved &&
              r.firstPlayedAt == null,
        ),
        isTrue,
      );
      expect(
        f.mailbox.requests.where(
          (r) =>
              r['operation'] == 'app_ack' &&
              (r['body']['mediaDispositions'] as List? ?? []).isNotEmpty,
        ),
        isEmpty,
      );
      expect(
        (await f.runtime.repository.loadGatewayRecovery(
          'gw-vector',
        ))!.receiveCursor,
        0,
      );
      expect(logs.join(), contains('errorRuntimeType='));
      expect(logs.join(), contains('errorCode='));
    });
  }

  test(
    'M13 quota refusal preserves replay receipts and bounded receive state',
    () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      await f.runtime.start(runtimeTestRoutes);
      final actor = await f.runtime.gateway('gw-vector');
      await f.mailbox.reply('event', mailboxTextEvent(1));
      await actor.poll();
      await mailboxCatchUp(actor);
      final store = actor.transport.protocol.store;
      final before = _snapshot(await store.readSnapshot());
      final storage = _QuotaFault()
        ..addAll(await const FlutterSecureStorage().readAll());
      FlutterSecureStorage.setMockInitialValues(storage);
      storage.full = true;
      await f.mailbox.reply('event', mailboxTextEvent(2));
      await expectLater(actor.poll(), throwsStateError);
      expect(_snapshot(await store.readSnapshot()), before);
      expect(await f.db.select(f.db.messages).get(), hasLength(1));
      storage.full = false;
      final last = f.mailbox.envelopes.last;
      final h = protocolMap(last['header']);
      final payload = {
        'kind': 'app_v3',
        'operation': 'event',
        'request_id': 'aa' * 16,
        'scope': null,
        'body': mailboxTextEvent(2),
        'preview': null,
      };
      final gap = await buildEnvelope(
        {...h, 'seq': h['seq'] + 129},
        payload,
        protocolMap((await store.readSnapshot())['list']),
        f.mailbox.connector.sign,
      );
      await expectLater(
        actor.transport.receive(canonical(gap)),
        _code('sequence_gap'),
      );
      expect(
        _snapshot(await store.readSnapshot()),
        before,
        reason: 'gaps are rejected without allocating any reorder buffer',
      );
      expect(await actor.transport.pending(), isEmpty);
    },
  );

  test(
    'M13 real mailbox bounds queued wake frames at 128 without touching receipts',
    () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      await f.runtime.start(runtimeTestRoutes);
      final actor = await f.runtime.gateway('gw-vector');
      final before = _snapshot(
        await actor.transport.protocol.store.readSnapshot(),
      );
      final socket = _MailboxSocket();
      final client = HermesE2eMailbox.fromSocket(
        socket,
        Uri.parse('https://mailbox.example'),
        'gw-vector',
        actor.transport.protocol.endpoint,
        actor.transport.protocol.sign,
        1,
        () => 1,
      );
      addTearDown(client.close);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      for (var i = 0; i < 129; i++) {
        socket.controller.add(canonicalString({'type': 'wake'}));
      }
      await expectLater(client.next(), _code('limit_exceeded'));
      expect(
        _snapshot(await actor.transport.protocol.store.readSnapshot()),
        before,
      );
      expect(logs.join(), contains('api.hermes_live_frame.blocked'));
      expect(logs.join(), contains('errorCode='));
      expect(
        f.mailbox.requests.where((r) => r['operation'] == 'actions'),
        isEmpty,
      );
    },
  );

  for (final input in [
    '{"a":1,"a":2}',
    '${'[' * 40}0${']' * 40}',
    ' ' * 600001,
    ' ' * 1048577,
  ]) {
    test(
      'M13 parser flood length=${input.length} preserves replay receipts and releases nothing',
      () async {
        final f = await runtimeTestFixture();
        addTearDown(() async {
          await f.runtime.close();
          await f.db.close();
        });
        await f.runtime.start(runtimeTestRoutes);
        final actor = await f.runtime.gateway('gw-vector');
        final before = _snapshot(
          await actor.transport.protocol.store.readSnapshot(),
        );
        final socket = _MailboxSocket();
        final client = HermesE2eMailbox.fromSocket(
          socket,
          Uri.parse('https://mailbox.example'),
          'gw-vector',
          actor.transport.protocol.endpoint,
          actor.transport.protocol.sign,
          1,
          () => 1,
        );
        addTearDown(client.close);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        socket.controller.add(input);
        await expectLater(client.next(), throwsFormatException);
        expect(logs.join(), contains('api.hermes_live_frame.blocked'));
        expect(logs.join(), contains('errorRuntimeType='));
        expect(logs.join(), contains('errorCode='));
        await expectLater(
          actor.transport.receive(utf8.encode(input)),
          throwsFormatException,
        );
        expect(
          _snapshot(await actor.transport.protocol.store.readSnapshot()),
          before,
        );
        expect(await f.db.select(f.db.hermesMessageMedia).get(), isEmpty);
        expect(await f.db.select(f.db.messages).get(), isEmpty);
      },
    );
  }
}

class _MatrixPaths extends PathProviderPlatform {
  _MatrixPaths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}

class _QuotaFault extends MapBase<String, String> {
  final _values = <String, String>{};
  bool full = false;
  @override
  String? operator [](Object? key) => _values[key];
  @override
  void operator []=(String key, String value) {
    if (full && key == 'unboundchat.guest.e2e_v1.gw-vector.state') {
      throw StateError('synthetic_quota');
    }
    _values[key] = value;
  }

  @override
  Iterable<String> get keys => _values.keys;
  @override
  void clear() => _values.clear();
  @override
  String? remove(Object? key) => _values.remove(key);
}

// Same socket seam as hermes_e2e_mailbox_auth_test: only raw frame delivery
// is fake; the production mailbox owns parsing, queue limits and diagnostics.
class _MailboxSocket extends Stream<dynamic> implements WebSocket {
  final controller = StreamController<dynamic>(sync: true);
  @override
  StreamSubscription<dynamic> listen(
    void Function(dynamic)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => controller.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );
  @override
  Future<void> close([int? code, String? reason]) async {
    if (!controller.isClosed) await controller.close();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

// The test drives runtime.tick explicitly; cancellation still retires the timer.
class _ManualPollTimer implements Timer {
  bool _active = true;
  @override
  void cancel() => _active = false;
  @override
  bool get isActive => _active;
  @override
  int get tick => 0;
}
