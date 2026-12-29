// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/hermes/hermes_transient_status.dart';

import '../../../helpers/hermes_runtime_fixture.dart';

/// Encrypted mode: a saved agent answer ends its chat's typing row.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<
    ({
      List<HermesTransientStatus?> values,
      Future<void> Function(Map<String, dynamic> event) receive,
    })
  >
  openTyping() async {
    final store = HermesTransientStatusStore();
    addTearDown(store.dispose);
    final f = await runtimeTestFixture(transientStatus: store);
    addTearDown(() async {
      await f.runtime.close();
      await f.db.close();
    });
    await f.runtime.start(runtimeTestRoutes);
    final actor = await f.runtime.gateway('gw-vector');
    final values = <HermesTransientStatus?>[];
    final subscription = store
        .watch(gatewayId: 'gw-vector', channelId: mailboxRoot)
        .listen(values.add);
    addTearDown(subscription.cancel);
    await f.mailbox.reply('live', {
      'type': 'live',
      'event': {
        'version': 2,
        'type': 'transient_status',
        'channelId': mailboxRoot,
        'conversationId': mailboxRoot,
        'status': 'typing',
        'expiresAt': 1,
      },
    });
    await actor.poll();
    expect(values.last?.kind, HermesTransientStatusKind.typing);
    return (
      values: values,
      receive: (Map<String, dynamic> event) async {
        await f.mailbox.reply('event', event);
        await actor.poll();
        await mailboxCatchUp(actor);
        expect(await f.db.select(f.db.messages).get(), hasLength(1));
      },
    );
  }

  test('an Encrypted agent answer ends the typing row at once', () async {
    final row = await openTyping();
    await row.receive(mailboxTextEvent(1));
    expect(row.values.last, equals(null));
  });

  test("an Encrypted person's own message keeps the typing row", () async {
    final row = await openTyping();
    await row.receive({...mailboxTextEvent(1), 'direction': 'app_to_hermes'});
    expect(row.values.last?.kind, HermesTransientStatusKind.typing);
  });
}
