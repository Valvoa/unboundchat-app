// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_runtime.dart';
import '../../../helpers/hermes_runtime_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'startup reconciles saved r7 evidence before opening ordinary member socket',
    () async {
      final f = await runtimeTestFixture();
      final v = jsonDecode(
        File('protocol/vectors/trusted-add-auto-v1-r7.json').readAsStringSync(),
      );
      final store = SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: 'gw-vector',
        requireCurrent: () {},
      );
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
      var reads = 0;
      final runtime = HermesE2eRuntime(
        identity: const LocalDataIdentity.guest(),
        repository: f.runtime.repository,
        requireCurrent: () {},
        connect: f.runtime.connect,
        addAutoEvidence: (binding, origin, request) async {
          expect(f.connections(), 0);
          reads++;
          return {
            'type': 'add_auto_read_pending',
            'request_id': request['body']['request_id'],
          };
        },
      );
      addTearDown(() async {
        await runtime.close();
        await f.runtime.close();
        await f.db.close();
      });
      await runtime.start(runtimeTestRoutes);
      expect(reads, 1);
      expect(f.mailbox.peakReaders, 1);
      expect(
        (await store
            .readSnapshot())['r7Survivors'][start['body']['plan_id']]['state'],
        'announced',
      );
    },
  );
}
