// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/features/chat/data/providers/ui_block_state_provider.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_state.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_view.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/types/tree/ui_tree.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_database.dart';
import '../../helpers/test_data_builders.dart';
import 'data_fixtures.dart';

void main() {
  late AppDatabase db;
  late int messageId;
  setUp(() async {
    db = createTestDatabase();
    final conversation = await insertTestConversation(db);
    messageId = (await insertTestMessage(
      db,
      conversationId: conversation.id,
    )).id;
  });
  tearDown(() => db.close());

  testWidgets(
    'tree collapse and nested expansion persist through a fresh provider scope',
    (tester) async {
      final source = jsonEncode(dataFixtures['files']);
      final block = parseUiBlock(source);
      Future<void> mount() async {
        await tester.pumpWidget(
          createTestApp(
            overrides: [databaseProvider.overrideWithValue(db)],
            child: Scaffold(
              body: SingleChildScrollView(
                child: UiBlockView(
                  block: block,
                  messageId: messageId,
                  stateKey: UiBlockState.key(0, source),
                ),
              ),
            ),
          ),
        );
        for (var i = 0; i < 10; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await tester.pump();
          if (tester.widget<UiTree>(find.byType(UiTree)).enabled) return;
        }
        fail('Tree draft did not become ready');
      }

      Future<void> flush() async {
        final container = ProviderScope.containerOf(
          tester.element(find.byType(UiTree)),
        );
        await tester.runAsync(
          () => container.read(uiBlockStateWriterProvider).flush(),
        );
      }

      await mount();
      expect(find.text('features/'), findsOneWidget);
      expect(find.text('chat/'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('tree-2')));
      await tester.pump();
      expect(find.text('chat/'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('tree-0')));
      await tester.pump();
      expect(find.text('lib/'), findsNothing);
      await flush();
      await tester.pumpWidget(const SizedBox());
      await mount();
      expect(find.text('lib/'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('tree-0')));
      await tester.pump();
      expect(find.text('chat/'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('tree-2')));
      await tester.pump();
      await flush();
      await tester.pumpWidget(const SizedBox());
      await mount();
      expect(find.text('features/'), findsOneWidget);
      expect(find.text('chat/'), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
