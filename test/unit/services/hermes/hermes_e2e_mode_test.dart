// SPDX-License-Identifier: MIT
import 'dart:typed_data';
import 'dart:convert';
import 'package:unboundchat/services/logging/app_logger.dart';

import 'package:dio/dio.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_mailbox.dart';
import 'package:unboundchat/services/hermes/hermes_relay_client.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  test(
    'E2E gateway never sends plaintext, opens legacy socket or asks for server preview',
    () async {
      final pins = HermesE2eGatewayStore(
        identity: const LocalDataIdentity.guest(),
        requireCurrent: () {},
      );
      final state = SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: 'gw-private',
        requireCurrent: () {},
      );
      final keys = BindingKeys(
        SecureProtocolStore(
          identity: const LocalDataIdentity.guest(),
          binding: 'gw-private',
          record: ProtocolRecord.authority,
          requireCurrent: () {},
        ),
      );
      final device = await keys.create(owner: true);
      final connectorKeys = BindingKeys(
        SecureProtocolStore(
          identity: LocalDataIdentity.authenticated('connector'),
          binding: 'gw-private',
          record: ProtocolRecord.authority,
          requireCurrent: () {},
        ),
      );
      final connector = await connectorKeys.create();
      final unsigned = <String, dynamic>{
        'body': {
          'v': 1,
          'binding': 'gw-private',
          'epoch': 1,
          'previous': '00' * 32,
          'owner_key': await keys.ownerPublicKey(),
          'connector': connector,
          'devices': [device],
        },
        'signer': 'owner',
      };
      final list = {
        ...unsigned,
        'signature': hex(
          (await keys.sign([
            ...domain('device-list'),
            ...canonical(unsigned),
          ], owner: true)).bytes,
        ),
      };
      await state.transaction(
        (s) => pinDeviceList(s, list, unsigned['body']['owner_key'] as String),
      );
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await pins.paired(
        state,
        url: 'wss://mailbox.example/e2e/v1',
        routing: 'hosted',
        legacySource: 'gw-migrated-simple',
      );
      // The migration screen identifies a route, while the connector proves
      // only its new binding. It cannot establish that these are one server.
      expect((await pins.gateways())['gw-private']['legacySource'], isNull);
      await pins.requireLegacy('gw-migrated-simple');
      await expectLater(
        pins.requireLegacy('gw-private'),
        throwsFormatException,
      );
      expect(logs.join(), contains('reason=migration_identity_unverified'));
      expect(
        logs.join(),
        contains('errorCode=hermes_migration_identity_unverified'),
      );
      expect(logs.join(), contains('errorRuntimeType='));
      // Historical migration pins remain authoritative across upgrades/re-pair.
      final saved = await pins.gateways();
      saved['gw-private']['legacySource'] = 'gw-migrated-simple';
      await const FlutterSecureStorage().write(
        key: 'unboundchat.guest.e2e_gateways_v1',
        value: jsonEncode(saved),
      );

      // Re-pairing the encrypted binding cannot reopen its plaintext source.
      await pins.paired(
        state,
        url: 'wss://mailbox.example/e2e/v1',
        routing: 'hosted',
      );
      expect(
        (await pins.gateways())['gw-private']['legacySource'],
        'gw-migrated-simple',
      );
      final adapter = _Adapter();
      final auth = _Auth();
      final client = HermesRelayClient(
        baseUri: Uri.parse('https://relay.example'),
        dio: Dio()..httpClientAdapter = adapter,
        auth: auth,
        requireLegacy: pins.requireLegacy,
      );
      for (final operation in <Future<void> Function()>[
        () async {
          await client.submitText(
            gatewayId: 'gw-migrated-simple',
            channelId: 'channel',
            clientMessageId: 'migrated-message',
            text: 'private-migrated-canary',
          );
        },
        () async {
          await client.submitText(
            gatewayId: 'gw-private',
            channelId: 'channel',
            clientMessageId: 'message',
            text: 'private-canary',
          );
        },
        () async {
          await client.mintPreviewCredential('gw-private', 'device');
        },
        () async {
          await client.openLive(gatewayId: 'gw-private', deviceId: 'device');
        },
        () async {
          await client.pageEvents(
            gatewayId: 'gw-private',
            deviceId: 'device',
            afterCursor: 0,
          );
        },
      ]) {
        await expectLater(
          operation(),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'code',
              'downgrade_refused',
            ),
          ),
        );
      }
      expect(adapter.calls, 0);
      expect(auth.calls, 0);
      await pins.requireLegacy('gw-old');

      await pins.removeBinding('gw-private');
      final reopened = HermesE2eGatewayStore(
        identity: const LocalDataIdentity.guest(),
        requireCurrent: () {},
      );
      expect(await reopened.gateways(), isEmpty);
      await expectLater(
        reopened.requireLegacy('gw-migrated-simple'),
        throwsA(
          isA<FormatException>().having(
            (error) => error.message,
            'code after encrypted replacement removal',
            'downgrade_refused',
          ),
        ),
      );
      await expectLater(
        client.submitText(
          gatewayId: 'gw-migrated-simple',
          channelId: 'channel',
          clientMessageId: 'after-removal',
          text: 'private-after-removal-canary',
        ),
        throwsFormatException,
      );
      expect(adapter.calls, 0);
      expect(auth.calls, 0);
      await reopened.requireLegacy('gw-old');
    },
  );

  test(
    'mailbox accepts a fresh relay challenge with a phone clock 1s behind',
    () async {
      final keys = BindingKeys(
        SecureProtocolStore(
          identity: const LocalDataIdentity.guest(),
          binding: 'gw-auth',
          record: ProtocolRecord.authority,
          requireCurrent: () {},
        ),
      );
      final d = await keys.create();
      final c = <String, dynamic>{
        'v': 1,
        'origin': 'https://mailbox.example',
        'binding': 'gw-auth',
        'endpoint': d['id'],
        'nonce': '11' * 32,
        'issued': 100000,
        'expires': 160000,
      };
      final proof = await hermesDeviceKeyAuth(
        c,
        origin: 'https://mailbox.example',
        binding: 'gw-auth',
        endpoint: d['id'] as String,
        sign: keys.sign,
        now: 99000,
      );
      expect(proof['challenge'], c);
      expect(
        await verifySignature(d['sign_key'] as String, [
          ...domain('transport-auth'),
          ...canonical(c),
        ], proof['signature'] as String),
        isTrue,
      );
    },
  );

  test('device-key challenge pins origin and needs no account token', () async {
    final keys = BindingKeys(
      SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: 'gw-auth',
        record: ProtocolRecord.authority,
        requireCurrent: () {},
      ),
    );
    final d = await keys.create();
    final c = <String, dynamic>{
      'v': 1,
      'origin': 'https://mailbox.example',
      'binding': 'gw-auth',
      'endpoint': d['id'],
      'nonce': '11' * 32,
      'issued': 10,
      'expires': 20,
    };
    final proof = await hermesDeviceKeyAuth(
      c,
      origin: 'https://mailbox.example',
      binding: 'gw-auth',
      endpoint: d['id'] as String,
      sign: keys.sign,
      now: 15,
    );
    expect(proof['provider'], 'device-key');
    expect(proof['token'], isNull);
    expect(
      await verifySignature(d['sign_key'] as String, [
        ...domain('transport-auth'),
        ...canonical(c),
      ], proof['signature'] as String),
      isTrue,
    );
    await expectLater(
      hermesDeviceKeyAuth(
        {...c, 'origin': 'https://attacker.example'},
        origin: 'https://mailbox.example',
        binding: 'gw-auth',
        endpoint: d['id'] as String,
        sign: keys.sign,
        now: 15,
      ),
      throwsFormatException,
    );
  });
}

class _Auth implements HermesRelayAuthSession {
  int calls = 0;
  @override
  Future<bool> ensureValidToken() async {
    calls++;
    return false;
  }

  @override
  String? currentAccessToken() => null;
  @override
  void verifyIdentity() {}
}

class _Adapter implements HttpClientAdapter {
  int calls = 0;
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? stream,
    Future<void>? cancelFuture,
  ) async {
    calls++;
    throw StateError('Must not send');
  }

  @override
  void close({bool force = false}) {}
}
