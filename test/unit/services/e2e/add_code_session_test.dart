// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/e2e/add_code_session.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final v = protocolMap(
    jsonDecode(
      File('protocol/vectors/trusted-add-code-v1.json').readAsStringSync(),
    ),
  );
  Map<String, dynamic> message(String kind, [int index = 0]) => protocolMap(
    (v['signatures'] as List)
        .where((s) => s['kind'] == kind)
        .elementAt(index)['message'],
  );
  final offer = protocolMap(v['offer']);
  final t = protocolMap(v['transcript']);
  final proof = <String, dynamic>{
    'transcript': t,
    'device_proof': v['values']['device_proof'],
    'connector_proof': v['values']['connector_proof'],
    'device_signature': message('pair-transcript')['signature'],
    'connector_signature': message('pair-transcript', 1)['signature'],
  };
  final result = <String, dynamic>{
    'approval': v['approval'],
    'plan_binding': v['plan'],
    'list': v['successor'],
    'receipt': message('commit-receipt'),
  };
  late SecureProtocolStore store;
  late List<String> logs;
  late int now;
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
    now = v['now'] as int;
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);
  Future<Signature> sign(String role, List<int> bytes) async {
    final pair = await Ed25519().newKeyPairFromSeed(unhex(v['seeds'][role]));
    try {
      return await Ed25519().sign(bytes, keyPair: pair);
    } finally {
      pair.destroy();
    }
  }

  AddCodeSession session({bool owner = false}) => AddCodeSession(
    store: store,
    sign: (bytes) => sign(owner ? 'owner' : 'device', bytes),
    owner: owner,
    now: () => now,
    actionId: () => owner
        ? v['approval']['body']['approval_action_id']
        : v['comparison']['body']['confirmation_action_id'],
  );
  Future<AddCodeSession> begin({bool owner = false}) async {
    if (owner) {
      await store.transaction(
        (s) => pinDeviceList(
          s,
          protocolMap(v['predecessor']),
          v['predecessor']['body']['owner_key'],
        ),
      );
    }
    final s = session(owner: owner);
    await s.begin(offer, protocolMap(v['device']), [
      protocolMap(v['predecessor']),
    ]);
    await s.proof(proof, 1, deviceNonce: v['device_nonce']);
    return s;
  }

  void blockedEvent(String operation) {
    expect(
      logs,
      contains(
        allOf(
          contains('stage=add_code_r6'),
          contains('operation=$operation'),
          contains('state=blocked'),
          contains('errorRuntimeType='),
          contains('errorCode='),
        ),
      ),
    );
  }

  test('unpainted SAS refuses confirmation with a stable proof code', () async {
    final s = await begin();
    await expectLater(s.confirm(1), throwsFormatException);
    expect((await store.readSnapshot())['addCode']['localConsent'], isNull);
    expect(
      logs,
      contains(
        allOf(
          contains('event=api.add_code.blocked'),
          contains('operation=comparison'),
          contains('reason=invalid_proof'),
          contains('errorCode=e2e_code_proof'),
        ),
      ),
    );
  });
  test('B confirms durably before receipt can install an agent', () async {
    final s = await begin();
    expect(await s.presented(1), message('ready'));
    expect(await s.confirm(1), v['comparison']);
    final saved = (await store.readSnapshot())['addCode'];
    expect(saved['localConsent'], 1);
    expect(saved['comparison'], v['comparison']);
    await s.acceptCommitted(result, 1);
    expect((await store.readSnapshot())['mode'], 'e2e_v1');
    expect((await store.readSnapshot())['list'], v['successor']);
    await session().acceptCommitted(result, 1);
    expect((await store.readSnapshot())['list'], v['successor']);
  });
  test(
    'counterfeit connector receipt cannot supply local B comparison',
    () async {
      final s = await begin();
      await s.presented(1);
      // Even otherwise valid signed approval, exact B keys and receipt under a
      // self-consistent provisional root cannot create the missing human tap.
      await store.transaction((state) async {
        state['addCode']['comparison'] = v['comparison'];
      });
      await expectLater(s.acceptCommitted(result, 1), throwsFormatException);
      expect((await store.readSnapshot())['mode'], isNull);
      blockedEvent('receipt');
    },
  );
  test('A presents SAS before B confirms but cannot approve early', () async {
    final s = await begin(owner: true);
    await s.observeReady(message('ready'), 1);
    await expectLater(s.approve(1), throwsFormatException);
    blockedEvent('approval');
    await s.observeComparison(protocolMap(v['comparison']), 1);
    expect((await store.readSnapshot())['addCode']['approval'], isNull);
    expect(await s.approve(1), v['approval']);
  });
  test(
    'mismatch on B survives restart and blocks a late valid receipt',
    () async {
      final s = await begin();
      await s.presented(1);
      await s.confirm(1);
      await s.reject(1, mismatch: true);
      final restarted = session();
      await expectLater(
        restarted.acceptCommitted(result, 1),
        throwsFormatException,
      );
      await expectLater(restarted.confirm(1), throwsFormatException);
      final state = await store.readSnapshot();
      expect(state['addCode']['fence'], 'sas_mismatch');
      expect(state['addCode']['localConsent'], isNull);
      expect(state['mode'], isNull);
      blockedEvent('receipt');
    },
  );
  test(
    'A mismatch invalidates previously saved approval across restart',
    () async {
      final s = await begin(owner: true);
      await s.observeReady(message('ready'), 1);
      await s.observeComparison(protocolMap(v['comparison']), 1);
      await s.approve(1);
      await s.reject(1, mismatch: true);
      await expectLater(session(owner: true).approve(1), throwsFormatException);
      expect((await store.readSnapshot())['addCodeContentBlocked'], isTrue);
      blockedEvent('approval');
    },
  );
  test(
    'expiry prevents consent; a timely committed receipt survives expiry',
    () async {
      final s = await begin();
      await s.presented(1);
      now = offer['body']['invitation']['body']['qr']['expires'];
      await expectLater(s.confirm(1), throwsFormatException);
      blockedEvent('comparison');
      now = v['now'];
      await s.confirm(1);
      now = offer['body']['invitation']['body']['qr']['expires'];
      await session().acceptCommitted(result, 1);
      expect((await store.readSnapshot())['mode'], 'e2e_v1');
    },
  );
  test(
    'stale generation and proof tampering are diagnosed and rejected',
    () async {
      final s = await begin();
      await expectLater(s.presented(2), throwsFormatException);
      await expectLater(
        s.proof(
          {...proof, 'connector_proof': '00' * 32},
          1,
          deviceNonce: v['device_nonce'],
        ),
        throwsFormatException,
      );
      blockedEvent('ready');
      blockedEvent('proof');
    },
  );
  test('receipt replay under a changed plan fails closed', () async {
    final s = await begin();
    await s.presented(1);
    await s.confirm(1);
    final altered = protocolMap(jsonDecode(jsonEncode(result)));
    altered['receipt']['body']['plan_id'] = 'ab' * 16;
    await expectLater(s.acceptCommitted(altered, 1), throwsFormatException);
    expect((await store.readSnapshot())['mode'], isNull);
    blockedEvent('receipt');
  });
  test(
    'foreground rejection fences other handles before journal I/O',
    () async {
      final s = await begin();
      await s.presented(1);
      await s.confirm(1);
      await s.acceptCommitted(result, 1);
      final reader = store.related(ProtocolRecord.state);
      final stale = await reader.readSnapshot();
      await reader.requireAddCodeAdmission(stale);
      store.blockAddCode();
      await expectLater(
        reader.requireAddCodeAdmission(stale),
        throwsFormatException,
      );
      await s.reject(1, mismatch: false);
      expect(
        logs,
        contains(allOf(contains('operation=rejection'), contains('state=ok'))),
      );
    },
  );
  test(
    'operation rejection journal blocks admission before binding recovery',
    () async {
      final s = await begin();
      await s.presented(1);
      await s.confirm(1);
      await s.acceptCommitted(result, 1);
      final stale = await store.readSnapshot();
      final routes = HermesE2eGatewayStore(
        identity: const LocalDataIdentity.guest(),
        requireCurrent: () {},
      );
      await routes.paired(
        store,
        url: 'wss://mailbox.example/e2e/v1',
        routing: 'hosted',
      );
      final joining = SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: 'gw-add-code-local',
        requireCurrent: () {},
      );
      await joining.transaction((snapshot) async {
        snapshot['joining'] = {
          'offerHash': stale['addCode']['offerHash'],
          'rejection': 'user_cancelled',
        };
      });
      final restarted = store.related(ProtocolRecord.state);
      await expectLater(
        restarted.requireAddCodeAdmission(stale),
        throwsFormatException,
      );
      expect(await routes.gateways(), isEmpty);
      expect(
        logs,
        contains(
          allOf(contains('state=route_blocked'), contains('errorCode=')),
        ),
      );
    },
  );
  test(
    'durable rejection intent repairs a failed main-state write on restart',
    () async {
      final active = await begin();
      await active.presented(1);
      await active.confirm(1);
      final journal = store.related(ProtocolRecord.addCodeRejection);
      var boundaries = 0;
      final uncertain = SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: store.binding,
        requireCurrent: () {
          if (++boundaries > 1) {
            throw StateError('simulated_commit_interruption');
          }
        },
      );
      final rejecting = AddCodeSession(
        store: uncertain,
        rejectionJournal: journal,
        sign: (bytes) => sign('device', bytes),
        owner: false,
        now: () => now,
      );
      await expectLater(rejecting.reject(1, mismatch: false), throwsStateError);
      expect((await store.readSnapshot())['addCode']['localConsent'], 1);
      final recovered = AddCodeSession(
        store: store,
        rejectionJournal: journal,
        sign: (bytes) => sign('device', bytes),
        owner: false,
        now: () => now,
      );
      await expectLater(
        recovered.acceptCommitted(result, 1),
        throwsFormatException,
      );
      final state = await store.readSnapshot();
      expect(state['addCode']['fence'], 'user_cancelled');
      expect(state['addCode']['localConsent'], isNull);
      expect(state['addCodeContentBlocked'], isTrue);
      blockedEvent('rejection');
      blockedEvent('receipt');
    },
  );
  test(
    'content admission reads rejection journal even with a stale paired snapshot',
    () async {
      final active = await begin();
      await active.presented(1);
      await active.confirm(1);
      await active.acceptCommitted(result, 1);
      final snapshot = await store.readSnapshot();
      await store.requireAddCodeAdmission(snapshot);
      await store.related(ProtocolRecord.addCodeRejection).transaction((
        s,
      ) async {
        s['intents'] = {
          snapshot['addCode']['offerHash']: {
            'reason': 'user_cancelled',
            'generation': 2,
          },
        };
      });
      await expectLater(
        store.requireAddCodeAdmission(snapshot),
        throwsFormatException,
      );
    },
  );
  test(
    'exported logs contain neither codes nor any cryptographic context',
    () async {
      final s = await begin();
      await s.presented(1);
      await s.confirm(1);
      await s.reject(1, mismatch: true);
      await expectLater(s.acceptCommitted(result, 1), throwsFormatException);
      final output = logs.join('\n');
      for (final secret in [
        v['code']['canonical'],
        v['values']['sas'],
        v['ticket']['ticket_key'],
        offer['body']['sas_commitment'],
        offer['body']['invitation']['body']['qr']['secret'],
        v['comparison']['signature'],
      ]) {
        expect(output, isNot(contains(secret)));
      }
      expect(output, contains('errorCode='));
    },
  );
}
