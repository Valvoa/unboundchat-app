// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/data/providers/ui_block_state_provider.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_state.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/code_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_rich_message_content.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_aware_markdown.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_database.dart';
import '../../unit/features/chat/ui_blocks/fence_alias_fixtures.dart';
import '../../unit/features/chat/ui_blocks/large_table_fixture.dart';

void main() {
  testWidgets('recipe alias renders the servings stepper in an answer', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [],
        child: const Scaffold(
          body: SingleChildScrollView(
            child: TextBubble.content(content: pancakeAlias, isUser: false),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.byKey(const ValueKey('servings-plus')), findsOneWidget);
    expect(find.byType(CodeBubble), findsNothing);
    await tester.tap(find.byKey(const ValueKey('servings-plus')));
    await tester.pump();
    expect(find.text('5'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('invalid alias keeps the original fence word and raw source', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [],
        child: const Scaffold(
          body: UiAwareMarkdown(
            text: '```ReCiPe\n{broken\n```',
            markdownBuilder: Text.new,
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.text("Couldn't display this visual"), findsOneWidget);
    final code = tester.widget<CodeBubble>(find.byType(CodeBubble));
    expect(code.language, 'ReCiPe');
    expect(code.code, '{broken\n');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('oversized table alias keeps the original fence word', (
    tester,
  ) async {
    final source = largeTableSource(
      rows: 101,
    ).replaceFirst('"type": "table",', '');
    await tester.pumpWidget(
      createTestApp(
        overrides: [],
        child: Scaffold(
          body: SingleChildScrollView(
            child: UiAwareMarkdown(
              text: '```table\n$source\n```',
              markdownBuilder: Text.new,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.ensureVisible(find.text('Source'));
    await tester.tap(find.text('Source'));
    await tester.pumpAndSettle();
    final code = tester.widget<CodeBubble>(find.byType(CodeBubble));
    expect(code.language, 'table');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('Hermes rich message renders a recipe alias', (tester) async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final conversation = await insertTestConversation(db);
    final message = await insertTestMessage(
      db,
      conversationId: conversation.id,
      content: pancakeAlias,
      role: MessageRole.assistant,
    );
    await tester.pumpWidget(
      createTestApp(
        overrides: [databaseProvider.overrideWithValue(db)],
        child: Scaffold(
          body: SingleChildScrollView(
            child: HermesRichMessageContent(
              promptOwner: Object(),
              message: HermesConversationMessage(
                message: message,
                textFormat: HermesTextFormat.markdown,
                reply: null,
                reactions: const [],
                relayBinding: null,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.byKey(const ValueKey('servings-plus')), findsOneWidget);
    expect(find.byType(CodeBubble), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('alias servings persist by block position and original source', (
    tester,
  ) async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final conversation = await insertTestConversation(db);
    final message = await insertTestMessage(
      db,
      conversationId: conversation.id,
    );
    Future<void> mount() async {
      await tester.pumpWidget(
        createTestApp(
          overrides: [databaseProvider.overrideWithValue(db)],
          child: Scaffold(
            body: SingleChildScrollView(
              child: UiAwareMarkdown(
                messageId: message.id,
                text: '$pancakeAlias\n$pancakeAlias',
                markdownBuilder: Text.new,
              ),
            ),
          ),
        ),
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump();
    }

    await mount();
    final plus = find.byKey(const ValueKey('servings-plus'));
    expect(plus, findsNWidgets(2));
    await tester.tap(plus.first);
    await tester.pump();
    final container = ProviderScope.containerOf(
      tester.element(find.byType(UiAwareMarkdown)),
    );
    await tester.runAsync(
      () => container.read(uiBlockStateWriterProvider).flush(),
    );
    final row = await tester.runAsync(
      () => (db.select(
        db.messages,
      )..where((t) => t.id.equals(message.id))).getSingle(),
    );
    expect(UiBlockState.decode(row!.uiBlockState), {
      UiBlockState.key(0, '$pancakeSource\n'): {'servings': 5},
    });
    await tester.pumpWidget(const SizedBox());
    await mount();
    expect(find.text('5'), findsOneWidget);
    expect(find.text('4'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}
