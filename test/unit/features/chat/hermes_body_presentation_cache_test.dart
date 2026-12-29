// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/chat/presentation/helpers/hermes_body_presentation_cache.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_projection_cache_provider.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';

import '../../../helpers/test_data_builders.dart';

HermesConversationMessage _rich(int id, String body) =>
    HermesConversationMessage(
      message: buildTestMessage(
        id: id,
        role: MessageRole.assistant,
        content: body,
      ),
      textFormat: HermesTextFormat.markdown,
      reply: null,
      reactions: const [],
      relayBinding: null,
    );

void main() {
  test('only source and classification context changes parse again', () {
    final cache = HermesBodyPresentationCache();
    final first = _rich(1, 'Reply');
    final second = _rich(2, 'Another reply');
    final value = cache.get(
      first,
      body: 'Reply',
      labels: const [],
      continuesTerminal: false,
    );
    cache.get(
      second,
      body: 'Another reply',
      labels: const [],
      continuesTerminal: false,
    );
    expect(
      cache.get(
        _rich(1, 'Reply'),
        body: 'Reply',
        labels: const [],
        continuesTerminal: false,
      ),
      same(value),
    );
    expect(cache.computations, 2);
    cache.get(
      first,
      body: 'edited',
      labels: const [],
      continuesTerminal: false,
    );
    expect(cache.computations, 3);
    cache.get(
      first,
      body: 'edited',
      labels: const ['Changed prompt'],
      continuesTerminal: false,
    );
    expect(cache.computations, 4);
    cache.get(
      first,
      body: 'edited',
      labels: const ['Changed prompt'],
      continuesTerminal: true,
    );
    expect(cache.computations, 5);
    cache.get(
      second,
      body: 'Another reply',
      labels: const [],
      continuesTerminal: false,
    );
    expect(cache.computations, 5);
  });

  test(
    'terminal lookback caches activity and prose; an edit changes one entry',
    () {
      final cache = HermesBodyPresentationCache();
      const terminal = '💻 terminal\n```\ncommand\n```';
      expect(cache.terminalEnding(1, terminal), isTrue);
      expect(cache.terminalEnding(2, 'Ordinary answer'), isNull);
      expect(cache.terminalComputations, 2);
      for (var emission = 0; emission < 20; emission++) {
        expect(cache.terminalEnding(1, terminal), isTrue);
        expect(cache.terminalEnding(2, 'Ordinary answer'), isNull);
      }
      expect(cache.terminalComputations, 2);
      expect(cache.terminalEnding(1, 'Edited ordinary answer'), isNull);
      expect(cache.terminalComputations, 3);
      expect(cache.terminalEnding(2, 'Ordinary answer'), isNull);
      expect(cache.terminalComputations, 3);
      cache.clear();
      cache.terminalEnding(2, 'Ordinary answer');
      expect(cache.terminalComputations, 4);
    },
  );

  test('partition changes clear retained source from both caches', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final envelopes = container.read(hermesMessageProjectionCacheProvider);
    final bodies = container.read(hermesBodyPresentationCacheProvider);
    envelopes.get(1, 'old workspace');
    bodies.get(
      _rich(1, 'Reply'),
      body: 'Reply',
      labels: const [],
      continuesTerminal: false,
    );
    container
        .read(localDataIdentityProvider.notifier)
        .setForTesting(LocalDataIdentity.authenticated('new-owner'));
    await container.pump();
    final next = container.read(hermesMessageProjectionCacheProvider);
    expect(next, isNot(same(envelopes)));
    expect(envelopes.length, 0);
    expect(next.length, 0);
    // The disposed body cache has dropped its old source, too.
    final before = bodies.computations;
    bodies.get(
      _rich(1, 'Reply'),
      body: 'Reply',
      labels: const [],
      continuesTerminal: false,
    );
    expect(bodies.computations, before + 1);
  });
}
