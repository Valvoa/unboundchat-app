// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/data/providers/conversation_list_provider.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/services/hermes/hermes_relay_session.dart';

// The picker offers an agent while the session starts (null), but a session
// that resolved to nothing must not offer creation (false).
void main() {
  Future<bool?> negotiated(Future<HermesRelaySession?> session) async {
    final container = ProviderContainer(
      overrides: [hermesRelaySessionProvider.overrideWith((_) => session)],
    );
    addTearDown(container.dispose);
    final subscription = container.listen(
      hermesRelaySessionProvider,
      (_, _) {},
    );
    addTearDown(subscription.close);
    await pumpEventQueue();
    return container.read(hermesConversationThreadsNegotiatedProvider);
  }

  test('a starting session is not yet known', () async {
    expect(await negotiated(Completer<HermesRelaySession?>().future), isNull);
  });

  test('no session means no negotiated threads', () async {
    expect(await negotiated(Future.value()), isFalse);
  });

  test('a failed session means no negotiated threads', () async {
    expect(await negotiated(Future.error(StateError('offline'))), isFalse);
  });
}
