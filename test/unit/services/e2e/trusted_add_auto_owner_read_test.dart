// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/protocol/trusted_add_auto.dart';
import 'package:unboundchat/services/e2e/trusted_add_auto_session.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'owner first read after plan keeps lifetime group authorization',
    () async {
      final v = protocolMap(
        jsonDecode(
          File(
            'protocol/vectors/trusted-add-auto-v1-r7.json',
          ).readAsStringSync(),
        ),
      );
      final a = protocolMap(
        jsonDecode(
          File(
            'protocol/vectors/trusted-add-auto-v1-r7-adapter.json',
          ).readAsStringSync(),
        ),
      );
      Map<String, dynamic> copy(dynamic value) =>
          protocolMap(jsonDecode(jsonEncode(value)));
      Map<String, dynamic> bootstrap(String operation) => copy(
        (a['bootstraps'] as List).firstWhere(
          (b) => b['value']['operation'] == operation,
        )['value']['body'],
      );
      FlutterSecureStorage.setMockInitialValues({});
      await SecureProtocolStore.wipeIdentity(
        const LocalDataIdentity.guest(),
        const FlutterSecureStorage(),
      );
      final store = SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: 'gw-vector',
        requireCurrent: () {},
      );
      Future<Signature> sign(String role, List<int> bytes) async {
        final key = await Ed25519().newKeyPairFromSeed(unhex(v['seeds'][role]));
        try {
          return await Ed25519().sign(bytes, keyPair: key);
        } finally {
          key.destroy();
        }
      }

      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final session = TrustedAddAutoSession(
        store: store,
        owner: true,
        now: () => v['now'],
        sign: (bytes) => sign('owner', bytes),
        signEndpoint: (bytes) => sign('survivor', bytes),
      );
      await store.transaction(
        (state) => pinDeviceList(
          state,
          copy(v['predecessor']),
          v['predecessor']['body']['owner_key'],
        ),
      );
      await session.create(copy(v['creation']), v['code'], [
        copy(v['predecessor']),
      ]);
      await session.publication(bootstrap('offer_bundle'), 1);
      await session.authorize(bootstrap('authorization'), 1);
      await session.planStart(copy(v['start']), 1);
      final request = await session.evidenceRequest(1);
      expect(request['body']['recipient'], 'predecessor');
      expect(
        request['body']['plan_id'],
        isNull,
        reason: 'A retains adapter section 7 group rights after plan-start',
      );
      expect(request['body']['plan_start_hash'], isNull);
      expect(request['body']['pair_id'], v['start']['body']['pair_id']);
      await TrustedAddAuto.verifyMessage(
        'evidence-request',
        request,
        (v['predecessor']['body']['devices'] as List).singleWhere(
          (device) => device['id'] == v['requester'],
        )['sign_key'],
      );
      expect(
        await session.evidenceRequest(1),
        request,
        reason: 'the unresolved request and its signature remain immutable',
      );
      final result = await TrustedAddAuto.signMessage('evidence-result', {
        ...copy(v['evidence_result']['body']),
        'request': request['body'],
      }, unhex(v['seeds']['connector']));
      expect(await session.evidence(result, 1), 'committed');
      expect((await store.readSnapshot())['addAuto']['state'], 'paired');
      expect(logs.join(), contains('event=add_auto.install.ok'));
    },
  );
}
