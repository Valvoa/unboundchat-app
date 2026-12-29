// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/scenario_keys.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_provider.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';

import '../../helpers/fake_agent_runtime_facade.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_models.dart';
import '../_harness/scenario_harness.dart';

void main() {
  group('Agent runtime v2 start path scenario', () {
    setUp(() async {
      await initTestPreferences(
        values: {
          'helper_transcription_enabled': false,
          'last_used_model_key': testModelClaude35.uniqueKey,
        },
      );
    });

    testWidgets('composer starts a v2 turn for an existing chat', (
      tester,
    ) async {
      final (:overrides, :db) = createTestOverrides(
        models: [testModelClaude35],
      );
      final conversation = await insertTestConversation(db);
      final facade = FakeAgentRuntimeFacade();
      addTearDown(facade.dispose);
      try {
        await pumpScreen(
          tester,
          child: ChatScreen(conversationId: conversation.id),
          overrides: [
            ...overrides,
            ...streamOverrides(),
            selectedModelKeyProvider.overrideWithBuild(
              (_, notifier) => testModelClaude35.uniqueKey,
            ),
            agentRuntimeFacadeProvider.overrideWithValue(facade),
          ],
        );
        expectScreenRendered(tester, screenName: 'Agent runtime v2 chat');
        expectKey(ScenarioKeys.chatInput);
        await tester.enterText(
          find.byKey(const ValueKey(ScenarioKeys.chatInput)),
          'Create a safe plan',
        );
        await tester.pump();
        await tapByKey(tester, ScenarioKeys.chatSendButton);
        for (var i = 0; i < 8 && facade.sends.isEmpty; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(facade.sends, hasLength(1));
        expect(facade.sends.single.conversationId, conversation.id);
        expect(facade.sends.single.text, 'Create a safe plan');
        await drainAnimations(tester);
      } finally {
        await db.close();
      }
    });
  });
}
