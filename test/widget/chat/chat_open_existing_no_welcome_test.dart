// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/motion.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_empty_state.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_message_list.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_models.dart';
import '../../helpers/test_provider_overrides.dart';

// N14 (phone check 1.5.156): opening an existing chat painted the New Chat
// welcome for one frame while its first page of messages was still loading.
void main() {
  setUp(() async {
    await initTestPreferences(
      values: {'last_used_model_key': testModelGpt4o.uniqueKey},
    );
    PlatformUI.debugIsDesktopOverride = false;
    AppMotionFx.debugAmbientLoopsEnabled = false;
  });
  tearDown(() {
    PlatformUI.debugIsDesktopOverride = null;
    AppMotionFx.debugAmbientLoopsEnabled = true;
  });

  testWidgets('an existing chat never shows the welcome, frame by frame', (
    tester,
  ) async {
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    final conversation = await insertTestConversation(db, title: 'Saved chat');
    await insertTestMessage(
      db,
      conversationId: conversation.id,
      content: 'Saved question',
    );
    await insertTestMessage(
      db,
      conversationId: conversation.id,
      role: MessageRole.assistant,
      content: 'Saved answer',
    );

    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...overrides,
          ...streamOverrides(conversations: [conversation]),
          selectedModelKeyProvider.overrideWithBuild(
            (ref, notifier) => testModelGpt4o.uniqueKey,
          ),
          liveConversationProvider(
            conversation.id,
          ).overrideWith((_) => Stream.value(conversation)),
        ],
        child: ChatScreen(conversationId: conversation.id),
      ),
    );

    var frame = 0;
    while (find.byType(ChatMessageList).evaluate().isEmpty) {
      expect(
        find.byType(ChatEmptyState),
        findsNothing,
        reason: 'frame $frame painted the New Chat welcome',
      );
      expect(frame, lessThan(30), reason: 'the saved messages never loaded');
      await tester.pump();
      frame++;
    }
    expect(find.byType(ChatEmptyState), findsNothing);
    expect(find.text('Saved answer', findRichText: true), findsOneWidget);

    // Flush drift's zero-duration stream-cleanup timer inside the body.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
    await tester.runAsync(db.close);
  });

  testWidgets('a new chat still opens on the welcome', (tester) async {
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...overrides,
          ...streamOverrides(),
          selectedModelKeyProvider.overrideWithBuild(
            (ref, notifier) => testModelGpt4o.uniqueKey,
          ),
        ],
        child: const ChatScreen(),
      ),
    );
    await tester.pump();
    expect(find.byType(ChatEmptyState), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
    await tester.runAsync(db.close);
  });
}
