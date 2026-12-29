// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/hermes/hermes_management_visibility.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_mailbox.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_transport.dart';
import 'package:unboundchat/services/storage/secure_storage_read_cache.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(SecureStorageReadCache.clearAll);
  tearDown(SecureStorageReadCache.clearAll);

  test(
    'management refresh and idle mailbox batches use constant reads',
    () async {
      const identity = LocalDataIdentity.guest();
      const prefix = 'unboundchat.guest.';
      final values = <String, String>{
        '${prefix}e2e_gateways_v1': jsonEncode({
          'gw-idle': {
            'mode': 'e2e_v1',
            'url': 'wss://mailbox.example/e2e/v1',
            'routing': 'hosted',
          },
        }),
        '${prefix}e2e_v1.gw-idle.state': jsonEncode({
          'v': 1,
          'mode': 'e2e_v1',
          'list': {
            'body': {
              'epoch': 1,
              'connector': {'id': '11' * 16},
            },
          },
          'inbox': [],
        }),
        '${prefix}e2e_v1.gw-retired.state': '{"v":1,"retired":true}',
      };
      var reads = 0;
      var writes = 0;
      const channel = MethodChannel(
        'plugins.it_nomads.com/flutter_secure_storage',
      );
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            final args = (call.arguments as Map).cast<String, dynamic>();
            switch (call.method) {
              case 'read':
                reads++;
                return values[args['key']];
              case 'write':
                writes++;
                values[args['key'] as String] = args['value'] as String;
                return null;
              default:
                throw StateError('Unexpected secure-storage operation');
            }
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );
      final store = SecureProtocolStore(
        identity: identity,
        binding: 'gw-idle',
        requireCurrent: () {},
      );
      final pair = await Ed25519().newKeyPair();
      addTearDown(pair.destroy);
      final mailbox = _IdleMailbox();
      final gateway = HermesE2eGateway(
        transport: HermesE2eTransport(
          protocol: ProtocolClient(
            store: store,
            endpoint: '22' * 16,
            recipientKey: await HpkeRecipient.fromSeed(List.filled(32, 1)),
            sign: (bytes) => Ed25519().sign(bytes, keyPair: pair),
            validatePayload: (_, _) {},
          ),
          mailbox: mailbox,
        ),
        mailbox: mailbox,
        apply: (_) async => null,
        requireCurrent: () {},
      );
      addTearDown(gateway.close);
      final registry = HermesE2eGatewayStore(
        identity: identity,
        requireCurrent: () {},
      );
      for (var i = 0; i < 50; i++) {
        expect(
          await hermesManagementVisibleGatewayIds(registry, [
            'gw-idle',
            'gw-retired',
          ]),
          {'gw-idle'},
        );
        await gateway.poll();
      }
      expect(mailbox.fetches, 50);
      expect(reads, lessThanOrEqualTo(4));
      expect(
        writes,
        0,
        reason: 'Idle transactions must not persist unchanged state',
      );
    },
  );
}

final class _IdleMailbox implements HermesMailboxSession {
  int fetches = 0;
  @override
  void send(Map<String, dynamic> frame) {
    expect(frame['type'], 'fetch');
    fetches++;
  }

  @override
  Future<Map<String, dynamic>> next() async => {
    'type': 'batch',
    'envelopes': [],
    'more': false,
  };
  @override
  Future<void> publish(List<int> envelope) async => fail('Idle outbox');
  @override
  Future<List<int>?> blob(
    String method,
    String file,
    int index, {
    List<int>? sealed,
  }) async => fail('Idle mailbox');
  @override
  Future<void> close() async {}
}
