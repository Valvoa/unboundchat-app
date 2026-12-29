// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_device_port.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_devices.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/hermes_runtime_fixture.dart';

final class _PrepareCapture implements HermesE2eDevicePort {
  Map<String, dynamic>? prepare;
  @override
  Future<Map<String, dynamic>> request(
    String operation,
    Map<String, dynamic> body,
  ) async {
    expect(operation, 'membership_prepare');
    prepare = body;
    throw const SocketException('prepare_response_unknown');
  }

  @override
  Future<Map<String, dynamic>> pairOffer(
    String actionId, {
    Map<String, dynamic>? codeRequest,
  }) => throw UnimplementedError();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final matching in [true, false]) {
    test(
      'prepare adopts only its durable r7 approval action: $matching',
      () async {
        final f = await runtimeTestFixture();
        addTearDown(() async {
          await f.runtime.close();
          await f.db.close();
        });
        final v = protocolMap(
          jsonDecode(
            File(
              'protocol/vectors/trusted-add-auto-v1-r7.json',
            ).readAsStringSync(),
          ),
        );
        await f.runtime.start(runtimeTestRoutes);
        final actor = await f.runtime.gateway('gw-vector');
        final store = actor.transport.protocol.store;
        await actor.transport.protocol.keys!.store.transaction((s) async {
          s['ownerSeed'] = base64Encode(unhex(v['seeds']['owner']));
        });
        const action = 'abababababababababababababababab';
        final pair = v['approval']['body']['pair_id'] as String;
        await store.transaction((s) async {
          s['addAuto'] = {
            'owner': true,
            'group': v['approval']['body']['group_id'],
            'pairId': matching ? pair : 'cd' * 16,
            'generation': 1,
            'intent': 1,
            'fence': null,
            'approval': v['approval'],
            'approvalAcknowledged': true,
            'appIds': {'trusted_add_auto_approve': action},
          };
        });
        final port = _PrepareCapture();
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final manager = HermesE2eDevices(
          store: store,
          keys: actor.transport.protocol.keys!,
          gateway: () async => port,
          addAutoEnabled: true,
          commitAndReconnect: (_) async => fail('no candidate before prepare'),
        );
        await expectLater(
          manager.addCode(pair, protocolMap(v['device']), () async {}),
          throwsA(isA<SocketException>()),
        );
        final reserved = (await store.readSnapshot())['deviceChange'];
        expect(port.prepare!['clientActionId'], reserved['actionId']);
        expect(port.prepare!['expectedEpoch'], 1);
        expect(port.prepare!['remove'], isEmpty);
        expect(port.prepare!['pair_id'], pair);
        expect(reserved['actionId'], matching ? action : isNot(action));
        if (matching) {
          expect(logs.join(), contains('state=approval_action_reused'));
        }
      },
    );
  }
}
