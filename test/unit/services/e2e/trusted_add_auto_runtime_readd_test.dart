// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_runtime.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import '../../../helpers/hermes_runtime_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'historical request_in_flight cannot abort member runtime and capabilities',
    () async {
      final f = await runtimeTestFixture();
      final v = jsonDecode(
        File('protocol/vectors/trusted-add-auto-v1-r7.json').readAsStringSync(),
      );
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final store = SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: 'gw-vector',
        requireCurrent: () {},
      );
      final before = await store.readSnapshot();
      final start = protocolMap(v['start']);
      await store.transaction((s) async {
        s['r7Survivors'] = {
          start['body']['plan_id']: {
            'start': start,
            'predecessor': s['list'],
            'state': 'announced',
            'statusReads': 0,
          },
        };
      });
      final runtime = HermesE2eRuntime(
        identity: const LocalDataIdentity.guest(),
        repository: f.runtime.repository,
        requireCurrent: () {},
        connect: f.runtime.connect,
        addAutoEvidence: (_, _, _) async =>
            throw const FormatException('request_in_flight'),
      );
      addTearDown(() async {
        await runtime.close();
        await f.runtime.close();
        await f.db.close();
      });
      await runtime.start(runtimeTestRoutes);
      expect(
        f.connections(),
        1,
        reason: 'historical reads must not abort the first runtime open',
      );
      final actor = await runtime.gateway('gw-vector');
      final descriptor = await actor.request('protocol', {
        'maxVersion': 3,
        'accept': <String>[],
      });
      expect(descriptor['protocolVersion'], 3);
      expect(f.connections(), 1);
      expect((await store.readSnapshot())['listHash'], before['listHash']);
      expect(
        (await store
            .readSnapshot())['r7Survivors'][start['body']['plan_id']]['state'],
        'announced',
      );
      expect(logs.join(), contains('errorCode=request_in_flight'));
    },
  );
}
