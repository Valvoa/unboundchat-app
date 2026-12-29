// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:drift/drift.dart' show Value, BooleanExpressionOperators;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_android_fcm.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_mailbox.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_transport.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/test_database.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final fixture = protocolMap(
    jsonDecode(File('test/fixtures/protocol/e2e-v1.json').readAsStringSync()),
  );
  final list = protocolMap(fixture['list']);
  late ProtocolClient protocol;
  late Future<Signature> Function(List<int>) sign;
  late HermesAndroidFcmSignal tap;
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    final device = fixture['keys']['devices'][0];
    final phone = await Ed25519().newKeyPairFromSeed(
      unhex(device['sign_seed']),
    );
    final connector = await Ed25519().newKeyPairFromSeed(
      unhex(fixture['keys']['connector_sign_seed']),
    );
    sign = (bytes) => Ed25519().sign(bytes, keyPair: connector);
    protocol = ProtocolClient(
      store: SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: 'gw-vector',
        requireCurrent: () {},
      ),
      endpoint: device['id'],
      recipientKey: await HpkeRecipient.fromSeed(unhex(device['enc_seed'])),
      sign: (bytes) => Ed25519().sign(bytes, keyPair: phone),
      validatePayload: (payload, sender) => validateHermesE2ePayload(
        payload,
        sender: sender,
        endpoint: device['id'],
        connector: list['body']['connector']['id'],
        binding: 'gw-vector',
      ),
    );
    await protocol.installList(list, list['body']['owner_key']);
    tap = HermesAndroidFcmSignal.tap(
      eventType: 'unbound_relay_event',
      gatewayId: 'gw-vector',
      channelId: 'e2e',
      eventId: 'e2e:${device['id']}:1:1',
      cursor: 1,
    );
  });

  Future<Map<String, dynamic>> envelope(String notify, {bool desktop = true}) =>
      buildEnvelope(
        {
          'v': 1,
          'mode': 'e2e_v1',
          'binding': 'gw-vector',
          'epoch': 1,
          'sender': list['body']['connector']['id'],
          'seq': 1,
          'id': 'ab' * 16,
          'time': 1,
          'notify_class': notify,
          'bucket': 32768,
          'nonce': 'cd' * 12,
          'recipients': [
            for (final device in list['body']['devices'])
              {'id': device['id'], 'key_id': device['key_id']},
          ],
        },
        {
          'kind': 'app_v3',
          'operation': 'live',
          'request_id': 'ef' * 16,
          'scope': null,
          'preview': null,
          'body': {
            'type': 'live',
            'event': desktop
                ? {'version': 2, 'type': 'transient_status_reset'}
                : {
                    'version': 2,
                    'type': 'transient_status_clear',
                    'channelId': '11111111-1111-4111-8111-111111111111',
                    'conversationId': '22222222-2222-4222-8222-222222222222',
                  },
          },
        },
        list,
        sign,
      );

  test('only authenticated desktop attention content selects help', () async {
    for (final scenario in [
      (true, 'attention', true),
      (true, 'answer', false),
      (false, 'attention', false),
    ]) {
      final mailbox = _ReadMailbox(
        await envelope(scenario.$2, desktop: scenario.$1),
      );
      final before = canonicalString(await protocol.store.readSnapshot());
      expect(
        await authenticatedDesktopNotification(
          signal: tap,
          protocol: protocol,
          mailbox: mailbox,
        ),
        scenario.$3,
      );
      expect(mailbox.requests.single['after'], 0);
      expect(mailbox.requests.single['limit'], 1);
      expect(canonicalString(await protocol.store.readSnapshot()), before);
    }
  });

  test(
    'bad signature degrades and falls back after catch-up without content logs',
    () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final forged = await envelope('attention');
      forged['signature'] = '00' * 64;
      var caughtUp = false;
      final result = await resolveHermesE2eNotification(
        signal: tap,
        protocol: protocol,
        isCurrent: () => true,
        isDesktopAttention: () => authenticatedDesktopNotification(
          signal: tap,
          protocol: protocol,
          mailbox: _ReadMailbox(forged),
        ),
        catchUp: () async {
          caughtUp = true;
          await protocol.store.transaction((state) async {
            state['streams'] = {
              list['body']['connector']['id']: {'through': 1},
            };
          });
        },
        latestConversation: () async {
          expect(caughtUp, true);
          return 42;
        },
      );
      expect(result.desktopAttention, false);
      expect(result.conversationId, 42);
      expect(
        lines,
        contains(contains('event=api.agent_notification_route.degraded')),
      );
      expect(lines, contains(contains('reason=attention_lookup_unavailable')));
    },
  );

  test(
    'failed catch-up logs and uses the bounded latest-conversation fallback',
    () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final result = await resolveHermesE2eNotification(
        signal: tap,
        protocol: protocol,
        isCurrent: () => true,
        isDesktopAttention: () async => false,
        catchUp: () async => throw StateError('private-canary'),
        latestConversation: () async => 73,
      );
      expect(result.conversationId, 73);
      expect(lines, contains(contains('reason=catch_up_unavailable')));
      expect(lines, isNot(contains(contains('private-canary'))));
    },
  );

  test(
    'latest conversation query scopes binding, activity, ties and deletion',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final repository = DriftHermesMessengerRepository(db);
      final first = await repository.bindChannel(
        gatewayId: 'gw-first',
        localDeviceId: 'device',
        channelId: 'first',
        displayName: 'First',
      );
      final second = await repository.bindChannel(
        gatewayId: 'gw-first',
        localDeviceId: 'device',
        channelId: 'second',
        displayName: 'Second',
      );
      await repository.bindChannel(
        gatewayId: 'gw-other',
        localDeviceId: 'device',
        channelId: 'other',
        displayName: 'Other',
      );
      final now = DateTime.utc(2026, 10, 27);
      await (db.update(db.conversations)..where(
            (t) =>
                t.id.equals(first.conversationId) |
                t.id.equals(second.conversationId),
          ))
          .write(ConversationsCompanion(updatedAt: Value(now)));
      expect(
        await repository.findLatestE2eConversationId('gw-first'),
        second.conversationId,
      );
      await (db.update(
        db.conversations,
      )..where((t) => t.id.equals(first.conversationId))).write(
        ConversationsCompanion(
          updatedAt: Value(now.add(const Duration(seconds: 1))),
        ),
      );
      expect(
        await repository.findLatestE2eConversationId('gw-first'),
        first.conversationId,
      );
      await repository.deleteConversationLocally(first.conversationId);
      expect(
        await repository.findLatestE2eConversationId('gw-first'),
        second.conversationId,
      );
      expect(
        await repository.findLatestE2eConversationId('gw-missing'),
        isNull,
      );
    },
  );
}

final class _ReadMailbox implements HermesMailboxSession {
  _ReadMailbox(this.envelope);
  final Map<String, dynamic> envelope;
  final requests = <Map<String, dynamic>>[];
  @override
  void send(Map<String, dynamic> frame) => requests.add(frame);
  @override
  Future<Map<String, dynamic>> next() async => {
    'type': 'batch',
    'envelopes': [envelope],
    'more': false,
  };
  @override
  Future<void> close() async {}
  @override
  Future<List<int>?> blob(
    String method,
    String file,
    int index, {
    List<int>? sealed,
  }) => throw UnimplementedError();
  @override
  Future<void> publish(List<int> envelope) => throw UnimplementedError();
}
