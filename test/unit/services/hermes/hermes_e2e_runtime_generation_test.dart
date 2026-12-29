// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';

import '../../../helpers/hermes_runtime_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'actor close retires its fence before asynchronous subscription cancellation',
    () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      expect(f.runtime.gatewayGeneration('gw-vector'), isNull);
      final observations = <Object?>[];
      final subscription = f.runtime
          .gatewayGenerationChanges('gw-vector')
          .listen((_) {
            observations.add(f.runtime.gatewayGeneration('gw-vector'));
          });
      addTearDown(subscription.cancel);
      await f.runtime.start(runtimeTestRoutes);
      final first = f.runtime.gatewayGeneration('gw-vector');
      expect(first, isNotNull);
      expect(f.runtime.gatewayGeneration('other'), isNull);
      final actor = await f.runtime.gateway('gw-vector');
      final mailboxCloses = f.mailbox.closes;
      final closing = actor.close();
      addTearDown(() => closing);
      expect(f.runtime.gatewayGeneration('gw-vector'), isNull);
      expect(observations.last, isNull);
      // Evidence is already retired while cancellation still owns teardown.
      expect(f.mailbox.closes, mailboxCloses);
      await closing;
      expect(f.mailbox.closes, mailboxCloses + 1);
    },
  );

  test(
    'failed ticks, replacement and stop publish synchronous per-binding fences',
    () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      final observations = <Object?>[];
      final subscription = f.runtime
          .gatewayGenerationChanges('gw-vector')
          .listen((_) {
            observations.add(f.runtime.gatewayGeneration('gw-vector'));
          });
      addTearDown(subscription.cancel);
      await f.runtime.start(runtimeTestRoutes);
      final first = f.runtime.gatewayGeneration('gw-vector');
      expect(first, isNotNull);
      final firstActor = await f.runtime.gateway('gw-vector');
      f.mailbox.failNextFetch = true;
      await f.runtime.tick();
      expect(f.runtime.gatewayGeneration('gw-vector'), isNull);
      expect(observations.last, isNull);
      await f.runtime.tick();
      final next = f.runtime.gatewayGeneration('gw-vector');
      expect(next, isNotNull);
      expect(next, isNot(same(first)));
      await firstActor.close();
      expect(f.runtime.gatewayGeneration('gw-vector'), same(next));
      final stopping = f.runtime.stopBinding('gw-vector');
      expect(f.runtime.gatewayGeneration('gw-vector'), isNull);
      expect(observations.last, isNull);
      await stopping;
    },
  );

  test(
    'capability revision changes fence without replacing actor; owner close retires it',
    () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      await f.runtime.start(runtimeTestRoutes);
      final actor = await f.runtime.gateway('gw-vector');
      final before = f.runtime.gatewayGeneration('gw-vector');
      final store = SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: 'gw-vector',
        requireCurrent: () {},
      );
      await store.transaction((state) async {
        state['appScope'] = {...mailboxScope, 'capabilityRevision': 2};
      });
      // The normal authenticated application path observes the admitted scope.
      await actor.apply({
        'operation': 'device_scope',
        'body': {
          'endpoint': actor.transport.protocol.endpoint,
          'scope': {...mailboxScope, 'capabilityRevision': 2},
        },
      });
      expect(f.runtime.gatewayGeneration('gw-vector'), isNot(same(before)));
      expect(await f.runtime.gateway('gw-vector'), same(actor));
      final closing = f.runtime.close();
      expect(f.runtime.gatewayGeneration('gw-vector'), isNull);
      await closing;
    },
  );
}
