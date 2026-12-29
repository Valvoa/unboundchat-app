// SPDX-License-Identifier: MIT
import '../../../support/e2e_controller_fixture.dart';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/e2e/application/pairing_controller.dart';
import 'package:unboundchat/features/e2e/application/protocol_pairing_actions.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'owner retirement closes the exchange even when local erasure is fenced',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      final f = protocolMap(
        jsonDecode(
          File('test/fixtures/protocol/e2e-v1.json').readAsStringSync(),
        ),
      );
      final pairing = protocolMap(f['pairing']);
      final t = protocolMap(pairing['transcript']);
      final qr = {...t}
        ..remove('owner_key')
        ..remove('device')
        ..remove('device_nonce')
        ..remove('connector_nonce');
      qr['secret'] = pairing['secret'];
      final exchange = _Exchange();
      final actions = ProtocolPairingActions(
        now: () => pairing['now'],
        authorityForBinding: (_) async => PairingAuthority(
          session: PairingSession(
            store: SecureProtocolStore(
              identity: const LocalDataIdentity.guest(),
              binding: 'gw-vector',
              // The mailbox opened before this owner generation was retired.
              requireCurrent: () => throw StateError('owner_retired'),
            ),
            sign: (_) => throw StateError('No signing after retirement'),
            now: () => pairing['now'],
          ),
          device: protocolMap(t['device']),
          ownerKey: t['owner_key'],
          exchange: exchange,
        ),
      );
      final controllerFixture =
          E2eControllerFixture<PairingController, PairingState>(
            () => PairingController((ref) => actions),
          );
      final controller = controllerFixture.notifier;

      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await controller.start(canonicalString(qr), null);
      expect(controller.stage, PairingStage.stopped);
      expect(controller.unavailable, isTrue);
      expect(exchange.closed, isTrue);
      expect(
        logs.any(
          (line) =>
              line.contains('event=api.hermes_pairing.failed') &&
              line.contains('phase=cancel') &&
              line.contains('errorRuntimeType=StateError') &&
              line.contains('errorCode=async_read_failed'),
        ),
        isTrue,
      );
    },
  );
}

final class _Exchange implements PairingExchange {
  bool closed = false;
  @override
  List<Map<String, dynamic>> get chain => [];
  @override
  Future<void> close() async {
    closed = true;
  }

  @override
  Future<Map<String, dynamic>> challenge(Map<String, dynamic> hello) =>
      throw UnimplementedError();
  @override
  Future<void> proof(Map<String, dynamic> proof) => throw UnimplementedError();
  @override
  Future<Map<String, dynamic>> confirm(
    Map<String, dynamic> confirmation,
    Future<Map<String, dynamic>> Function(Map<String, dynamic>) signCandidate,
  ) => throw UnimplementedError();
}
