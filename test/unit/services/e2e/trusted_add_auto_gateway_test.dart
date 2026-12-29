// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_mailbox.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_transport.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

class _Member implements HermesMailboxSession {
  final replies = <Map<String, dynamic>>[];
  final sent = <Map<String, dynamic>>[];
  Map<String, dynamic>? notice;
  bool mismatch = false;
  int readers = 0, peak = 0;
  @override
  void send(Map<String, dynamic> f) {
    sent.add(f);
    if (notice != null) replies.add(notice!);
    replies.add({
      'type': 'add_auto_group_state',
      'group_id': f['group_id'],
      'route_hash': mismatch ? 'ff' * 32 : f['route_hash'],
      'state': 'registered',
      'r6_record_hash': null,
      'r7_record_hash': null,
    });
  }

  @override
  Future<Map<String, dynamic>> next() async {
    readers++;
    if (readers > peak) peak = readers;
    try {
      return replies.removeAt(0);
    } finally {
      readers--;
    }
  }

  @override
  Future<void> close() async {}
  @override
  Future<void> publish(List<int> wire) async => throw UnimplementedError();
  @override
  Future<List<int>?> blob(
    String m,
    String f,
    int i, {
    List<int>? sealed,
  }) async => throw UnimplementedError();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final v = protocolMap(
    jsonDecode(
      File('protocol/vectors/trusted-add-auto-v1-r7.json').readAsStringSync(),
    ),
  );
  late SecureProtocolStore store;
  late BindingKeys keys;
  late _Member mailbox;
  late HermesE2eGateway gateway;
  late List<String> logs;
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
    final self = (v['predecessor']['body']['devices'] as List).singleWhere(
      (d) => d['id'] == v['requester'],
    );
    await keys.store.transaction(
      (s) async => s.addAll({
        'signing': base64Encode(unhex(v['seeds']['survivor'])),
        'encryption': base64Encode(List.filled(32, 12)),
        'endpoint': self['id'],
        'keyId': self['key_id'],
        'admin': self['admin'],
      }),
    );
    await store.transaction((s) async {
      await pinDeviceList(
        s,
        protocolMap(v['predecessor']),
        v['predecessor']['body']['owner_key'],
      );
      s['r7AcceptedIdentity'] = {
        'endpoint': self['id'],
        'sign_key': self['sign_key'],
      };
      s['addAuto'] = {
        'owner': true,
        'group': v['ticket']['group_id'],
        'fence': null,
        'chain': [v['predecessor']],
      };
    });
    mailbox = _Member();
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
    final protocol = ProtocolClient(
      store: store,
      keys: keys,
      endpoint: self['id'],
      recipientKey: await keys.recipient(),
      sign: keys.sign,
      validatePayload: (_, _) {},
      addAutoEnabled: true,
    );
    gateway = HermesE2eGateway(
      transport: HermesE2eTransport(protocol: protocol, mailbox: mailbox),
      mailbox: mailbox,
      apply: (_) async => null,
      requireCurrent: () {},
    );
  });
  tearDown(() async {
    await gateway.close();
    AppLogger.instance.clearSessionSink();
  });
  test(
    'Notice interleaved with Inspect is persisted under the sole gateway reader',
    () async {
      final device = await keys.publicDevice();
      final connector = v['predecessor']['body']['connector'];
      final key = await Ed25519().newKeyPairFromSeed(
        unhex(v['seeds']['connector']),
      );
      try {
        final envelope = await buildEnvelope(
          {
            'v': 1,
            'mode': 'e2e_v1',
            'binding': 'gw-vector',
            'epoch': 1,
            'sender': connector['id'],
            'seq': 1,
            'id': 'aa' * 16,
            'time': v['now'],
            'notify_class': 'silent',
            'bucket': 2048,
            'nonce': 'bb' * 12,
            'recipients': [
              {'id': device['id'], 'key_id': device['key_id']},
            ],
          },
          {
            'kind': 'trusted_add_auto_v1',
            'revision': 7,
            'operation': 'group_ready',
            'body': v['ready'],
          },
          {
            'body': {
              ...protocolMap(v['predecessor']['body']),
              'devices': [device],
            },
          },
          (bytes) => Ed25519().sign(bytes, keyPair: key),
        );
        mailbox.notice = {
          'type': 'add_auto_notice',
          'group_id': v['ticket']['group_id'],
          'envelope': envelope,
        };
      } finally {
        key.destroy();
      }
      final result = await gateway.addAutoFrame({
        'type': 'add_auto_group_inspect',
        'group_id': v['ticket']['group_id'],
        'route_hash': 'cc' * 32,
      });
      expect(result['state'], 'registered');
      expect(mailbox.peak, 1);
      expect(
        (await store
            .readSnapshot())['addAuto']['notices']['group_ready']['body'],
        v['ready'],
      );
      expect(logs.join(), contains('event=add_auto.notice.ok'));
    },
  );
  test('unaccepted connector Notice cannot establish r7 state', () async {
    final device = await keys.publicDevice();
    final connector = v['predecessor']['body']['connector'];
    final key = await Ed25519().newKeyPairFromSeed(
      unhex(v['seeds']['connector']),
    );
    try {
      mailbox.notice = {
        'type': 'add_auto_notice',
        'group_id': v['ticket']['group_id'],
        'envelope': await buildEnvelope(
          {
            'v': 1,
            'mode': 'e2e_v1',
            'binding': store.binding,
            'epoch': 1,
            'sender': connector['id'],
            'seq': 1,
            'id': 'ab' * 16,
            'time': v['now'],
            'notify_class': 'silent',
            'bucket': 2048,
            'nonce': 'bc' * 12,
            'recipients': [
              {'id': device['id'], 'key_id': device['key_id']},
            ],
          },
          {
            'kind': 'trusted_add_auto_v1',
            'revision': 7,
            'operation': 'group_ready',
            'body': v['ready'],
          },
          {
            'body': {
              ...protocolMap(v['predecessor']['body']),
              'devices': [device],
            },
          },
          (bytes) => Ed25519().sign(bytes, keyPair: key),
        ),
      };
    } finally {
      key.destroy();
    }
    await store.transaction((s) async => s.remove('r7AcceptedIdentity'));
    await expectLater(
      gateway.addAutoFrame({
        'type': 'add_auto_group_inspect',
        'group_id': v['ticket']['group_id'],
        'route_hash': 'cc' * 32,
      }),
      throwsFormatException,
    );
    expect((await store.readSnapshot())['addAuto']['notices'], isNull);
    expect(logs.join(), contains('errorCode=upgrade_required'));
  });

  test(
    'synchronous capability fence blocks Put before socket dispatch',
    () async {
      final adapter = protocolMap(
        jsonDecode(
          File(
            'protocol/vectors/trusted-add-auto-v1-r7-adapter.json',
          ).readAsStringSync(),
        ),
      );
      final put = protocolMap(
        (adapter['frames'] as List).firstWhere(
          (f) => f['value']['type'] == 'add_auto_group_put',
        )['value'],
      );
      await store.transaction((s) async {
        s['r7Negotiated'] = {'list_hash': s['listHash']};
      });
      store.disableAddAutoCreation();
      await expectLater(gateway.addAutoFrame(put), throwsFormatException);
      expect(mailbox.sent, isEmpty);
      expect(logs.join(), contains('errorCode=upgrade_required'));
    },
  );
  test(
    'mismatched correlated raw reply is diagnosed and cannot satisfy Inspect',
    () async {
      mailbox.mismatch = true;
      await expectLater(
        gateway.addAutoFrame({
          'type': 'add_auto_group_inspect',
          'group_id': v['ticket']['group_id'],
          'route_hash': 'cc' * 32,
        }),
        throwsFormatException,
      );
      expect(logs.join(), contains('errorCode=receipt_mismatch'));
      expect((await store.readSnapshot())['addAuto']['notices'], isNull);
    },
  );
}
