// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:drift/native.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_mailbox.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_runtime.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

const root = '11111111-1111-4111-8111-111111111111';
const generation = '22222222-2222-4222-8222-222222222222';
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'signed mailbox list/select/page, cancel/resume and restart use saved progress',
    () async {
      final f = await _fixture();
      addTearDown(f.close);
      final listed = await f.runtime.listHistory('gw-vector');
      final session = listed['sessions'][0];
      const job = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
      await f.runtime.beginHistoryImport(
        'gw-vector',
        session: session['session'] as String,
        job: job,
        run: 'run-fixture',
        runTotal: 2,
      );
      final id = (await f.db.select(f.db.hermesChannelBindings).get())
          .singleWhere((r) => r.origin == 'history_import')
          .conversationId;
      await f.runtime.historyImportRequest('gw-vector', {
        'command': 'cancel',
        'job': job,
      });
      expect((await f.repo.historyImportCheckpoint(id))!['state'], 'cancelled');
      await f.runtime.close();
      f.runtime = f.makeRuntime();
      await f.runtime.start(_routes);
      await f.runtime.historyImportRequest('gw-vector', {
        'command': 'resume',
        'job': job,
      });
      await f.runtime.nextHistoryImportPage('gw-vector', id);
      expect((await f.repo.historyImportCheckpoint(id))!['state'], 'complete');
      expect((await f.repo.historyImportCheckpoint(id))!['run'], 'run-fixture');
      expect((await f.repo.historyImportCheckpoint(id))!['runTotal'], 2);
      final messages = await f.db.select(f.db.messages).get();
      expect(messages.single.content, 'Fixture 🦀');
      expect(messages.single.role.name, 'user');
      final state = await f.appStore.readSnapshot();
      expect(state['historyRequests'], isEmpty);
    },
  );

  test(
    'unsolicited history does not import; remote rejection logs and clears pending work',
    () async {
      final f = await _fixture();
      addTearDown(f.close);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await f.mailbox.reply('history_import_v1_result', f.mailbox.begin);
      await (await f.runtime.gateway('gw-vector')).poll();
      expect(
        (await f.db.select(f.db.hermesChannelBindings).get()).where(
          (r) => r.origin == 'history_import',
        ),
        isEmpty,
      );
      f.mailbox.reject = true;
      await expectLater(
        f.runtime.beginHistoryImport(
          'gw-vector',
          session: 'private-canary',
          job: 'a' * 32,
        ),
        throwsA(isA<Exception>()),
      );
      expect(logs.join(), contains('event=api.history_import.failed'));
      expect(logs.join(), contains('errorCode=async_read_failed'));
      expect(logs.join(), isNot(contains('private-canary')));
      expect((await f.appStore.readSnapshot())['historyRequests'], isEmpty);
      expect(
        ((await f.appStore.readSnapshot())['inbox'] as List).where(
          (row) => row['payload']['operation'] == 'error',
        ),
        isEmpty,
      );
    },
  );

  test('a wrong session reply logs and saves no import', () async {
    final f = await _fixture();
    addTearDown(f.close);
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await expectLater(
      f.runtime.beginHistoryImport(
        'gw-vector',
        session: 'wrong-session',
        job: 'a' * 32,
      ),
      throwsA(isA<Exception>()),
    );
    expect(logs.join(), contains('event=api.history_import.failed'));
    expect(logs.join(), contains('errorCode=agent_session_persist_failed'));
    expect(
      (await f.db.select(f.db.hermesChannelBindings).get()).where(
        (r) => r.origin == 'history_import',
      ),
      isEmpty,
    );
  });

  for (final queued in [false, true]) {
    test('restart recovers a saved import intent (queued=$queued)', () async {
      final f = await _fixture();
      addTearDown(f.close);
      final actor = await f.runtime.gateway('gw-vector');
      const id = 'dddddddddddddddddddddddddddddddd';
      final body = <String, dynamic>{
        'command': 'begin',
        'job': 'a' * 32,
        'session': f.mailbox.begin['session']['session'],
      };
      await f.appStore.transaction((state) async {
        state['historyRequests'] = {id: body};
        state['historyImportRuns'] = {
          body['job']: {'run': 'recovered-run', 'runTotal': 3},
        };
      });
      if (queued) {
        await actor.transport.enqueue('history_import_v1', body, requestId: id);
      }
      await f.runtime.close();
      f.runtime = f.makeRuntime();
      await f.runtime.start(_routes);
      final imports = (await f.db.select(f.db.hermesChannelBindings).get())
          .where((r) => r.origin == 'history_import');
      expect(imports, hasLength(1));
      expect(
        (await f.repo.historyImportCheckpoint(
          imports.single.conversationId,
        ))!['run'],
        'recovered-run',
      );
      expect(
        (await f.repo.historyImportCheckpoint(
          imports.single.conversationId,
        ))!['runTotal'],
        3,
      );
      final state = await f.appStore.readSnapshot();
      expect(state['historyRequests'], isEmpty);
      expect(
        (state['inbox'] as List).where(
          (row) => row['payload']['operation'] == 'history_import_v1_result',
        ),
        isEmpty,
      );
      await f.runtime.nextHistoryImportPage(
        'gw-vector',
        imports.single.conversationId,
      );
      expect(await f.db.select(f.db.messages).get(), hasLength(1));
    });
  }
  test(
    'malformed saved intent logs a recovery error and imports nothing',
    () async {
      final f = await _fixture();
      addTearDown(f.close);
      await f.appStore.transaction((state) async {
        state['historyRequests'] = {
          'd' * 32: {'command': 'private-canary'},
        };
      });
      await f.runtime.close();
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      f.runtime = f.makeRuntime();
      await f.runtime.start(_routes);
      expect(
        logs.join(),
        contains('event=api.history_import.failed operation=request_recovery'),
      );
      expect(logs.join(), contains('errorCode=async_read_failed'));
      expect(logs.join(), isNot(contains('private-canary')));
      expect(
        (await f.db.select(f.db.hermesChannelBindings).get()).where(
          (r) => r.origin == 'history_import',
        ),
        isEmpty,
      );
    },
  );
  test('timeout remains an unknown outcome with its own event', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final runtime = HermesE2eRuntime(
      identity: const LocalDataIdentity.guest(),
      repository: DriftHermesMessengerRepository(db),
      requireCurrent: () => throw TimeoutException('private-canary'),
    );
    await expectLater(
      runtime.listHistory('gw-vector'),
      throwsA(isA<TimeoutException>()),
    );
    expect(logs.join(), contains('event=api.history_import.timed_out'));
    expect(logs.join(), isNot(contains('event=api.history_import.failed')));
    expect(logs.join(), isNot(contains('private-canary')));
  });
}

const _routes = <String, dynamic>{
  'gw-vector': {
    'mode': 'e2e_v1',
    'url': 'wss://mailbox.example/e2e/v1',
    'routing': 'embedded',
  },
};

class _Fixture {
  _Fixture(this.db, this.repo, this.mailbox, this.appStore);
  final AppDatabase db;
  final DriftHermesMessengerRepository repo;
  final _Mailbox mailbox;
  final SecureProtocolStore appStore;
  late HermesE2eRuntime runtime;
  HermesE2eRuntime makeRuntime() => HermesE2eRuntime(
    identity: const LocalDataIdentity.guest(),
    repository: repo,
    requireCurrent: () {},
    connect:
        ({
          required url,
          required binding,
          required endpoint,
          required sign,
          required epoch,
          required routing,
          pairId,
          now,
        }) async => mailbox,
  );
  Future<void> close() async {
    await runtime.close();
    await db.close();
  }
}

Future<_Fixture> _fixture() async {
  FlutterSecureStorage.setMockInitialValues({});
  final fixture = protocolMap(
    jsonDecode(File('test/fixtures/protocol/e2e-v1.json').readAsStringSync()),
  );
  final list = protocolMap(fixture['list']),
      device = list['body']['devices'][0];
  SecureProtocolStore store(ProtocolRecord record) => SecureProtocolStore(
    identity: const LocalDataIdentity.guest(),
    binding: 'gw-vector',
    record: record,
    requireCurrent: () {},
  );
  await store(ProtocolRecord.authority).transaction((s) async {
    s.addAll({
      'signing': base64Encode(
        unhex(fixture['keys']['devices'][0]['sign_seed']),
      ),
      'encryption': base64Encode(
        unhex(fixture['keys']['devices'][0]['enc_seed']),
      ),
      'endpoint': device['id'],
      'keyId': device['key_id'],
      'admin': device['admin'],
    });
  });
  await store(ProtocolRecord.state).transaction(
    (s) => pinDeviceList(s, list, list['body']['owner_key'] as String),
  );
  await HermesE2eGatewayStore(
    identity: const LocalDataIdentity.guest(),
    requireCurrent: () {},
  ).paired(
    store(ProtocolRecord.state),
    url: 'wss://mailbox.example/e2e/v1',
    routing: 'embedded',
  );
  final key = await Ed25519().newKeyPairFromSeed(
    unhex(fixture['keys']['connector_sign_seed']),
  );
  final connector = ProtocolClient(
    store: SecureProtocolStore(
      identity: LocalDataIdentity.authenticated('fake-import-connector'),
      binding: 'gw-vector',
      requireCurrent: () {},
    ),
    endpoint: list['body']['connector']['id'] as String,
    recipientKey: await HpkeRecipient.fromSeed(
      unhex(fixture['keys']['connector_enc_seed']),
    ),
    sign: (b) => Ed25519().sign(b, keyPair: key),
    validatePayload: (_, _) {},
  );
  await connector.installList(list, list['body']['owner_key'] as String);
  final mailbox = _Mailbox(connector);
  await mailbox.reply('device_scope', {
    'endpoint': device['id'],
    'scope': {
      'deviceId': root,
      'deviceGeneration': generation,
      'capabilityRevision': 1,
    },
  });
  final db = AppDatabase.forTesting(NativeDatabase.memory());
  final f = _Fixture(
    db,
    DriftHermesMessengerRepository(db),
    mailbox,
    store(ProtocolRecord.state),
  );
  f.runtime = f.makeRuntime();
  await f.runtime.start(_routes);
  return f;
}

class _Mailbox implements HermesMailboxSession {
  _Mailbox(this.connector);
  final ProtocolClient connector;
  final frames = <Map<String, dynamic>>[], envelopes = <Map<String, dynamic>>[];
  final vectors = protocolMap(
    jsonDecode(
      File('protocol/vectors/history-import-v1.json').readAsStringSync(),
    ),
  );
  bool reject = false;
  final published = <String, String>{};
  Map<String, dynamic> get begin =>
      protocolMap(vectors['results']['positive'][1]);
  Future<void> reply(
    String operation,
    Map<String, dynamic> body, {
    String? requestId,
  }) async {
    envelopes.add(
      protocolMap(
        parseCanonical(
          await connector.queue({
            'kind': 'app_v3',
            'operation': operation,
            'request_id': requestId ?? hex(randomBytes(16)),
            'scope': null,
            'body': body,
            'preview': null,
          }, now: 1),
        ),
      ),
    );
  }

  @override
  Future<void> publish(List<int> wire) async {
    expect(utf8.decode(wire), isNot(contains('private-canary')));
    final id = protocolMap(parseCanonical(wire))['header']['id'] as String;
    final hash = hex(await sha256(wire));
    if (published.containsKey(id)) {
      expect(published[id], hash);
      return;
    }
    published[id] = hash;
    final p = await connector.receive(wire);
    if (p == null || p['kind'] == 'delivery_ack') {
      return;
    }
    final b = protocolMap(p['body']);
    Map<String, dynamic> body;
    String op;
    switch (p['operation']) {
      case 'agent_profile_v1':
        op = 'error';
        body = {'code': 'unsupported_operation', 'retry_after_ms': null};
      case 'protocol':
        op = 'protocol_result';
        body = {
          'protocolVersion': 3,
          'capabilities': [
            'typed_text_actions',
            'typed_text_events',
            'history_gaps',
            'conversation_threads',
          ],
          'actions': ['send_text'],
          'eventTypes': ['message_created', 'message_edited'],
        };
      case 'conversations':
        op = 'conversations_result';
        body = {
          'protocolVersion': 3,
          'deviceGeneration': generation,
          'capabilityRevision': 1,
          'topologyRevision': 1,
          'conversations': [
            {
              'gatewayId': 'gw-vector',
              'channelId': root,
              'conversationId': root,
              'threadId': null,
              'legacyChannelId': root,
              'parentConversationId': null,
              'title': null,
              'origin': 'legacy',
              'jobId': null,
              'lifecycle': 'active',
              'createdAt': 1,
              'updatedAt': 1,
              'revision': 1,
            },
          ],
          'nextAfter': null,
        };
      case 'events':
        op = 'events_result';
        body = {
          'protocolVersion': 3,
          'deviceGeneration': generation,
          'kind': 'empty',
          'events': <Object?>[],
          'nextCursor': b['query']['after'],
        };
      case 'history_import_v1':
        op = reject ? 'error' : 'history_import_v1_result';
        if (reject) {
          body = {
            'code': 'history_session_unavailable',
            'retry_after_ms': null,
          };
        } else if (b['command'] == 'list') {
          body = protocolMap(vectors['results']['positive'][0]);
        } else if (b['command'] == 'page') {
          body = {
            ...protocolMap(vectors['results']['positive'][2]),
            'job': b['job'],
            'cursor': b['cursor'],
          };
        } else {
          body = {
            ...begin,
            'command': b['command'],
            'job': b['job'],
            'state': b['command'] == 'cancel' ? 'cancelled' : 'active',
          };
        }
      default:
        throw StateError('unexpected_test_operation');
    }
    await reply(op, body, requestId: p['request_id'] as String);
  }

  @override
  void send(Map<String, dynamic> f) {
    if (f['type'] == 'erase') {
      frames.add({'type': 'erased'});
    } else if (f['type'] == 'lists') {
      frames.add({'type': 'list_batch', 'lists': <Object?>[], 'more': false});
    } else if (f['type'] == 'fetch') {
      final rows = envelopes
          .where((e) => (e['header']['seq'] as int) > (f['after'] as int))
          .toList();
      frames.add({
        'type': 'batch',
        'envelopes': rows.take(f['limit'] as int).toList(),
        'more': rows.length > (f['limit'] as int),
      });
    } else {
      throw StateError('unexpected_test_frame');
    }
  }

  @override
  Future<Map<String, dynamic>> next() async => frames.removeAt(0);
  @override
  Future<void> close() async {}
  @override
  Future<List<int>?> blob(
    String method,
    String file,
    int index, {
    List<int>? sealed,
  }) async => throw StateError('no_import_media_fetch');
}
