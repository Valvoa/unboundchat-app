// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/hermes_runtime_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'accepted identity catches up historical lists with creation disabled',
    () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      final store = SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: 'gw-vector',
        requireCurrent: () {},
      );
      final saved = await store.readSnapshot();
      final list = protocolMap(saved['list']);
      final self = list['body']['devices'][0];
      await store.transaction((s) async {
        s['r7AcceptedIdentity'] = {
          'endpoint': self['id'],
          'sign_key': self['sign_key'],
        };
      });
      f.mailbox.offeredLists = [list];
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await f.runtime.start(runtimeTestRoutes);
      expect((await store.readSnapshot())['r7VerifiedLists'], [list]);
      expect((await store.readSnapshot())['listHash'], saved['listHash']);
      expect(f.mailbox.acceptedExtensions, contains('trusted_add_auto_v1_r7'));
      expect(f.mailbox.peakReaders, 1);
      expect(logs.join('\n'), contains('event=add_auto.read.ok'));
    },
  );
}
