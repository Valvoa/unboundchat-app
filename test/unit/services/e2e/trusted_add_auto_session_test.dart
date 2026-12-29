// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/protocol/trusted_add_auto.dart';
import 'package:unboundchat/services/e2e/trusted_add_auto_session.dart';
import 'package:unboundchat/services/e2e/trusted_add_auto_evidence_reader.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final v = protocolMap(
    jsonDecode(
      File('protocol/vectors/trusted-add-auto-v1-r7.json').readAsStringSync(),
    ),
  );
  final adapter = protocolMap(
    jsonDecode(
      File(
        'protocol/vectors/trusted-add-auto-v1-r7-adapter.json',
      ).readAsStringSync(),
    ),
  );
  Map<String, dynamic> m(dynamic x) => protocolMap(jsonDecode(jsonEncode(x)));
  Map<String, dynamic> frame(String type) => m(
    (adapter['frames'] as List).firstWhere(
      (f) => f['value']['type'] == type,
    )['value'],
  );
  late SecureProtocolStore store;
  late int now;
  late List<String> logs;
  var run = 0;
  Future<Signature> sign(String role, List<int> bytes) async {
    final pair = await Ed25519().newKeyPairFromSeed(unhex(v['seeds'][role]));
    try {
      return await Ed25519().sign(bytes, keyPair: pair);
    } finally {
      pair.destroy();
    }
  }

  TrustedAddAutoSession session({
    bool owner = true,
    TrustedAddAutoEvidenceReader? reader,
  }) => TrustedAddAutoSession(
    store: store,
    evidenceReader: reader,
    owner: owner,
    now: () => now,
    nonce: () => v['device_nonce'],
    deadlineNamespace: 'test$run',
    sign: (b) => sign(owner ? 'owner' : 'device', b),
    signEndpoint: (b) => sign(owner ? 'survivor' : 'device', b),
  );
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
    run++;
    now = v['now'];
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);
  Future<void> owner(TrustedAddAutoSession s) async {
    await store.transaction(
      (state) => pinDeviceList(
        state,
        m(v['predecessor']),
        v['predecessor']['body']['owner_key'],
      ),
    );
    await s.create(m(v['creation']), v['code'], [m(v['predecessor'])]);
  }

  Map<String, dynamic> bundle() => m(
    (adapter['bootstraps'] as List).firstWhere(
      (b) => b['value']['operation'] == 'offer_bundle',
    )['value']['body'],
  );
  Map<String, dynamic> authorization() => m(
    (adapter['bootstraps'] as List).firstWhere(
      (b) => b['value']['operation'] == 'authorization',
    )['value']['body'],
  );
  test(
    'rejected exact-ticket recovery material is erased at read retention',
    () async {
      final s = session(owner: false);
      await s.select(m(v['ticket']), m(v['device']));
      // Compatibility recovery for saved tickets predating TerminalAnchor.
      await store.transaction(
        (s) async => s['addAuto'].remove('terminalAnchor'),
      );
      await s.reject(1);
      expect(
        (await store.readSnapshot())['addAuto']['cancelRecovery'],
        isNotNull,
      );
      await expectLater(s.expireTicketRecovery(), throwsFormatException);
      expect(logs.join(), contains('event=add_auto.cleanup.blocked'));
      now += 800000;
      await s.expireTicketRecovery();
      final op = (await store.readSnapshot())['addAuto'];
      expect(op['cancelRecovery'], isNull);
      expect(op['state'], 'rejection_pending');
      expect(op['intent'], isNull);
      expect(op['fence'], 'user_cancelled');
    },
  );

  test(
    'saved approval reuses its signature while every replay checks the fence',
    () async {
      var signatures = 0;
      final s = TrustedAddAutoSession(
        store: store,
        owner: true,
        now: () => now,
        deadlineNamespace: 'reuse$run',
        sign: (bytes) async {
          signatures++;
          return sign('owner', bytes);
        },
        signEndpoint: (bytes) => sign('survivor', bytes),
      );
      await owner(s);
      await s.publication(bundle(), 1);
      final before = signatures;
      final approval = await s.authorize(authorization(), 1);
      expect(await s.authorize(authorization(), 1), approval);
      expect(await s.authorize(authorization(), 1), approval);
      expect(signatures - before, 1);
      await s.reject(1);
      await expectLater(s.authorize(authorization(), 1), throwsFormatException);
      expect(logs.join(), contains('errorCode=intent_invalidated'));
    },
  );

  test(
    'pending observation expires into a fresh signed read, never consent',
    () async {
      var elapsed = 0;
      final reader = TrustedAddAutoEvidenceReader(
        elapsed: () => elapsed,
        boot: 'test',
      );
      final s = session(reader: reader);
      await owner(s);
      final first = await s.evidenceRequest(1);
      await s.reject(1);
      elapsed = 64000;
      expect(await s.evidenceRequest(1), first);
      elapsed = 65000;
      final renewed = await s.evidenceRequest(1);
      expect(renewed['body']['request_id'], isNot(first['body']['request_id']));
      final before = m(first['body'])..remove('request_id');
      final after = m(renewed['body'])..remove('request_id');
      expect(after, before);
      await TrustedAddAuto.verifyMessage(
        'evidence-request',
        renewed,
        v['predecessor']['body']['devices'].singleWhere(
          (d) => d['id'] == v['requester'],
        )['sign_key'],
      );
      final op = (await store.readSnapshot())['addAuto'];
      expect(op['fence'], 'user_cancelled');
      expect(op['intent'], isNull);
      expect(logs.join(), contains('phase=recovery'));
      expect(logs.join(), contains('errorCode=idle_timeout'));
      await expectLater(s.authorize(authorization(), 1), throwsFormatException);
    },
  );

  test(
    'restart preserves the remaining observation lease without a new ID',
    () async {
      var elapsed = 0;
      final reader = TrustedAddAutoEvidenceReader(
        elapsed: () => elapsed,
        boot: 'first',
      );
      final s = session(reader: reader);
      await owner(s);
      final first = await s.evidenceRequest(1);
      elapsed = 30000;
      expect(await s.evidenceRequest(1), first);
      var recoveredElapsed = 0;
      final recovered = session(
        reader: TrustedAddAutoEvidenceReader(
          elapsed: () => recoveredElapsed,
          boot: 'recovered',
        ),
      );
      expect(await recovered.evidenceRequest(1), first);
      recoveredElapsed = 34999;
      expect(await recovered.evidenceRequest(1), first);
      recoveredElapsed = 35000;
      expect(
        (await recovered.evidenceRequest(1))['body']['request_id'],
        isNot(first['body']['request_id']),
      );
    },
  );

  test(
    'capability loss fences an owner signature already awaiting crypto',
    () async {
      final started = Completer<void>();
      final release = Completer<void>();
      var hold = false;
      final pending = TrustedAddAutoSession(
        store: store,
        owner: true,
        now: () => now,
        deadlineNamespace: 'test$run',
        sign: (bytes) async {
          if (hold) {
            started.complete();
            await release.future;
          }
          return sign('owner', bytes);
        },
        signEndpoint: (bytes) => sign('survivor', bytes),
      );
      await owner(pending);
      await pending.publication(bundle(), 1);
      hold = true;
      final approval = pending.authorize(authorization(), 1);
      await started.future;
      final disabled = session().disableCreation();
      release.complete();
      await expectLater(approval, throwsFormatException);
      await disabled;
      expect(
        logs.any(
          (line) =>
              line.contains('event=add_auto.negotiate.degraded') &&
              line.contains('errorCode=upgrade_required'),
        ),
        true,
      );
      expect((await store.readSnapshot())['addAuto']['approval'], isNull);
      expect(logs.join(), contains('errorCode=upgrade_required'));
    },
  );
  test(
    'archived rejected owner retains signed reads without changing foreground',
    () async {
      final original = session();
      await owner(original);
      await original.reject(1);
      await store.transaction((s) async {
        s['r7OwnerHistory'] = {v['ticket']['group_id']: s.remove('addAuto')};
        s['addAuto'] = {'foreground': 'new operation'};
      });
      final archived = TrustedAddAutoSession(
        store: store,
        owner: true,
        sign: (b) => sign('owner', b),
        signEndpoint: (b) => sign('survivor', b),
        now: () => now,
        archivedOwnerGroup: v['ticket']['group_id'],
      );
      final request = await archived.evidenceRequest(1);
      final terminalBody = {
        ...m(v['terminal']['body']),
        'selected_revision': null,
        'pair_id': null,
        'offer_hash': null,
        'transcript_hash': null,
        'plans': <Object?>[],
      };
      final terminal = {
        'body': terminalBody,
        'signature': hex(
          (await sign(
            'connector',
            TrustedAddAuto.signaturePayload('terminal-receipt', terminalBody),
          )).bytes,
        ),
      };
      final resultBody = {
        ...m(v['evidence_result']['body']),
        'request': request['body'],
        'state': 'noncommitted',
        'terminal': terminal,
        for (final field in [
          'acceptance',
          'approval',
          'start',
          'plan',
          'list',
          'receipt',
          'label',
          'metadata',
          'event',
        ])
          field: null,
      };
      final result = {
        'body': resultBody,
        'signature': hex(
          (await sign(
            'connector',
            TrustedAddAuto.signaturePayload('evidence-result', resultBody),
          )).bytes,
        ),
      };
      expect(await archived.evidence(result, 1), 'noncommitted');
      final state = await store.readSnapshot();
      expect(state['addAuto'], {'foreground': 'new operation'});
      expect(
        state['r7OwnerHistory'][v['ticket']['group_id']]['state'],
        'noncommitted',
      );
    },
  );
  test(
    'owner publication is exact after restart and requires Stored plus ready',
    () async {
      final s = session();
      await owner(s);
      final put = await s.publication(bundle(), 1);
      expect(await session().publication(bundle(), 1), put);
      expect(await s.visibleCode(1), isNull);
      await s.ready(m(v['ready']), 1);
      expect(await s.visibleCode(1), isNull);
      final stored = frame('add_auto_group_stored');
      stored['r6_record_hash'] = await hash(put['r6_record']);
      stored['r7_record_hash'] = await hash(put['r7_record']);
      await s.stored(stored, 1);
      expect(await session().visibleCode(1), v['code']);
    },
  );
  test('owner signs only exact acceptance and saved live intent', () async {
    final s = session();
    await owner(s);
    await s.publication(bundle(), 1);
    expect(await s.authorize(authorization(), 1), v['approval']);
    expect(await session().authorize(authorization(), 1), v['approval']);
    await s.reject(1);
    await expectLater(
      session().authorize(authorization(), 1),
      throwsFormatException,
    );
    expect(logs.join('\n'), contains('event=add_auto.authorize.blocked'));
    expect(logs.join('\n'), contains('errorCode=intent_invalidated'));
    expect(logs.join('\n'), isNot(contains(v['code'])));
    expect(logs.join('\n'), isNot(contains(v['label']['body']['name'])));
  });
  test(
    'joiner saves exact packet before send, verifies full chain before nonce',
    () async {
      final s = session(owner: false);
      final packet = await s.select(m(v['ticket']), m(v['device']));
      expect(
        await session(owner: false).select(m(v['ticket']), m(v['device'])),
        packet,
      );
      expect((await store.readSnapshot())['addAuto']['nonce'], isNull);
      final bad = m(v['ticket_result']);
      bad['body']['offer_request']['signature'] = '00' * 64;
      await expectLater(
        s.ticketResult(bad, [m(v['predecessor'])], 1),
        throwsFormatException,
      );
      expect((await store.readSnapshot())['addAuto']['nonce'], isNull);
      final request = (await store.readSnapshot())['addAuto']['ticketRequest'];
      final body = {
        ...m(v['ticket_result']['body']),
        'request_id': request['body']['request_id'],
      };
      final result = {
        'body': body,
        'mac': await resultMac(v['ticket']['ticket_key'], body),
      };
      final hello = await s.ticketResult(result, [m(v['predecessor'])], 1);
      expect(hello['device_nonce'], isNotNull);
      expect(
        await session(
          owner: false,
        ).ticketResult(result, [m(v['predecessor'])], 1),
        hello,
      );
      await s.reject(1);
      await expectLater(
        session(owner: false).ticketResult(result, [m(v['predecessor'])], 1),
        throwsFormatException,
      );
    },
  );
  test(
    'joiner acceptance and evidence install are fenced and restart-safe',
    () async {
      final s = session(owner: false);
      await s.select(m(v['ticket']), m(v['device']));
      final op = (await store.readSnapshot())['addAuto'];
      final body = {
        ...m(v['ticket_result']['body']),
        'request_id': op['ticketRequest']['body']['request_id'],
      };
      await s.ticketResult(
        {'body': body, 'mac': await resultMac(v['ticket']['ticket_key'], body)},
        [m(v['predecessor'])],
        1,
      );
      expect(
        await s.accept(
          m(v['challenge']),
          v['label']['body']['name'],
          v['label']['body']['platform'],
          1,
        ),
        {
          'proof': v['proof'],
          'label': v['label'],
          'acceptance': v['acceptance'],
        },
      );
      await s.planStart(m(v['start']), 1);
      final request = await s.evidenceRequest(
        1,
        requestId: v['evidence_request']['body']['request_id'],
      );
      expect(request, v['evidence_request']);
      expect(await session(owner: false).evidenceRequest(1), request);
      expect(await s.evidence(m(v['evidence_result']), 1), 'committed');
      final installed = await store.readSnapshot();
      expect(installed['listHash'], await hash(v['successor']));
      expect(installed['addAutoContentBlocked'], isFalse);
      await store.requireAddCodeAdmission(installed);
      final values = _InterruptingValues(
        await const FlutterSecureStorage().readAll(),
      );
      values.onWrite = (key, value) {
        if (key.endsWith('.addCodeRejection')) {
          throw StateError('synthetic_journal_failure');
        }
      };
      FlutterSecureStorage.setMockInitialValues(values);
      // A reconstructed session has not read its main record yet. Cancel must
      // fence every handle before its first asynchronous state/journal read.
      store = store.related(ProtocolRecord.state);
      await expectLater(session(owner: false).reject(1), throwsStateError);
      final reopened = store.related(ProtocolRecord.state);
      await expectLater(
        reopened.requireAddCodeAdmission(installed),
        throwsFormatException,
      );
      expect(logs.join('\n'), contains('errorCode=local_store_failed'));
      values.onWrite = null;
      await s.reject(1);
      await expectLater(
        store.requireAddCodeAdmission(await store.readSnapshot()),
        throwsFormatException,
      );
    },
  );
  test(
    'owner evidence uses saved endpoint signer and cancel erases bearer copies',
    () async {
      final s = session();
      await owner(s);
      await s.publication(bundle(), 1);
      await s.authorize(authorization(), 1);
      final request = await s.evidenceRequest(1);
      final current = v['predecessor']['body']['devices'] as List;
      final self = current.singleWhere((d) => d['id'] == v['requester']);
      await TrustedAddAuto.verifyMessage(
        'evidence-request',
        request,
        self['sign_key'],
      );
      await s.reject(1);
      final op = (await store.readSnapshot())['addAuto'];
      expect(op['bundle'], isNull);
      expect(op['authorization']['offer'], isNull);
      expect(op['cancel'], isNotNull);
      await TrustedAddAuto.verifyMessage(
        'cancel',
        m(op['cancel']),
        self['sign_key'],
      );
    },
  );
  test(
    'cancel during evidence verification wins before positive installation',
    () async {
      final s = session(owner: false);
      await s.select(m(v['ticket']), m(v['device']));
      final op = (await store.readSnapshot())['addAuto'];
      final body = {
        ...m(v['ticket_result']['body']),
        'request_id': op['ticketRequest']['body']['request_id'],
      };
      await s.ticketResult(
        {'body': body, 'mac': await resultMac(v['ticket']['ticket_key'], body)},
        [m(v['predecessor'])],
        1,
      );
      await s.accept(
        m(v['challenge']),
        v['label']['body']['name'],
        v['label']['body']['platform'],
        1,
      );
      await s.planStart(m(v['start']), 1);
      await s.evidenceRequest(
        1,
        requestId: v['evidence_request']['body']['request_id'],
      );
      final values = _InterruptingValues(
        await const FlutterSecureStorage().readAll(),
      );
      FlutterSecureStorage.setMockInitialValues(values);
      Future<void>? rejection;
      values.onRead = (key) {
        if (key.toString().endsWith('.addCodeRejection')) {
          values.onRead = null;
          rejection = s.reject(1);
        }
      };
      final outcome = await s.evidence(m(v['evidence_result']), 1);
      await rejection;
      expect(outcome, 'local_rejected');
      expect(logs.join('\n'), contains('event=add_auto.install.blocked'));
      expect(logs.join('\n'), contains('errorCode=local_rejected'));
      final saved = await store.readSnapshot();
      expect(saved['addAutoContentBlocked'], isTrue);
      await expectLater(
        store.requireAddCodeAdmission(saved),
        throwsFormatException,
      );
    },
  );
  test(
    'a later verified revoke settles old evidence without rolling pins back',
    () async {
      final saved = session();
      await owner(saved);
      await saved.publication(bundle(), 1);
      await saved.authorize(authorization(), 1);
      await saved.evidenceRequest(
        1,
        requestId: v['evidence_request']['body']['request_id'],
      );
      final next = m(v['successor']['body']);
      next['epoch'] = 3;
      next['previous'] = await hash(v['successor']);
      next['devices'] = (next['devices'] as List)
          .where((d) => d['id'] != v['device']['id'])
          .toList();
      var ordinal = 1;
      for (final d in [next['connector'], ...next['devices']]) {
        d['key_id'] = hex(List.filled(16, 210 + ordinal));
        d['enc_key'] = hex(List.filled(32, 210 + ordinal++));
      }
      final list = {
        'body': next,
        'signer': 'owner',
        'signature': hex(
          (await sign('owner', [
            ...domain('device-list'),
            ...canonical({'body': next, 'signer': 'owner'}),
          ])).bytes,
        ),
      };
      await store.transaction((s) async {
        await pinDeviceList(s, m(v['successor']), s['owner']);
        await pinDeviceList(s, list, s['owner']);
      });
      final result = m(v['evidence_result']);
      final request = (await store
          .readSnapshot())['addAuto']['evidenceRequest'];
      result['body']['request'] = request['body'];
      result['signature'] = hex(
        (await sign(
          'connector',
          TrustedAddAuto.signaturePayload(
            'evidence-result',
            protocolMap(result['body']),
          ),
        )).bytes,
      );
      expect(await session().evidence(result, 1), 'membership_superseded');
      final state = await store.readSnapshot();
      expect(state['listHash'], await hash(list));
      expect(state['addAuto']['state'], 'membership_superseded');
      expect(state['addAuto']['bundle'], isNull);
      expect(logs.join(), contains('errorCode=membership_superseded'));
    },
  );
  test(
    'noncommit requires the exact saved plan-start and cannot later install',
    () async {
      final s = session(owner: false);
      await s.select(m(v['ticket']), m(v['device']));
      final op = (await store.readSnapshot())['addAuto'];
      final body = {
        ...m(v['ticket_result']['body']),
        'request_id': op['ticketRequest']['body']['request_id'],
      };
      await s.ticketResult(
        {'body': body, 'mac': await resultMac(v['ticket']['ticket_key'], body)},
        [m(v['predecessor'])],
        1,
      );
      await s.accept(
        m(v['challenge']),
        v['label']['body']['name'],
        v['label']['body']['platform'],
        1,
      );
      await s.planStart(m(v['start']), 1);
      await s.evidenceRequest(
        1,
        requestId: v['evidence_request']['body']['request_id'],
      );
      final terminalBody = m(v['terminal']['body'])..['offer_hash'] = '00' * 32;
      final terminal = {
        'body': terminalBody,
        'signature': hex(
          (await sign(
            'connector',
            TrustedAddAuto.signaturePayload('terminal-receipt', terminalBody),
          )).bytes,
        ),
      };
      final b = m(v['evidence_result']['body'])
        ..['state'] = 'noncommitted'
        ..['terminal'] = terminal;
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
        b[key] = null;
      }
      Future<Map<String, dynamic>> signedResult() async => {
        'body': b,
        'signature': hex(
          (await sign(
            'connector',
            TrustedAddAuto.signaturePayload('evidence-result', b),
          )).bytes,
        ),
      };
      await expectLater(
        s.evidence(await signedResult(), 1),
        throwsFormatException,
      );
      expect(logs.join('\n'), contains('errorCode=scope_mismatch'));
      b['terminal'] = m(v['terminal']);
      expect(await s.evidence(await signedResult(), 1), 'noncommitted');
      await expectLater(
        session(owner: false).evidence(m(v['evidence_result']), 1),
        throwsFormatException,
      );
      expect((await store.readSnapshot())['list'], isNull);
    },
  );
  test(
    'publication mismatch cannot expose code; expiry cannot renew at restart',
    () async {
      final s = session();
      await owner(s);
      await s.publication(bundle(), 1);
      final bad = frame('add_auto_group_stored')..['route_hash'] = '00' * 32;
      await expectLater(s.stored(bad, 1), throwsFormatException);
      expect(await s.visibleCode(1), isNull);
      now = v['request']['body']['expires'];
      await expectLater(
        session().authorize(authorization(), 1),
        throwsFormatException,
      );
    },
  );
  for (final isOwner in [true, false]) {
    final boundaries = isOwner
        ? [
            'create',
            'publication',
            'stored',
            'ready',
            'authorize',
            'start',
            'read',
            'install',
            'reject',
          ]
        : ['select', 'result', 'accept', 'start', 'read', 'install', 'reject'];
    for (final boundary in boundaries) {
      test(
        'native write interruption: ${isOwner ? 'owner' : 'joiner'} $boundary',
        () async {
          if (isOwner) {
            await store.transaction(
              (state) => pinDeviceList(
                state,
                m(v['predecessor']),
                v['predecessor']['body']['owner_key'],
              ),
            );
          }
          TrustedAddAutoSession current() => session(owner: isOwner);
          final steps = <String, Future<dynamic> Function()>{
            if (isOwner) ...{
              'create': () => current().create(m(v['creation']), v['code'], [
                m(v['predecessor']),
              ]),
              'publication': () => current().publication(bundle(), 1),
              'stored': () async {
                final put = (await store.readSnapshot())['addAuto']['put'];
                final stored = frame('add_auto_group_stored')
                  ..['r6_record_hash'] = await hash(put['r6_record'])
                  ..['r7_record_hash'] = await hash(put['r7_record']);
                await current().stored(stored, 1);
              },
              'ready': () => current().ready(m(v['ready']), 1),
              'authorize': () => current().authorize(authorization(), 1),
            } else ...{
              'select': () => current().select(m(v['ticket']), m(v['device'])),
              'result': () async {
                final op = (await store.readSnapshot())['addAuto'];
                final body = {
                  ...m(v['ticket_result']['body']),
                  'request_id': op['ticketRequest']['body']['request_id'],
                };
                return current().ticketResult(
                  {
                    'body': body,
                    'mac': await resultMac(v['ticket']['ticket_key'], body),
                  },
                  [m(v['predecessor'])],
                  1,
                );
              },
              'accept': () => current().accept(
                m(v['challenge']),
                v['label']['body']['name'],
                v['label']['body']['platform'],
                1,
              ),
            },
            'start': () => current().planStart(m(v['start']), 1),
            'read': () => current().evidenceRequest(
              1,
              requestId: v['evidence_request']['body']['request_id'],
            ),
            'install': () async {
              final body = m(v['evidence_result']['body'])
                ..['request'] = (await store
                    .readSnapshot())['addAuto']['evidenceRequest']['body'];
              final signed = {
                'body': body,
                'signature': hex(
                  (await sign(
                    'connector',
                    TrustedAddAuto.signaturePayload('evidence-result', body),
                  )).bytes,
                ),
              };
              return current().evidence(signed, 1);
            },
            'reject': () => current().reject(1),
          };
          for (final step in boundaries.takeWhile((name) => name != boundary)) {
            await steps[step]!();
          }
          final values = _InterruptingValues(
            await const FlutterSecureStorage().readAll(),
          );
          FlutterSecureStorage.setMockInitialValues(values);
          values.onWrite = (key, value) {
            if (key.endsWith('.state')) {
              values.onWrite = null;
              values.valuesByKey[key] = value;
              throw StateError('synthetic_native_ack_lost');
            }
          };
          await expectLater(steps[boundary]!(), throwsStateError);
          String immutableSnapshot(Map<String, dynamic> state) {
            final snapshot = m(state);
            // Lease accounting advances elapsed time on exact read retries;
            // every signed request and all authority must remain byte-identical.
            if (boundary == 'read') {
              for (final slot in (snapshot['r7EvidenceReads'] as Map).values) {
                slot.remove('sample');
                slot.remove('wallSample');
                slot.remove('remaining');
                slot.remove('pollRemaining');
              }
            }
            return jsonEncode(snapshot);
          }

          final saved = immutableSnapshot(await store.readSnapshot());
          expect(logs.join('\n'), contains('errorCode=local_store_failed'));
          if (boundary == 'create' || boundary == 'select') {
            // An uncertain initial save cannot create a new elapsed witness.
            await expectLater(steps[boundary]!(), throwsFormatException);
          } else {
            await steps[boundary]!();
          }
          expect(immutableSnapshot(await store.readSnapshot()), saved);
        },
      );
    }
  }
  test(
    'selected B journals exact signed withdrawal before rejection or storage ACK recovery',
    () async {
      final b = session(owner: false);
      final packet = await b.select(m(v['ticket']), m(v['device']));
      final before = protocolMap((await store.readSnapshot())['addAuto']);
      final w = protocolMap(before['withdrawal']);
      expect(w['packet'], packet);
      expect(
        await verifySignature(v['device']['sign_key'], [
          ...TrustedAddAuto.domainBytes('packet-withdrawal'),
          ...canonical({
            'header': packet['header'],
            'packet_hash': await hash(packet),
          }),
        ], w['signature']),
        true,
      );
      await b.reject(1);
      final rejected = protocolMap((await store.readSnapshot())['addAuto']);
      expect(rejected['withdrawal'], w);
      expect(rejected['ticket'], isNull);
      expect(rejected['packet'], isNull);
      expect(rejected['cancelPacket'], isNull);
      expect(rejected['fence'], 'user_cancelled');
      await expectLater(
        b.ticketResult(m(v['ticket_result']), [m(v['predecessor'])], 1),
        throwsFormatException,
      );
      expect(logs.join(), contains('add_auto.proof.blocked'));
    },
  );
  test(
    'owner accepts selected-packet withdrawal terminal before Context',
    () async {
      final a = session();
      await owner(a);
      final request = await a.evidenceRequest(1);
      final terminalBody = {
        ...m(v['terminal']['body']),
        'selected_revision': null,
        'pair_id': null,
        'offer_hash': null,
        'transcript_hash': null,
        'plans': <Object?>[],
      };
      final resultBody = {
        ...m(v['evidence_result']['body']),
        'request': request['body'],
        'state': 'noncommitted',
        'terminal': {
          'body': terminalBody,
          'signature': hex(
            (await sign(
              'connector',
              TrustedAddAuto.signaturePayload('terminal-receipt', terminalBody),
            )).bytes,
          ),
        },
        for (final field in [
          'acceptance',
          'approval',
          'start',
          'plan',
          'list',
          'receipt',
          'label',
          'metadata',
          'event',
        ])
          field: null,
      };
      final result = {
        'body': resultBody,
        'signature': hex(
          (await sign(
            'connector',
            TrustedAddAuto.signaturePayload('evidence-result', resultBody),
          )).bytes,
        ),
      };
      expect(await a.evidence(result, 1), 'noncommitted');
      expect(await session().evidence(result, 1), 'noncommitted');
      final op = protocolMap((await store.readSnapshot())['addAuto']);
      expect(op['state'], 'noncommitted');
      expect(op['ticket'], isNull);
      expect(op['terminal']['body']['reason'], 'user_cancelled');
      expect(logs.join(), contains('add_auto.install.ok'));
    },
  );
}

Future<String> hash(Object? x) async => hex(await sha256(canonical(x)));

Future<String> resultMac(String k, Map<String, dynamic> b) =>
    TrustedAddAuto.ticketResultMac(k, b);

final class _InterruptingValues extends MapBase<String, String> {
  _InterruptingValues(this.valuesByKey);
  final Map<String, String> valuesByKey;
  void Function(Object?)? onRead;
  void Function(String, String)? onWrite;
  @override
  String? operator [](Object? key) {
    onRead?.call(key);
    return valuesByKey[key];
  }

  @override
  void operator []=(String key, String value) {
    onWrite?.call(key, value);
    valuesByKey[key] = value;
  }

  @override
  Iterable<String> get keys => valuesByKey.keys;
  @override
  void clear() => valuesByKey.clear();
  @override
  String? remove(Object? key) => valuesByKey.remove(key);
}
