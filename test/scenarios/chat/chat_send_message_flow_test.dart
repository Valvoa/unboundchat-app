// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart' show MessageRole;
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';

import '../../helpers/test_data_builders.dart';
import '../../helpers/test_models.dart';
import '../_harness/scenario_harness.dart';

void main() {
  group('Chat send-message flow scenario', () {
    setUp(() async {
      await initTestPreferences(
        values: {'last_used_model_key': testModelGpt4o.uniqueKey},
      );
    });

    testWidgets('existing conversation displays prior messages', (
      tester,
    ) async {
      final (overrides: overrides, db: db) = createTestOverrides();
      final conv = await insertTestConversation(db, title: 'Flow');
      final m1 = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: 'Hello!',
      );
      final m2 = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: 'Hi there!',
        role: MessageRole.assistant,
      );

      try {
        await pumpScreen(
          tester,
          child: ChatScreen(conversationId: conv.id),
          overrides: [
            ...overrides,
            ...streamOverrides(),
            messagesProvider(
              conv.id,
            ).overrideWith((_) => Stream.value([m1, m2])),
          ],
        );
        expectScreenRendered(tester, screenName: 'ChatScreen send-message');

        expect(find.text('Hello!'), findsOneWidget);
        expect(find.text('Hi there!'), findsOneWidget);

        await drainAnimations(tester);
      } finally {
        await db.close();
      }
    });

    testWidgets('input field accepts typed text', (tester) async {
      final (overrides: overrides, db: db) = createTestOverrides();
      try {
        await pumpScreen(
          tester,
          child: const ChatScreen(),
          overrides: [...overrides, ...streamOverrides()],
        );
        expectScreenRendered(tester, screenName: 'ChatScreen input');

        // The chat input is the first writable TextField on the screen.
        final textFields = find.byType(TextField);
        expect(textFields, findsWidgets);
        await tester.enterText(textFields.first, 'Test message');
        for (var i = 0; i < 3; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }

        expect(find.text('Test message'), findsOneWidget);
        await drainAnimations(tester);
      } finally {
        await db.close();
      }
    });
  });
}
