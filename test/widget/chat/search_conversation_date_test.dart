// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/layout_class.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/screens/search_screen.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  setUp(() async {
    await initTestPreferences();
    AppLayoutClass.debugOverride = AppLayoutClass.phone;
  });
  tearDown(() => AppLayoutClass.debugOverride = null);

  for (final scenario in ['renamed', 'new message', 'Hermes', 'empty']) {
    testWidgets('search shows the activity date for $scenario chat', (
      tester,
    ) async {
      final (:db, :overrides) = createTestOverrides();
      final old = DateTime(2026, 10, 1, 9);
      final today = DateTime(2026, 10, 19, 14);
      final hermes = scenario == 'Hermes';
      final id = await db
          .into(db.conversations)
          .insert(
            ConversationsCompanion.insert(
              title: 'Needle chat',
              createdAt: Value(old),
              updatedAt: Value(today),
              isBookmarked: Value(scenario == 'renamed'),
              kind: Value(
                hermes ? ConversationKind.hermesRelay : ConversationKind.local,
              ),
            ),
          );
      if (scenario != 'empty') {
        await db
            .into(db.messages)
            .insert(
              MessagesCompanion.insert(
                conversationId: id,
                content: 'An answer',
                role: MessageRole.assistant,
                status: MessageStatus.sent,
                createdAt: Value(scenario == 'new message' ? today : old),
              ),
            );
      }
      try {
        await tester.pumpWidget(
          createTestApp(overrides: overrides, child: const SearchScreen()),
        );
        await tester.pump();
        await tester.enterText(find.byType(TextField), 'Needle');
        await tester.pump(const Duration(milliseconds: 350));
        for (var i = 0; i < 40; i++) {
          await tester.pump(const Duration(milliseconds: 25));
        }
        expect(find.text('Needle chat', findRichText: true), findsOneWidget);
        expect(
          find.text(hermes || scenario == 'new message' ? 'Oct 19' : 'Oct 1'),
          findsOneWidget,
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
