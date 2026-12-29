// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/domain/conversation_icon_choice.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/screens/conversations_list_screen.dart';

import '../_harness/scenario_harness.dart';

void main() {
  testWidgets('long press picks an icon, which survives a late AI title', (
    tester,
  ) async {
    await initTestPreferences();
    PlatformUI.debugIsDesktopOverride = false;
    addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    final (overrides: overrides, db: db) = createTestOverrides();
    final repository = ConversationRepositoryImpl(db);
    final chat = await repository.createConversation(title: 'Weekend plans');
    await pumpScreen(
      tester,
      child: ProviderScope(
        overrides: [
          conversationRepositoryProvider.overrideWithValue(repository),
        ],
        child: const ConversationsListScreen(),
      ),
      overrides: [
        ...overrides,
        ...streamOverrides(
          conversations: [chat],
          conversationsWithoutFolder: [chat],
        ),
      ],
    );
    await tester.longPress(find.text('Weekend plans'));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('Change icon'));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.byKey(const ValueKey('conversation-icon-house')));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.runAsync(
      () => repository.updateTitleAndEmoji(
        chat.id,
        'Late name',
        'phosphor:code@cyan',
      ),
    );
    final saved = await tester.runAsync(
      () => repository.getConversation(chat.id),
    );
    expect(
      ConversationIconChoice.displayIcon(saved!.emoji),
      'phosphor:house@navy',
    );
    expectScreenRendered(tester, screenName: 'Conversation icon picker');
    await drainAnimations(tester);
  });
}
