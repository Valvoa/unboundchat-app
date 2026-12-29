// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/e2e/application/pairing_controller.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/features/e2e/data/e2e_pairing_provider.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_mailbox.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import 'package:unboundchat/services/hermes/hermes_android_fcm.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart'
    show hermesAndroidFcmBridgeProvider, hermesPreviewRegistrationProvider;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final failure in ['retirement', 'partition', 'keys', 'cleanup']) {
    test('authority construction closes mailbox on $failure', () async {
      FlutterSecureStorage.setMockInitialValues({});
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final fixture = protocolMap(
        jsonDecode(
          File('test/fixtures/protocol/e2e-v1.json').readAsStringSync(),
        ),
      );
      final vector = protocolMap(fixture['pairing']);
      final qr = {...protocolMap(vector['transcript'])}
        ..remove('owner_key')
        ..remove('device')
        ..remove('device_nonce')
        ..remove('connector_nonce');
      final now = DateTime.now().millisecondsSinceEpoch;
      qr.addAll({
        'secret': vector['secret'],
        'url': 'wss://mailbox.example/e2e/v1',
        'binding': 'gw-construction-$failure',
        'issued': now,
        'expires': now + 600000,
      });
      final mailbox = _ConstructionMailbox();
      when(mailbox.close).thenAnswer((_) async {
        if (failure == 'cleanup') throw StateError('private-close-detail');
      });
      final entered = Completer<void>();
      final connection = Completer<HermesMailboxSession>();
      final container = ProviderContainer(
        overrides: [
          e2ePairingMailboxConnectorProvider.overrideWithValue(({
            required String url,
            required String binding,
            required String endpoint,
            required Future<Signature> Function(List<int>) sign,
            required int epoch,
            required String routing,
            String? pairId,
            int Function()? now,
          }) {
            entered.complete();
            return connection.future;
          }),
        ],
      );
      addTearDown(container.dispose);
      final access = container.read(localDataPartitionAccessProvider.notifier);
      access.setAccess(LocalDataPartitionAccess.ready);
      final subscription = container.listen(
        e2ePairingControllerProvider(null).notifier,
        (_, _) {},
      );
      addTearDown(subscription.close);
      final controller = subscription.read();
      final running = controller.start(canonicalString(qr), null);
      await entered.future;
      if (failure == 'retirement') {
        subscription.close();
        await container.pump();
      } else if (failure == 'keys') {
        await SecureProtocolStore(
          identity: const LocalDataIdentity.guest(),
          binding: qr['binding'] as String,
          record: ProtocolRecord.authority,
          requireCurrent: () {},
        ).retire();
      } else {
        access.setAccess(LocalDataPartitionAccess.switching);
      }
      connection.complete(mailbox);
      await running;
      verify(mailbox.close).called(1);
      expect(logs.join(), contains('event=api.hermes_pairing.failed'));
      expect(logs.join(), contains('phase=start'));
      expect(logs.join(), contains('errorCode='));
      expect(logs.join(), contains('errorRuntimeType='));
      if (failure == 'cleanup') {
        expect(logs.join(), contains('operation=pairing_construction_cleanup'));
        expect(logs.join(), contains('errorCode=operation_invalid_state'));
      }
      expect(logs.join(), isNot(contains('private-close-detail')));
    });
  }
  for (final (failure, installationFailure) in <(Object?, String)>[
    (null, 'none'),
    (null, 'preview'),
    (null, 'registry'),
    (const HandshakeException('private-transport-detail'), 'none'),
    (const SocketException('private-transport-detail'), 'none'),
    (const FormatException('private-transport-detail'), 'none'),
    (const WebSocketException('private-transport-detail', 403), 'none'),
  ]) {
    test(
      'production pairing with Supabase unconfigured: ${failure?.runtimeType ?? installationFailure}',
      () async {
        FlutterSecureStorage.setMockInitialValues({});
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final connectorSigning = await Ed25519().newKeyPair();
        final connectorSeed = randomBytes(32);
        final connectorEncryption = await X25519().newKeyPairFromSeed(
          connectorSeed,
        );
        final connector = <String, dynamic>{
          'id': hex(randomBytes(16)),
          'key_id': hex(randomBytes(16)),
          'admin': false,
          'sign_key': hex((await connectorSigning.extractPublicKey()).bytes),
          'enc_key': hex((await connectorEncryption.extractPublicKey()).bytes),
        };
        final now = DateTime.now().millisecondsSinceEpoch;
        final qr = <String, dynamic>{
          'v': 1,
          'url': 'wss://mailbox.example/e2e/v1',
          'binding': 'gw-guest',
          'mode': 'e2e_v1',
          'pair_id': hex(randomBytes(16)),
          'secret': hex(randomBytes(32)),
          'issued': now,
          'expires': now + 600000,
          'connector_id': connector['id'],
          'connector_key_id': connector['key_id'],
          'connector_sign': connector['sign_key'],
          'connector_enc': connector['enc_key'],
        };
        var cloudReads = 0, connections = 0;
        final storage = _RegistryStorage()
          ..fail = installationFailure == 'registry';
        final platform = _PreviewPlatform()
          ..fail = installationFailure == 'preview';
        final bridge = HermesAndroidFcmBridge(platform: platform);
        addTearDown(bridge.dispose);
        final container = ProviderContainer(
          overrides: [
            supabaseReadyProvider.overrideWithValue(false),
            hermesAndroidFcmBridgeProvider.overrideWithValue(bridge),
            hermesPreviewRegistrationProvider.overrideWithValue(null),
            hermesE2eGatewayStoreProvider.overrideWith(
              (ref) => HermesE2eGatewayStore(
                identity: const LocalDataIdentity.guest(),
                requireCurrent: () {
                  if (!ref.mounted) throw StateError('owner_retired');
                },
                storage: storage,
              ),
            ),
            supabaseClientProvider.overrideWith((ref) {
              cloudReads++;
              throw StateError('No cloud client is configured');
            }),
            e2ePairingMailboxConnectorProvider.overrideWithValue(({
              required String url,
              required String binding,
              required String endpoint,
              required Future<Signature> Function(List<int>) sign,
              required int epoch,
              required String routing,
              String? pairId,
              int Function()? now,
            }) async {
              connections++;
              expect(routing, 'embedded');
              expect(pairId, qr['pair_id']);
              final keys = BindingKeys(
                SecureProtocolStore(
                  identity: const LocalDataIdentity.guest(),
                  binding: binding,
                  record: ProtocolRecord.authority,
                  requireCurrent: () {},
                ),
              );
              return _ConsoleMailbox(
                nextError: failure,
                qr: qr,
                connector: connector,
                recipient: await HpkeRecipient.fromSeed(connectorSeed),
                sign: (bytes) =>
                    Ed25519().sign(bytes, keyPair: connectorSigning),
                device: await keys.publicDevice(),
                owner: (await keys.ownerPublicKey())!,
              );
            }),
          ],
        );
        addTearDown(container.dispose);
        final subscription = container.listen(
          e2ePairingControllerProvider(null).notifier,
          (_, _) {},
        );
        addTearDown(subscription.close);
        final controller = subscription.read();
        await controller.start(canonicalString(qr), null);
        if (failure != null) {
          expect(controller.stage, PairingStage.stopped);
          final category = switch (failure) {
            TlsException() => 'tls',
            SocketException() => 'unreachable',
            WebSocketException() => 'rejected',
            _ => 'protocol',
          };
          expect(logs.join(), contains('event=api.hermes_pairing.failed'));
          expect(logs.join(), contains('failureCategory=$category'));
          expect(logs.join(), isNot(contains('private-transport-detail')));
          return;
        }
        expect(controller.stage, PairingStage.comparing);
        await controller.confirm();
        if (installationFailure == 'registry') {
          expect(controller.stage, PairingStage.stopped);
          expect(logs.join(), contains('event=api.hermes_pairing.failed'));
          expect(logs.join(), contains('phase=confirm'));
          expect(logs.join(), contains('errorCode='));
          expect(
            (await container.read(hermesE2eGatewayStoreProvider).gateways()),
            isEmpty,
          );
          final protocol = SecureProtocolStore(
            identity: const LocalDataIdentity.guest(),
            binding: 'gw-guest',
            requireCurrent: () {},
          );
          final committed = await protocol.readSnapshot();
          expect(committed['list']['body']['binding'], 'gw-guest');
          expect(committed.containsKey('pair'), isFalse);
          container.dispose();
          storage.fail = false;
          platform.fail = false;
          final restarted = ProviderContainer(
            overrides: [
              hermesAndroidFcmBridgeProvider.overrideWithValue(bridge),
              hermesPreviewRegistrationProvider.overrideWithValue(null),
            ],
          );
          addTearDown(restarted.dispose);
          final recovered = await restarted.read(
            hermesE2eGatewaysProvider.future,
          );
          expect(recovered['gw-guest']?['mode'], 'e2e_v1');
          expect(recovered['gw-guest']?['url'], qr['url']);
          expect((await protocol.readSnapshot())['list'], committed['list']);
          expect(connections, 1, reason: 'Recovery never enrolls again');
          expect(logs.join(), contains('phase=console_registration'));
          expect(logs.join(), isNot(contains('private-registration-detail')));
          return;
        }
        expect(controller.stage, PairingStage.paired);
        if (installationFailure == 'preview') {
          expect(logs.join(), contains('event=api.hermes_preview.degraded'));
        }
        expect(cloudReads, 0);
        final gateways = await container
            .read(hermesE2eGatewayStoreProvider)
            .gateways();
        expect(gateways['gw-guest']['mode'], 'e2e_v1');
        expect(gateways['gw-guest']['url'], 'wss://mailbox.example/e2e/v1');
        final state = await SecureProtocolStore(
          identity: const LocalDataIdentity.guest(),
          binding: 'gw-guest',
          requireCurrent: () {},
        ).readSnapshot();
        expect(state['list']['body']['binding'], 'gw-guest');
        expect(
          state.containsKey('pair'),
          isFalse,
          reason: 'One-use secret was erased',
        );
      },
    );
  }
}

class _ConstructionMailbox extends Mock implements HermesMailboxSession {}

class _PreviewPlatform implements HermesAndroidFcmPlatform {
  bool fail = false;
  @override
  Stream<Object?> get events => const Stream.empty();
  @override
  Future<Object?> invokeMethod(String method, [Object? arguments]) async {
    if (fail && method == 'clearPreviewCredential') {
      throw StateError('private-registration-detail');
    }
    return null;
  }

  @override
  Future<void> dispose() async {}
}

class _RegistryStorage extends FlutterSecureStorage {
  bool fail = false;
  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (fail && key.endsWith('.e2e_gateways_v1')) {
      throw StateError('private-registration-detail');
    }
    await super.write(key: key, value: value);
  }
}

class _ConsoleMailbox implements HermesMailboxSession {
  _ConsoleMailbox({
    this.nextError,
    required this.qr,
    required this.connector,
    required this.device,
    required this.owner,
    required this.recipient,
    required this.sign,
  });
  final Object? nextError;
  final Map<String, dynamic> qr, connector, device;
  final String owner;
  final HpkeRecipient recipient;
  final Future<Signature> Function(List<int>) sign;
  final _replies = <Map<String, dynamic>>[];
  Future<void> _work = Future.value();
  Map<String, dynamic>? transcript;
  Map<String, dynamic> get list => {
    'body': {
      'v': 1,
      'binding': qr['binding'],
      'epoch': 1,
      'previous': '00' * 32,
      'owner_key': owner,
      'connector': connector,
      'devices': [device],
    },
  };
  @override
  void send(Map<String, dynamic> frame) {
    _work = _work.then((_) async {
      final p = protocolMap(
        await openEnvelope(
          protocolMap(frame['envelope']),
          connector['id'] as String,
          recipient,
          list,
        ),
      );
      if (p['operation'] == 'hello') {
        transcript = {
          ...(Map<String, dynamic>.from(qr)..remove('secret')),
          ...protocolMap(p['body']),
          'connector_nonce': '44' * 32,
        };
        final proof = await pairing(
          transcript!,
          unhex(qr['secret'] as String),
          DateTime.now().millisecondsSinceEpoch,
        );
        await reply('challenge', {
          'transcript': transcript,
          'connector_proof': proof['connector_proof'],
          'connector_signature': hex(
            (await sign([
              ...domain('pair-transcript'),
              ...canonical(transcript),
            ])).bytes,
          ),
        });
      } else if (p['operation'] == 'confirm') {
        final digest = hex(await sha256(canonical(transcript)));
        await reply('candidate', {
          'pair_id': qr['pair_id'],
          'transcript_hash': digest,
          'body': list['body'],
        });
      } else if (p['operation'] == 'commit') {
        final signed = protocolMap(p['body']['list']);
        await verifyDeviceList(signed, owner);
        await reply('result', signed);
      }
    });
  }

  Future<void> reply(String operation, Map<String, dynamic> body) async {
    final e = await buildEnvelope(
      {
        'v': 1,
        'mode': 'e2e_v1',
        'binding': qr['binding'],
        'epoch': 1,
        'sender': connector['id'],
        'seq': 1,
        'id': hex(randomBytes(16)),
        'time': DateTime.now().millisecondsSinceEpoch,
        'notify_class': 'silent',
        'bucket': 8192,
        'nonce': hex(randomBytes(12)),
        'recipients': [
          {'id': device['id'], 'key_id': device['key_id']},
        ],
      },
      {'kind': 'pair', 'operation': operation, 'body': body},
      list,
      sign,
    );
    _replies.add({'type': 'pair', 'pair_id': qr['pair_id'], 'envelope': e});
  }

  @override
  Future<Map<String, dynamic>> next() async {
    await _work;
    if (nextError case final error?) throw error;
    return _replies.removeAt(0);
  }

  @override
  Future<void> close() async {
    await _work;
  }

  @override
  Future<void> publish(List<int> envelope) async =>
      throw StateError('Pairing only');
  @override
  Future<List<int>?> blob(
    String method,
    String file,
    int index, {
    List<int>? sealed,
  }) async => throw StateError('No blobs during pairing');
}
