// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_icon.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_list_ports.dart';
import 'package:unboundchat/features/chat/presentation/widgets/projected_conversation_row.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_row.dart';
import 'package:unboundchat/features/chat/presentation/screens/search_screen.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';
import 'p1/conversation_surfaces_test.dart' show item;

void main() {
  for (final surface in ['project', 'search']) {
    for (final raw in ['phosphor:calculator@green', null]) {
      testWidgets('$surface Hermes row preserves stored icon $raw', (
        tester,
      ) async {
        await initTestPreferences();
        final (:db, :overrides) = createTestOverrides();
        final id = await db
            .into(db.conversations)
            .insert(
              ConversationsCompanion.insert(
                title: 'Needle chat',
                emoji: Value(raw),
                kind: const Value(ConversationKind.hermesRelay),
              ),
            );
        await db
            .into(db.messages)
            .insert(
              MessagesCompanion.insert(
                conversationId: id,
                role: MessageRole.assistant,
                status: MessageStatus.sent,
                content: 'Needle saved reply',
              ),
            );
        final conversation = await (db.select(
          db.conversations,
        )..where((row) => row.id.equals(id))).getSingle();
        try {
          await tester.pumpWidget(
            createTestApp(
              overrides: overrides,
              child: surface == 'search'
                  ? const SearchScreen()
                  : Scaffold(
                      body: ConversationRow(
                        conversation: conversation,
                        onTap: () {},
                        onContextMenu: (_) {},
                        onDelete: () async => false,
                      ),
                    ),
            ),
          );
          if (surface == 'search') {
            await tester.pump();
            await tester.enterText(find.byType(TextField), 'Needle');
            await tester.pump(const Duration(milliseconds: 350));
          }
          for (var i = 0; i < 40; i++) {
            await tester.pump(const Duration(milliseconds: 25));
          }
          expect(
            tester
                .widget<ConversationIconTile>(find.byType(ConversationIconTile))
                .raw,
            raw,
          );
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(seconds: 1));
          await db.close();
        }
      });
    }
  }

  testWidgets('Hermes rows render their saved icon just like native rows', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [conversationListPortProvider.overrideWithValue(null)],
        child: Scaffold(
          body: ProjectedConversationRow(
            item: item(1),
            now: DateTime(2026),
            onTap: () {},
            metadata: Conversation(
              id: 1,
              title: 'Saved chat 1',
              emoji: 'phosphor:calculator@green',
              kind: ConversationKind.hermesRelay,
              createdAt: DateTime(2026),
              updatedAt: DateTime(2026),
              isBookmarked: false,
              isAgentic: false,
              localRevision: 0,
              pendingSync: false,
              isDeleted: false,
            ),
          ),
        ),
      ),
    );
    expect(
      tester
          .widget<ConversationIconTile>(find.byType(ConversationIconTile))
          .raw,
      'phosphor:calculator@green',
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 1));
  });
}
