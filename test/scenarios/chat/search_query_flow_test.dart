// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/screens/search_screen.dart';

import '../../helpers/test_data_builders.dart';
import '../_harness/scenario_harness.dart';

void main() {
  group('Search query flow scenario', () {
    setUp(() async {
      await initTestPreferences();
    });

    testWidgets('search input accepts typed query', (tester) async {
      final (overrides: overrides, db: db) = createTestOverrides();
      try {
        await pumpScreen(
          tester,
          child: const SearchScreen(),
          overrides: [...overrides, ...streamOverrides()],
        );
        expectScreenRendered(tester, screenName: 'SearchScreen flow');

        final textFields = find.byType(TextField);
        expect(textFields, findsWidgets);
        await tester.enterText(textFields.first, 'hello');
        for (var i = 0; i < 3; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }

        expect(find.text('hello'), findsOneWidget);
        await drainAnimations(tester);
      } finally {
        await db.close();
      }
    });

    testWidgets(
      'search results show conversation and matched message snippet',
      (tester) async {
        final (overrides: overrides, db: db) = createTestOverrides();
        try {
          final conversation = await insertTestConversation(
            db,
            title: 'Chat GPT notes',
          );
          await insertTestMessage(
            db,
            conversationId: conversation.id,
            content: 'Alpha chat-GPT bridge beta',
          );

          await pumpScreen(
            tester,
            child: const SearchScreen(),
            overrides: [...overrides, ...streamOverrides()],
          );

          final textFields = find.byType(TextField);
          await tester.enterText(textFields.first, 'chat gpt');
          await tester.pump(const Duration(milliseconds: 350));
          await tester.pump(const Duration(milliseconds: 50));

          expect(
            find.textContaining('Chat GPT notes', findRichText: true),
            findsWidgets,
          );
          expect(
            find.textContaining('chat-GPT', findRichText: true),
            findsWidgets,
          );

          await drainAnimations(tester);
        } finally {
          await db.close();
        }
      },
    );
  });
}
