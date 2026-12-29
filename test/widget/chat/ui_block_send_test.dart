// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/scenario_keys.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_provider.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_choices.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import '../../helpers/fake_agent_runtime_facade.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_models.dart';
import '../../helpers/test_provider_overrides.dart';
import 'ui_blocks_fixtures.dart';

void main() {
  testWidgets('choice sends through ChatSender and keeps the composer draft', (
    tester,
  ) async {
    await initTestPreferences(
      values: {'last_used_model_key': testModelGpt4o.uniqueKey},
    );
    PlatformUI.debugIsDesktopOverride = true;
    addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
    await tester.binding.setSurfaceSize(const Size(1200, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final fixture = createTestOverrides();
    addTearDown(fixture.db.close);
    final facade = FakeAgentRuntimeFacade();
    addTearDown(facade.dispose);
    final conversation = (await tester.runAsync(
      () => insertTestConversation(fixture.db),
    ))!;
    await tester.runAsync(
      () => insertTestMessage(
        fixture.db,
        conversationId: conversation.id,
        role: MessageRole.assistant,
        content: '```ui\n${uiBlockSources['choices']}\n```',
      ),
    );
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...fixture.overrides,
          ...streamOverrides(settled: true),
          agentRuntimeFacadeProvider.overrideWithValue(facade),
          selectedModelKeyProvider.overrideWithBuild(
            (ref, notifier) => testModelGpt4o.uniqueKey,
          ),
        ],
        child: Scaffold(
          body: ChatScreen(
            conversationId: conversation.id,
            desktopEmbedded: true,
          ),
        ),
      ),
    );
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    final container = ProviderScope.containerOf(
      tester.element(find.byType(ChatScreen)),
    );
    container.read(selectedModelKeyProvider.notifier).state =
        testModelGpt4o.uniqueKey;
    await tester.pump();
    final input = find.byKey(const ValueKey(ScenarioKeys.chatInput));
    await tester.enterText(input, 'Keep this unfinished draft');
    await tester.pump();
    expect(find.byType(UiChoices), findsOneWidget);
    await tester.tap(
      find.descendant(of: find.byType(UiChoices), matching: find.text('Train')),
    );
    for (var i = 0; i < 30 && facade.sends.isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(facade.sends, hasLength(1));
    expect(facade.sends.single.text, 'Show train options');
    expect(facade.sends.single.conversationId, conversation.id);
    expect(facade.sends.single.attachments, isEmpty);
    expect(
      tester.widget<TextField>(input).controller!.text,
      'Keep this unfinished draft',
    );
    expect(find.byType(ChatInput), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
  });
}
