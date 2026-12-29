// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/chat/data/conversation_list_projection.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/chat/presentation/screens/conversations_list_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversations_filter_row.dart';
import 'package:unboundchat/features/hermes/agent_display_name_provider.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_previews.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  testWidgets('folder badge excludes archived deleted and empty agent rows', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(412, 1100);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await initTestPreferences();
    final setup = createTestOverrides();
    addTearDown(setup.db.close);
    final db = setup.db;
    final folder = await db
        .into(db.folders)
        .insert(FoldersCompanion.insert(name: 'Folder badge'));
    final projection = ConversationListProjection(db);
    for (final state in [
      'live',
      'archived',
      'deleted',
      'empty agent',
      'deleted message agent',
    ]) {
      final agent = state.contains('agent');
      final id = await db
          .into(db.conversations)
          .insert(
            ConversationsCompanion.insert(
              title: state,
              folderId: Value(folder),
              kind: Value(
                agent ? ConversationKind.hermesRelay : ConversationKind.local,
              ),
              isDeleted: Value(state == 'deleted'),
            ),
          );
      if (state == 'archived') await projection.setArchived(id, archived: true);
      if (state == 'deleted message agent') {
        await db
            .into(db.messages)
            .insert(
              MessagesCompanion.insert(
                conversationId: id,
                role: MessageRole.assistant,
                content: 'Deleted',
                status: MessageStatus.sent,
                isDeleted: const Value(true),
              ),
            );
      }
    }
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...setup.overrides,
          agentDisplayNamesProvider.overrideWithValue(const {}),
          hermesConversationPreviewsProvider.overrideWith(
            (_) => Stream.value(const {}),
          ),
          chatEngineCatalogProvider.overrideWith(
            (_) => Stream.value(const ChatEngineCatalog(agents: [])),
          ),
        ],
        child: const ConversationsListScreen(),
      ),
    );
    final scope = ProviderScope.containerOf(
      tester.element(find.byType(ConversationsListScreen)),
    );
    scope
        .read(localDataIdentityProvider.notifier)
        .setForTesting(LocalDataIdentity.authenticated('badge-owner'));
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(
      find.descendant(
        of: find.byType(FolderFilterRow),
        matching: find.text('1'),
      ),
      findsOneWidget,
    );
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(milliseconds: 1));
    await tester.runAsync(db.close);
    await tester.pump(const Duration(milliseconds: 1));
  });
}
