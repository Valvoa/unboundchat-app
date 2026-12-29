// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/utils/log_ref.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_transport.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_mailbox.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_media.dart';

const root = '11111111-1111-4111-8111-111111111111';
const conversation = '22222222-2222-4222-8222-222222222222';
const message = '33333333-3333-4333-8333-333333333333';
const scope = <String, dynamic>{
  'deviceId': root,
  'deviceGeneration': conversation,
  'capabilityRevision': 1,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final fixture = protocolMap(
    jsonDecode(File('test/fixtures/protocol/e2e-v1.json').readAsStringSync()),
  );
  final list = protocolMap(fixture['list']);
  SecureProtocolStore store() => SecureProtocolStore(
    identity: const LocalDataIdentity.guest(),
    binding: 'gw-vector',
    requireCurrent: () {},
  );
  late HermesE2eTransport app;
  late ProtocolClient connector;
  late _Mailbox mailbox;
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    final device = fixture['keys']['devices'][0];
    final signing = await Ed25519().newKeyPairFromSeed(
      unhex(device['sign_seed']),
    );
    final client = ProtocolClient(
      ciphertextOnlyOperations: const {'device_profiles_result'},
      store: store(),
      endpoint: device['id'],
      recipientKey: await HpkeRecipient.fromSeed(unhex(device['enc_seed'])),
      sign: (bytes) => Ed25519().sign(bytes, keyPair: signing),
      validatePayload: (p, sender) => validateHermesE2ePayload(
        p,
        sender: sender,
        endpoint: device['id'],
        connector: list['body']['connector']['id'],
        binding: 'gw-vector',
      ),
    );
    await client.installList(list, list['body']['owner_key']);
    await store().transaction((s) async {
      s['appScope'] = scope;
    });
    final connectorPair = await Ed25519().newKeyPairFromSeed(
      unhex(fixture['keys']['connector_sign_seed']),
    );
    connector = ProtocolClient(
      store: SecureProtocolStore(
        identity: LocalDataIdentity.authenticated('fake-connector'),
        binding: 'gw-vector',
        requireCurrent: () {},
      ),
      endpoint: list['body']['connector']['id'],
      recipientKey: await HpkeRecipient.fromSeed(
        unhex(fixture['keys']['connector_enc_seed']),
      ),
      sign: (bytes) => Ed25519().sign(bytes, keyPair: connectorPair),
      validatePayload: (p, sender) {},
    );
    await connector.installList(list, list['body']['owner_key']);
    mailbox = _Mailbox(connector);
    app = HermesE2eTransport(protocol: client, mailbox: mailbox);
  });

  test('interrupted batch admission leaves the exact durable prefix', () async {
    final payloads = [
      for (var i = 1; i <= 3; i++)
        <String, dynamic>{
          'kind': 'app_v3',
          'operation': 'live',
          'request_id': i.toRadixString(16).padLeft(32, '0'),
          'scope': null,
          'preview': null,
          'body': {
            'type': 'live',
            'event': {
              'version': 2,
              'type': 'transient_status',
              'channelId': root,
              'conversationId': root,
              'status': 'working',
              'expiresAt': 9999999999999,
            },
          },
        },
    ];
    final wires = [
      for (final payload in payloads) await connector.queue(payload, now: 1),
    ];
    await app.receive(wires.first);
    final prefix = await store().readSnapshot();
    var validated = 0;
    var interrupt = true;
    final original = app.protocol;
    final interrupted = ProtocolClient(
      store: original.store,
      endpoint: original.endpoint,
      recipientKey: original.recipientKey,
      sign: original.sign,
      validatePayload: (p, sender) {
        original.validatePayload(p, sender);
        if (interrupt && ++validated == 2) {
          throw const FormatException('recovery_blocked');
        }
      },
    );
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await expectLater(
      interrupted.receiveBatch(wires.skip(1).toList()),
      throwsFormatException,
    );
    expect(await store().readSnapshot(), prefix);
    expect(logs.join(), contains('event=api.hermes_connect.degraded'));
    expect(logs.join(), contains('errorCode='));
    interrupt = false;
    await interrupted.receiveBatch(wires.skip(1).toList());
    final batched = await store().readSnapshot();
    expect(await app.pending(), payloads);
    // Compare every receipt, inbox row, ACK and pin with ordinary admission.
    await store().transaction((s) async {
      s.clear();
      s.addAll(prefix);
    });
    for (final wire in wires.skip(1)) {
      await app.receive(wire);
    }
    expect(await store().readSnapshot(), batched);
    await app.appliedBatch(payloads);
    expect(await app.pending(), isEmpty);
    expect((await store().readSnapshot())['streams'], batched['streams']);
  });

  for (final batched in [false, true]) {
    test(
      'interrupted application replays before erase (live batch=$batched)',
      () async {
        final session = _MediaMailbox(connector);
        final payloads = [
          for (var i = 1; i <= 3; i++)
            <String, dynamic>{
              'kind': 'app_v3',
              'operation': 'live',
              'request_id': i.toRadixString(16).padLeft(32, '0'),
              'scope': null,
              'preview': null,
              'body': {
                'type': 'live',
                'event': {
                  'version': 2,
                  'type': 'transient_status',
                  'channelId': root,
                  'conversationId': root,
                  'status': 'working',
                  'expiresAt': 9999999999999,
                },
              },
            },
        ];
        for (final payload in payloads) {
          session.replies.add(
            protocolMap(parseCanonical(await connector.queue(payload, now: 1))),
          );
        }
        final applied = <String>{};
        final attempts = <String>[];
        var interrupt = true;
        void project(Map<String, dynamic> p) {
          final id = p['request_id'] as String;
          attempts.add(id);
          applied.add(id);
          if (interrupt && applied.length == 2) {
            throw const FormatException('recovery_blocked');
          }
        }

        Future<void> batchApply(
          List<Map<String, dynamic>> payloads,
          Map<String, dynamic> state,
        ) async {
          for (final p in payloads) {
            project(p);
            // Model durable deferral in the same protected record.
            state['testDeferred'] = [
              ...state['testDeferred'] as List? ?? [],
              p['request_id'],
            ];
          }
        }

        HermesE2eGateway actor() => HermesE2eGateway(
          transport: HermesE2eTransport(
            protocol: app.protocol,
            mailbox: session,
          ),
          mailbox: session,
          apply: (p) async {
            project(p);
            return null;
          },
          applyStreamBatch: batched ? batchApply : null,
          requireCurrent: () {},
        );
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final interrupted = actor();
        await expectLater(interrupted.poll(), throwsFormatException);
        await interrupted.close();
        final admitted = await store().readSnapshot();
        expect((admitted['inbox'] as List), hasLength(3));
        expect(admitted['pendingAck']['through'], 3);
        expect(admitted['testDeferred'], isNull);
        expect(logs.join(), contains('stage=gateway_serial'));
        expect(logs.join(), contains('errorCode='));
        expect(logs.join(), isNot(contains('stage=mailbox_erase')));
        interrupt = false;
        final resumed = actor();
        addTearDown(resumed.close);
        await resumed.poll();
        expect(await app.pending(), isEmpty);
        expect(applied, payloads.map((p) => p['request_id']).toSet());
        expect(attempts, [
          payloads[0]['request_id'],
          payloads[1]['request_id'],
          ...payloads.map((p) => p['request_id']),
        ]);
        final settled = await store().readSnapshot();
        if (batched) {
          expect(
            settled['testDeferred'],
            payloads.map((p) => p['request_id']).toList(),
          );
        }
        expect(settled['streams'], admitted['streams']);
        expect(settled['pendingAck'], admitted['pendingAck']);
        if (batched) {
          // The atomic result is exactly an ordinary per-envelope prefix,
          // including durable effects; interruption above committed none.
          await store().transaction((s) async {
            s.clear();
            s.addAll(admitted);
          });
          for (final p in payloads) {
            await app.applyStreamBatch(
              [p],
              batchApply,
              listHash: admitted['listHash'] as String,
            );
          }
          expect(await store().readSnapshot(), settled);
        }
        expect(logs.join(), contains('stage=mailbox_erase state=ok count=3'));
      },
    );
  }

  test(
    'profile results retain only ciphertext and decode while pending',
    () async {
      final payload = <String, dynamic>{
        'kind': 'app_v3',
        'operation': 'device_profiles_result',
        'request_id': '12' * 16,
        'scope': null,
        'preview': null,
        'body': {
          'devices': [
            {
              'id': fixture['keys']['devices'][0]['id'],
              'name': 'PRIVATE PROFILE',
              'platform': 'linux',
            },
          ],
        },
      };
      await app.receive(await connector.queue(payload, now: 1));
      final state = await store().readSnapshot();
      expect(jsonEncode(state), isNot(contains('PRIVATE PROFILE')));
      expect((state['inbox'] as List).single['ciphertextOnly'], isTrue);
      expect((await app.pending()).single, payload);
      // A reopened transport materializes the encrypted reply, not a persisted name.
      final reopened = HermesE2eTransport(
        protocol: app.protocol,
        mailbox: mailbox,
      );
      expect((await reopened.pending()).single, payload);
      await reopened.applied(payload);
      expect(await app.pending(), isEmpty);
      expect((await store().readSnapshot())['streams'], isNotEmpty);
    },
  );

  test(
    'quarantine receipts survive reopen, deduplicate and retain at most 128',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await store().transaction((s) async {
        s['quarantinedEvents'] = [
          for (var i = 0; i < 128; i++)
            {
              'epoch': 1,
              'eventId': 'event-$i',
              'sequence': i + 1,
              'eventKind': 'edited',
              'check': 'author',
            },
        ];
      });
      for (final id in ['event-127', 'event-128']) {
        await app.quarantineEvent(
          eventId: id,
          sequence: 129,
          eventKind: 'edited',
          check: 'author',
          error: const FormatException('private-canary'),
        );
      }
      final receipts =
          (await store().readSnapshot())['quarantinedEvents'] as List;
      expect(receipts, hasLength(128));
      expect(receipts.first['eventId'], 'event-1');
      expect(receipts.last['eventId'], 'event-128');
      expect(receipts.where((r) => r['eventId'] == 'event-127'), hasLength(1));
      expect(
        logs.where((l) => l.contains('event=api.hermes_event.degraded')),
        hasLength(2),
      );
      expect(logs.join(), contains('errorCode=hermes_remote_event_refused'));
      expect(logs.join(), contains('errorRuntimeType=FormatException'));
      expect(logs.join(), isNot(contains('private-canary')));
    },
  );

  test(
    'required media refusal logs a blocked outcome with its failing check',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await app.quarantineEvent(
        eventId: 'media-event',
        sequence: 2,
        eventKind: 'edited',
        check: 'author',
        error: const FormatException('private-canary'),
        blocksRecovery: true,
      );
      expect(logs.join(), contains('event=api.hermes_event.blocked'));
      expect(logs.join(), contains('check=author'));
      expect(logs.join(), contains('eventKind=edited'));
      expect(logs.join(), contains('errorCode=hermes_remote_event_refused'));
      expect(logs.join(), contains('errorRuntimeType=FormatException'));
      expect(logs.join(), isNot(contains('private-canary')));
    },
  );

  test('failed quarantine persistence logs its check and propagates', () async {
    final values = _QuarantineWriteFault();
    values.addAll(await const FlutterSecureStorage().readAll());
    FlutterSecureStorage.setMockInitialValues(values);
    final before = jsonEncode(await store().readSnapshot());
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await expectLater(
      app.quarantineEvent(
        eventId: 'event-failed',
        sequence: 2,
        eventKind: 'edited',
        check: 'client_id',
        error: const FormatException('private-canary'),
      ),
      throwsStateError,
    );
    expect(jsonEncode(await store().readSnapshot()), before);
    expect(logs.join(), contains('event=api.hermes_event.failed'));
    expect(logs.join(), contains('errorCode=hermes_event_quarantine_failed'));
    expect(logs.join(), contains('errorRuntimeType='));
    expect(logs.join(), contains('check=client_id'));
    expect(logs.join(), contains('eventKind=edited'));
    expect(logs.join(), isNot(contains('private-canary')));
  });

  test(
    'event paging seals the frozen after query and rejects afterSequence',
    () async {
      final query = <String, dynamic>{
        'protocolVersion': 3,
        'accept':
            'typed_text_actions,typed_text_events,history_gaps,conversation_threads',
        ...scope,
        'after': 7,
        'limit': 50,
      };
      await app.enqueue('events', {'query': query});
      await app.flush();
      expect(mailbox.received.single['body'], {'query': query});
      final invalid = {...query}..remove('after');
      invalid['afterSequence'] = 7;
      final before = jsonEncode(await store().readSnapshot());
      await expectLater(
        app.enqueue('events', {'query': invalid}),
        throwsStateError,
      );
      expect(jsonEncode(await store().readSnapshot()), before);
    },
  );

  for (final acked in [false, true]) {
    test(
      'credential retry uses fresh wire with the same ID/body after ACK=$acked',
      () async {
        final body = <String, dynamic>{
          'command': 'set_api_key',
          'provider': 'openrouter',
          'key': 'PRIVATE_KEY_CANARY',
          'makeDefault': true,
        };
        final id = 'aa' * 16;
        final first = await app.enqueue(
          'agent_credentials_v1',
          body,
          requestId: id,
        );
        await app.flush();
        final p = mailbox.received.single;
        if (acked) {
          final row = (await store().readSnapshot())['outbox'].single;
          await app.receive(
            await connector.queue({
              'kind': 'delivery_ack',
              'epoch': 1,
              'sender': app.protocol.endpoint,
              'through': row['seq'],
              'envelope_id': row['id'],
              'envelope_hash': row['hash'],
            }, now: 1),
          );
        }
        final retry = await app.enqueue(
          'agent_credentials_v1',
          body,
          requestId: id,
        );
        expect(retry, isNot(first));
        await app.flush();
        expect(mailbox.received, hasLength(2));
        expect(mailbox.received.last, p);
        await expectLater(
          app.enqueue('agent_credentials_v1', {
            ...body,
            'key': 'CHANGED',
          }, requestId: id),
          throwsFormatException,
        );
        expect(
          (await store().readSnapshot())['outbox'],
          hasLength(acked ? 1 : 2),
        );
      },
    );
  }

  test(
    'Dart to Bun: a consumed late result can be recovered with the same mutation ID',
    () async {
      final directory = await Directory.systemTemp.createTemp('l181-retry-');
      addTearDown(() => directory.delete(recursive: true));
      final child = await Process.start('bun', [
        'connector/test/e2e-layer/credentials-retry-bridge.ts',
      ]);
      final lines = StreamIterator(
        const LineSplitter().bind(utf8.decoder.bind(child.stdout)),
      );
      final errors = utf8.decoder.bind(child.stderr).join();
      Future<Map<String, dynamic>> exchange(Map<String, dynamic> input) async {
        child.stdin.writeln(jsonEncode(input));
        expect(await lines.moveNext(), isTrue);
        return protocolMap(jsonDecode(lines.current));
      }

      try {
        expect(
          (await exchange({
            'fixture': fixture,
            'directory': directory.path,
            'scope': scope,
          }))['ready'],
          isTrue,
        );
        final body = <String, dynamic>{
          'command': 'set_api_key',
          'provider': 'openrouter',
          'key': 'PRIVATE_KEY_CANARY',
          'makeDefault': true,
        };
        final id = 'ab' * 16;
        final first = await app.enqueue(
          'agent_credentials_v1',
          body,
          requestId: id,
        );
        final sent = await exchange({'envelope': parseCanonical(first)});
        for (final e in sent['envelopes']) {
          await app.receive(canonical(e));
        }
        // A poll saw the late reply after the caller had left and removed it.
        final late = (await app.pending()).single;
        await app.applied(late);
        final retry = await app.enqueue(
          'agent_credentials_v1',
          body,
          requestId: id,
        );
        // Cross the connector's ACK coalescing boundary deterministically.
        await Future<void>.delayed(const Duration(milliseconds: 1100));
        final recovered = await exchange({'envelope': parseCanonical(retry)});
        expect(recovered['writes'], 1);
        expect(recovered['restarts'], 1);
        final replies = <Map<String, dynamic>>[];
        for (final e in recovered['envelopes']) {
          final payload = await app.protocol.receive(canonical(e));
          expect(payload, isNotNull);
          if (payload!['kind'] == 'delivery_ack') {
            expect(
              payload['through'],
              protocolMap(parseCanonical(retry))['header']['seq'],
            );
          } else {
            replies.add(payload);
          }
        }
        // Wire ACKs may accompany the one authenticated application reply.
        expect(replies, [late]);
        expect((await app.pending()).single, late);
      } finally {
        await child.stdin.close();
        await lines.cancel();
        expect(await child.exitCode, 0, reason: await errors);
      }
    },
  );

  test(
    'delivery ACKs coalesce for one second and ACK-only input makes no loop',
    () async {
      var elapsed = 0;
      app = HermesE2eTransport(
        protocol: app.protocol,
        mailbox: mailbox,
        monotonicNow: () => elapsed,
      );
      await app.receive(
        await connector.queue({
          'kind': 'app_v3',
          'operation': 'device_scope',
          'request_id': '12' * 16,
          'scope': null,
          'body': {'endpoint': app.protocol.endpoint, 'scope': scope},
          'preview': null,
        }, now: 1),
      );
      await app.acknowledgeDelivery();
      expect((await store().readSnapshot())['outbox'] ?? [], isEmpty);
      elapsed = 999;
      await app.acknowledgeDelivery();
      expect((await store().readSnapshot())['outbox'] ?? [], isEmpty);
      elapsed = 1000;
      await app.acknowledgeDelivery();
      final rows = (await store().readSnapshot())['outbox'] as List;
      expect(rows, hasLength(1));
      await app.receive(
        await connector.queue({
          'kind': 'delivery_ack',
          'epoch': 1,
          'sender': app.protocol.endpoint,
          'through': 1,
          'envelope_id': rows.single['id'],
          'envelope_hash': rows.single['hash'],
        }, now: 1),
      );
      elapsed = 5000;
      await app.acknowledgeDelivery();
      final saved = await store().readSnapshot();
      expect(saved['outbox'], isEmpty);
      expect(
        saved['sendThrough'],
        1,
        reason: 'ACK-only input allocated no reply',
      );
    },
  );

  test('a pending reply from an old epoch is dropped with a reason', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await app.receive(
      await connector.queue({
        'kind': 'app_v3',
        'operation': 'agent_credentials_v1_result',
        'request_id': 'ab' * 16,
        'scope': null,
        'body': {'command': 'set_api_key', 'state': 'ok'},
        'preview': null,
      }, now: 1),
    );
    await app.protocol.installList(
      protocolMap(fixture['revocation']),
      list['body']['owner_key'] as String,
    );
    expect(await app.pending(), isEmpty);
    expect(
      logs,
      contains(
        allOf(contains('state=dropped'), contains('reason=stale_epoch')),
      ),
    );
  });

  test(
    'null-ID unsolicited profile and stale reply keep inbox readable',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final profile = <String, dynamic>{
        'kind': 'app_v3',
        'operation': 'agent_profile_v1_result',
        'request_id': null,
        'scope': null,
        'body': {
          'v': 1,
          'engine': 'hermes',
          'engineVersion': null,
          'displayName': null,
          'state': 'ready',
          'approval': null,
          'capabilities': {
            'modelAccess': true,
            'historyImport': true,
            'branch': true,
            'rollback': true,
            'modelSwitch': true,
            'slashCommands': true,
            'voiceTranscription': true,
          },
          'limits': {'maxUploadBytes': null},
        },
        'preview': null,
      };
      // ProtocolClient.queue is an app sender and requires a request ID. Seal
      // the connector's unsolicited frame with the same authenticated header.
      final wire = await connector.queue({
        ...profile,
        'request_id': 'cd' * 16,
      }, now: 1);
      final envelope = protocolMap(parseCanonical(wire));
      await app.receive(
        canonical(
          await buildEnvelope(
            protocolMap(envelope['header']),
            profile,
            list,
            connector.sign,
          ),
        ),
      );
      expect((await app.pending()).single, profile);
      await app.protocol.installList(
        protocolMap(fixture['revocation']),
        list['body']['owner_key'] as String,
      );
      expect(await app.pending(), isEmpty);
      expect(await app.pending(), isEmpty);
      expect(logs.join(), contains('reason=stale_epoch'));
      expect(logs.join(), contains('errorCode=async_read_failed'));
    },
  );

  test('signed rotation retires an old-epoch pending delivery ACK', () async {
    await app.receive(
      await connector.queue({
        'kind': 'app_v3',
        'operation': 'device_scope',
        'request_id': '34' * 16,
        'scope': null,
        'body': {'endpoint': app.protocol.endpoint, 'scope': scope},
        'preview': null,
      }, now: 1),
    );
    expect((await store().readSnapshot())['pendingAck']['epoch'], 1);
    await app.protocol.installList(
      protocolMap(fixture['revocation']),
      list['body']['owner_key'] as String,
    );
    await app.acknowledgeDelivery();
    final state = await store().readSnapshot();
    expect(state['pendingAck'], isNull);
    expect(state['outbox'], isEmpty);
    expect(state['streams'][list['body']['connector']['id']]['through'], 0);
    expect(mailbox.received, isEmpty);
  });

  test(
    '32 non-ACK envelopes flush one receipt before the timer expires',
    () async {
      app = HermesE2eTransport(
        protocol: app.protocol,
        mailbox: mailbox,
        monotonicNow: () => 0,
      );
      for (var n = 1; n <= 32; n++) {
        await app.receive(
          await connector.queue({
            'kind': 'app_v3',
            'operation': 'device_scope',
            'request_id': hex(randomBytes(16)),
            'scope': null,
            'body': {'endpoint': app.protocol.endpoint, 'scope': scope},
            'preview': null,
          }, now: 1),
        );
        await app.acknowledgeDelivery();
        expect(
          (await store().readSnapshot())['outbox'] ?? [],
          hasLength(n == 32 ? 1 : 0),
        );
      }
    },
  );

  test('send is sealed; reply decrypts into its exact conversation', () async {
    final wire = await app.enqueue('actions', {
      'type': 'send_text',
      'channelId': root,
      'conversationId': conversation,
      'clientMessageId': message,
      'text': 'private-canary',
    }, requestId: 'aa' * 16);
    expect(utf8.decode(wire), isNot(contains('private-canary')));
    expect(utf8.decode(wire), isNot(contains(conversation)));
    await app.flush();
    expect(mailbox.received.single['body']['text'], 'private-canary');
    expect(mailbox.received.single['scope'], scope);
    final event = <String, dynamic>{
      'eventId': root,
      'sequence': 1,
      'createdAt': 1,
      'type': 'message_created',
      'gatewayId': 'gw-vector',
      'channelId': root,
      'conversationId': conversation,
      'messageId': message,
      'direction': 'hermes_to_app',
      'content': 'reply',
      'metadata': {'version': 1, 'contentKind': 'text', 'textFormat': 'plain'},
      'conversation': {
        'channelId': root,
        'conversationId': conversation,
        'gatewayId': 'gw-vector',
        'threadId': conversation,
        'legacyChannelId': null,
        'parentConversationId': null,
        'title': null,
        'origin': 'user',
        'jobId': null,
        'lifecycle': 'active',
        'createdAt': 1,
        'updatedAt': 1,
        'revision': 1,
      },
    };
    await app.receive(
      await connector.queue({
        'kind': 'app_v3',
        'operation': 'event',
        'request_id': 'bb' * 16,
        'scope': null,
        'body': event,
        'preview': null,
      }, now: 1),
    );
    final inbox = await app.pending();
    expect(inbox.single['body']['conversationId'], conversation);
    expect(inbox.single['body']['content'], 'reply');
    await app.applied(inbox.single);
    expect(await app.pending(), isEmpty);
  });

  test('cursor ACK retries retain only the latest unadmitted owner', () async {
    final requestIds = [
      for (var i = 1; i <= 20; i++) i.toRadixString(16).padLeft(32, '0'),
    ];
    for (final id in requestIds) {
      await app.enqueue(
        'app_ack',
        {'throughCursor': 1},
        requestId: id,
        resultOwner: const {'acknowledgedCursor': 0},
      );
    }

    final state = await store().readSnapshot();
    expect(protocolMap(state['durableResultOwners']).keys, [requestIds.last]);
    expect(
      protocolMap(state['pendingRequests']).keys,
      unorderedEquals(requestIds),
    );
  });

  test(
    'cursor ACK retry preserves admitted replies and other owners',
    () async {
      final admittedId = 'a1' * 16;
      final latestId = 'a2' * 16;
      final actionId = 'a3' * 16;
      final oldEpochId = 'a4' * 16;
      final noPendingId = 'a5' * 16;
      await app.enqueue(
        'actions',
        {
          'type': 'send_text',
          'channelId': root,
          'conversationId': conversation,
          'clientMessageId': message,
          'text': 'queued',
        },
        requestId: actionId,
        resultOwner: const {},
      );
      await app.enqueue(
        'app_ack',
        {'throughCursor': 1},
        requestId: admittedId,
        resultOwner: const {'acknowledgedCursor': 0},
      );
      final reply = <String, dynamic>{
        'kind': 'app_v3',
        'operation': 'app_ack_result',
        'request_id': admittedId,
        'scope': null,
        'preview': null,
        'body': {
          'protocolVersion': 3,
          'deviceGeneration': conversation,
          'throughCursor': 1,
        },
      };
      await app.receive(await connector.queue(reply, now: 1));
      await store().transaction((state) async {
        final owners = state['durableResultOwners'];
        owners[oldEpochId] = {...protocolMap(owners[actionId]), 'epoch': 0};
        owners[noPendingId] = {...protocolMap(owners[actionId])};
        final pending = state['pendingRequests'];
        pending[oldEpochId] = {...protocolMap(pending[actionId]), 'epoch': 0};
      });

      await app.enqueue(
        'app_ack',
        {'throughCursor': 2},
        requestId: latestId,
        resultOwner: const {'acknowledgedCursor': 0},
      );

      final owners = protocolMap(
        (await store().readSnapshot())['durableResultOwners'],
      );
      expect(owners.keys, unorderedEquals([actionId, admittedId, latestId]));
      expect(await app.pending(), [reply]);
      await app.applied(reply);
      final settled = await store().readSnapshot();
      expect(settled['durableResultOwners'][admittedId], isNull);
    },
  );

  test('mode downgrade refuses admission before mailbox gets bytes', () async {
    await store().transaction((s) async {
      s['mode'] = 'legacy';
    });
    await expectLater(
      app.enqueue('app_ack', {'throughCursor': 1}),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'code',
          'downgrade_refused',
        ),
      ),
    );
    expect(mailbox.received, isEmpty);
  });

  for (final code in ['stale_epoch', 'private_remote_canary']) {
    test(
      'authenticated media refusal retains safe classification $code',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final session = _RefusalMailbox(connector, code);
        final actor = HermesE2eGateway(
          transport: HermesE2eTransport(
            protocol: app.protocol,
            mailbox: session,
          ),
          mailbox: session,
          apply: (_) async => null,
          requireCurrent: () {},
        );
        addTearDown(actor.close);
        await expectLater(
          actor.request('media_status', {
            'mediaActionId': 'ef' * 16,
          }, requestId: 'a1' * 16),
          throwsA(
            predicate(
              (error) =>
                  error is HermesE2eRemoteRefusal &&
                  error.fields['connectorCode']?.encoded ==
                      (code == 'stale_epoch' ? code : 'other'),
            ),
          ),
        );
        final failures = logs.where(
          (line) =>
              line.contains('errorRuntimeType=') || line.contains('errorType='),
        );
        expect(failures, isNotEmpty);
        for (final line in failures) {
          expect(
            line,
            contains('connectorCode=${code == 'stale_epoch' ? code : 'other'}'),
          );
          expect(line, contains('operation=media_status'));
          expect(line, contains('requestId=${LogRef.opaque('a1' * 16).token}'));
          expect(line, contains('errorCode=hermes_connector_refused'));
          expect(line, isNot(contains('provider_timeout')));
          expect(line, isNot(contains('timedOut=true')));
        }
        expect(logs.join(), isNot(contains('private_remote_canary')));
        expect(session.closed, isTrue);
      },
    );
  }

  test('profile peer refusal is diagnosed and preserves the reader', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final session = _RefusalMailbox(
      connector,
      'device_profiles_peers_upgrade_required',
    );
    final actor = HermesE2eGateway(
      transport: HermesE2eTransport(protocol: app.protocol, mailbox: session),
      mailbox: session,
      apply: (_) async => null,
      requireCurrent: () {},
    );
    addTearDown(actor.close);
    for (final operation in ['device_profile_set', 'device_profiles']) {
      await expectLater(
        actor.request(
          operation,
          operation == 'device_profiles'
              ? {}
              : {'name': 'PRIVATE PROFILE', 'platform': 'linux'},
        ),
        throwsA(
          isA<HermesE2eRemoteRefusal>().having(
            (e) => e.isDeterministic,
            'deterministic',
            isTrue,
          ),
        ),
      );
      expect(session.closed, isFalse);
      expect(logs.join(), contains('operation=$operation'));
    }
    expect(
      logs.join(),
      contains('connectorCode=device_profiles_peers_upgrade_required'),
    );
    expect(logs.join(), contains('errorCode=hermes_connector_refused'));
    expect(logs.join(), contains('api.hermes_connect.degraded'));
    expect(logs.join(), isNot(contains('PRIVATE PROFILE')));
  });

  test('media uses a reserved blob and only publishes sealed chunks', () async {
    final session = _MediaMailbox(connector);
    final transport = HermesE2eTransport(
      protocol: app.protocol,
      mailbox: session,
    );
    final actor = HermesE2eGateway(
      transport: transport,
      mailbox: session,
      apply: (_) async => null,
      requireCurrent: () {},
    );
    addTearDown(actor.close);
    final bytes = utf8.encode('private-file-canary');
    final intent = <String, dynamic>{
      'accountGeneration': conversation,
      'gatewayGeneration': conversation,
      'deviceId': root,
      'deviceGeneration': conversation,
      'channelId': root,
      'conversationId': conversation,
      'clientMessageId': message,
      'direction': 'app_to_hermes',
      'mediaKind': 'document',
      'mime': 'text/plain',
      'filename': 'private.txt',
      'size': bytes.length,
      'declaredSha256': hex(await sha256(bytes)),
    };
    final media = HermesE2eMedia(actor);
    final manifest = await media.upload(
      actionId: 'ef' * 16,
      intent: intent,
      bytes: bytes,
    );
    expect(session.reserved, manifest['file_id']);
    expect(session.chunks.single.length, 65552);
    expect(
      utf8.decode(session.chunks.single, allowMalformed: true),
      isNot(contains('private-file-canary')),
    );
    expect((await VerifiedMedia.open(manifest, session.chunks)).bytes, bytes);
    final retry = await media.upload(
      actionId: 'ef' * 16,
      intent: intent,
      bytes: bytes,
    );
    expect(retry, manifest);
    expect(session.chunks[0], session.chunks[1]);
    await expectLater(
      media.upload(
        actionId: 'ef' * 16,
        intent: {...intent, 'filename': 'changed.txt'},
        bytes: bytes,
      ),
      throwsFormatException,
    );
  });

  group('a refused piece', () {
    final bytes = List<int>.generate(2 * 65536 + 10, (i) => i % 253);
    const limited = HermesBlobRateLimited(retryAfter: Duration(seconds: 9));
    late _PieceMailbox session;
    late HermesE2eGateway actor;
    var clock = 0;
    late HermesMediaUploadProgress progress;
    void open() {
      final opened = actor = HermesE2eGateway(
        transport: HermesE2eTransport(protocol: app.protocol, mailbox: session),
        mailbox: session,
        apply: (_) async => null,
        requireCurrent: () {},
      );
      addTearDown(opened.close);
    }

    setUp(() {
      session = _PieceMailbox(connector);
      open();
      clock = 0;
      progress = HermesMediaUploadProgress(() => clock);
    });
    Future<Map<String, dynamic>> upload(String actionId) async =>
        HermesE2eMedia(actor, progress: progress).upload(
          actionId: actionId,
          intent: await _intent(bytes),
          bytes: bytes,
        );
    Future<void> verified(Map<String, dynamic> manifest) async => expect(
      (await VerifiedMedia.open(manifest, [
        for (var i = 0; i < 3; i++) session.pieces[i]!,
      ])).bytes,
      bytes,
    );

    test('carries its wait, keeps the reader and resumes after the '
        'confirmed pieces', () async {
      session.refusals[1] = limited;
      await expectLater(
        upload('a1' * 16),
        throwsA(
          isA<HermesBlobRateLimited>().having(
            (e) => e.retryAfter,
            'retryAfter',
            const Duration(seconds: 9),
          ),
        ),
      );
      expect(session.puts, [0, 1]);

      final manifest = await upload('a1' * 16);

      expect(session.puts, [0, 1, 1, 2], reason: 'piece 0 is not sent again');
      await verified(manifest);
    });

    test('restarts from piece 0 on a reservation too old to trust', () async {
      session.refusals[1] = limited;
      await expectLater(upload('a2' * 16), throwsA(limited));
      clock += const Duration(hours: 12).inMilliseconds;

      await verified(await upload('a2' * 16));

      expect(session.puts, [0, 1, 0, 1, 2]);
    });

    test('restarts from piece 0 for a new file of the same action', () async {
      session.refusals[1] = limited;
      await expectLater(upload('a3' * 16), throwsA(limited));
      await HermesE2eMedia.retire(app.protocol.store, 'a3' * 16);

      await verified(await upload('a3' * 16));

      expect(session.puts, [0, 1, 0, 1, 2]);
    });

    test('restarts from piece 0 after an unrelated failure', () async {
      session.refusals[1] = const FormatException('blob_transport_refused');
      await expectLater(upload('a4' * 16), throwsFormatException);
      open(); // Such a failure still retires the reader, as before.

      await verified(await upload('a4' * 16));

      expect(session.puts, [0, 1, 0, 1, 2]);
    });
  });
}

class _Mailbox implements HermesMailbox {
  _Mailbox(this.connector);
  final ProtocolClient connector;
  final received = <Map<String, dynamic>>[];
  @override
  Future<void> publish(List<int> envelope) async {
    final p = await connector.receive(envelope);
    if (p != null) received.add(p);
  }
}

class _MediaMailbox implements HermesMailboxSession {
  _MediaMailbox(this.connector);
  final ProtocolClient connector;
  final frames = <Map<String, dynamic>>[];
  final replies = <Map<String, dynamic>>[];
  final chunks = <List<int>>[];
  final published = <String, String>{};
  Map<String, dynamic>? input;
  String? reserved;
  @override
  Future<void> publish(List<int> wire) async {
    expect(utf8.decode(wire), isNot(contains('private.txt')));
    final id = protocolMap(parseCanonical(wire))['header']['id'] as String;
    final hash = hex(await sha256(wire));
    if (published.containsKey(id)) {
      expect(published[id], hash);
      return;
    }
    published[id] = hash;
    final p = await connector.receive(wire);
    if (p == null || p['kind'] == 'delivery_ack') return;
    if (p['operation'] == 'media_intent') input = protocolMap(p['body']);
    final ready = p['operation'] == 'media_status';
    final body = <String, dynamic>{
      'protocolVersion': 3,
      'type': 'media_action_status',
      'gatewayId': 'gw-vector',
      'mediaActionId': input!['mediaActionId'],
      'mediaId': input!['manifest']['file_id'],
      'state': ready ? 'ready' : 'in_progress',
      'uploadIntent': input!['intent'],
      'sendIntent': null,
      'acceptedResult': null,
      'verifiedSha256': ready ? input!['manifest']['sha256'] : null,
    };
    replies.add(
      protocolMap(
        parseCanonical(
          await connector.queue({
            'kind': 'app_v3',
            'operation': 'media_result',
            'request_id': p['request_id'],
            'scope': null,
            'body': body,
            'preview': null,
          }, now: 1),
        ),
      ),
    );
  }

  @override
  void send(Map<String, dynamic> frame) {
    if (frame['type'] == 'erase') {
      frames.add({'type': 'erased'});
    } else if (frame['type'] == 'fetch') {
      frames.add({
        'type': 'batch',
        'envelopes': List.of(replies),
        'more': false,
      });
      replies.clear();
    } else if (frame['type'] == 'blob_reserve') {
      reserved = frame['file_id'] as String;
      frames.add({'type': 'blob_reserved'});
    } else {
      throw StateError('Unexpected mailbox operation');
    }
  }

  @override
  Future<Map<String, dynamic>> next() async => frames.removeAt(0);
  @override
  Future<List<int>?> blob(
    String method,
    String file,
    int index, {
    List<int>? sealed,
  }) async {
    expect(method, 'PUT');
    expect(file, reserved);
    expect(index, 0);
    chunks.add(List.of(sealed!));
    return null;
  }

  @override
  Future<void> close() async {}
}

/// Accepts any piece index and refuses chosen pieces once each.
class _PieceMailbox extends _MediaMailbox {
  _PieceMailbox(super.connector);
  final puts = <int>[];
  final pieces = <int, List<int>>{};

  /// What the relay's answer to a piece becomes on its next attempt.
  final refusals = <int, Object>{};
  @override
  Future<List<int>?> blob(
    String method,
    String file,
    int index, {
    List<int>? sealed,
  }) async {
    expect(method, 'PUT');
    expect(file, reserved);
    puts.add(index);
    final refusal = refusals.remove(index);
    if (refusal != null) throw refusal;
    pieces[index] = List.of(sealed!);
    return null;
  }
}

Future<Map<String, dynamic>> _intent(List<int> bytes) async => {
  'accountGeneration': conversation,
  'gatewayGeneration': conversation,
  'deviceId': root,
  'deviceGeneration': conversation,
  'channelId': root,
  'conversationId': conversation,
  'clientMessageId': message,
  'direction': 'app_to_hermes',
  'mediaKind': 'document',
  'mime': 'application/octet-stream',
  'filename': 'private.bin',
  'size': bytes.length,
  'declaredSha256': hex(await sha256(bytes)),
};

class _QuarantineWriteFault extends MapBase<String, String> {
  final _values = <String, String>{};
  @override
  String? operator [](Object? key) => _values[key];
  @override
  void operator []=(String key, String value) {
    if (key.endsWith('gw-vector.state') &&
        jsonDecode(value)['quarantinedEvents'] != null) {
      throw StateError('private-canary');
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

class _RefusalMailbox extends _MediaMailbox {
  _RefusalMailbox(super.connector, this.code);
  final String code;
  bool closed = false;
  @override
  Future<void> publish(List<int> wire) async {
    final id = protocolMap(parseCanonical(wire))['header']['id'] as String;
    final hash = hex(await sha256(wire));
    if (published.containsKey(id)) {
      expect(published[id], hash);
      return;
    }
    published[id] = hash;
    final p = await connector.receive(wire);
    if (p == null || p['kind'] == 'delivery_ack') return;
    replies.add(
      protocolMap(
        parseCanonical(
          await connector.queue({
            'kind': 'app_v3',
            'operation': 'error',
            'request_id': p['request_id'],
            'scope': null,
            'body': {'code': code, 'retry_after_ms': null},
            'preview': null,
          }, now: 1),
        ),
      ),
    );
  }

  @override
  Future<void> close() async {
    closed = true;
  }
}
