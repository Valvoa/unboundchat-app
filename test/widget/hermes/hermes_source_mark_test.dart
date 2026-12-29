// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_row.dart';
import 'package:unboundchat/features/chat/presentation/widgets/projected_conversation_row.dart';
import 'package:unboundchat/features/chat/presentation/screens/search_screen.dart';
import 'package:unboundchat/features/hermes/presentation/widgets/hermes_source_mark.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_previews.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';
import '../chat/p1/conversation_surfaces_test.dart' show item;

void main() {
  for (final surface in ['row', 'phone', 'sidebar', 'search']) {
    testWidgets(
      '$surface consumes shared provenance and announces its source',
      (tester) async {
        await initTestPreferences();
        final (:db, :overrides) = createTestOverrides();
        final id = await db
            .into(db.conversations)
            .insert(
              ConversationsCompanion.insert(
                title: 'Needle chat',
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
        final c = await (db.select(
          db.conversations,
        )..where((r) => r.id.equals(id))).getSingle();
        final semantics = tester.ensureSemantics();
        try {
          await tester.pumpWidget(
            createTestApp(
              overrides: [
                ...overrides,
                hermesConversationPreviewsProvider.overrideWith(
                  (ref) => Stream.value(
                    HermesConversationPreviews(
                      {id: 'Preview'},
                      {id: 'telegram'},
                    ),
                  ),
                ),
              ],
              child: surface == 'search'
                  ? const SearchScreen()
                  : Scaffold(
                      body: surface == 'row'
                          ? ConversationRow(
                              conversation: c,
                              onTap: () {},
                              onContextMenu: (_) {},
                              onDelete: () async => false,
                            )
                          : ProjectedConversationRow(
                              item: item(id),
                              metadata: c,
                              now: DateTime(2026),
                              onTap: () {},
                              dense: surface == 'sidebar',
                            ),
                    ),
            ),
          );
          if (surface == 'search') {
            await tester.pump();
            await tester.enterText(find.byType(TextField), 'Needle');
          }
          for (var i = 0; i < 20; i++) {
            await tester.pump(const Duration(milliseconds: 25));
          }
          expect(find.byType(HermesSourceMark), findsOneWidget);
          expect(
            find.bySemanticsLabel(RegExp('Imported from Telegram')),
            findsOneWidget,
          );
          final mark = tester.widget<HermesSourceMark>(
            find.byType(HermesSourceMark),
          );
          expect(mark.platform, 'telegram');
          final position = tester.widget<PositionedDirectional>(
            find
                .ancestor(
                  of: find.byType(HermesSourceMark),
                  matching: find.byType(PositionedDirectional),
                )
                .first,
          );
          expect(position.end, -4);
          expect(position.bottom, -4);
          expect(
            tester.getSize(find.byType(HermesSourceMark)),
            const Size(18, 18),
          );
          final context = tester.element(find.byType(HermesSourceMark));
          final icon = tester.widget<Icon>(
            find.descendant(
              of: find.byType(HermesSourceMark),
              matching: find.byType(Icon),
            ),
          );
          expect(icon.size, 11);
          expect(icon.color, context.chroma.textSecondary);
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(seconds: 1));
          semantics.dispose();
          await db.close();
        }
      },
    );
  }
}
