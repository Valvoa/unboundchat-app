// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' hide isNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/cascade_delete.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';

import '../../../helpers/test_database.dart';

void main() {
  late AppDatabase db;

  setUp(() {
    db = createTestDatabase();
  });

  tearDown(() async {
    await db.close();
  });

  test(
    'conversation cascade removes message children and detaches agent runs',
    () async {
      final foreignKeys = await db
          .customSelect('PRAGMA foreign_keys')
          .getSingle();
      expect(foreignKeys.read<int>('foreign_keys'), 1);

      final conversation = await db
          .into(db.conversations)
          .insertReturning(ConversationsCompanion.insert(title: 'Local chat'));
      final message = await db
          .into(db.messages)
          .insertReturning(
            MessagesCompanion.insert(
              conversationId: conversation.id,
              content: 'Local message',
              role: MessageRole.assistant,
              status: MessageStatus.sent,
            ),
          );
      await db
          .into(db.attachments)
          .insert(
            AttachmentsCompanion.insert(
              messageId: message.id,
              filePath: '/tmp/cascade-delete-test',
              fileName: 'attachment.txt',
              type: AttachmentType.document,
              fileSize: 1,
            ),
          );
      await db
          .into(db.citations)
          .insert(
            CitationsCompanion.insert(
              messageId: message.id,
              url: 'https://example.com/citation',
            ),
          );
      await db
          .into(db.searchImages)
          .insert(
            SearchImagesCompanion.insert(
              messageId: message.id,
              url: 'https://example.com/image.png',
            ),
          );
      await db
          .into(db.toolData)
          .insert(
            ToolDataCompanion.insert(
              conversationId: conversation.id,
              category: 'test',
              data: '{}',
            ),
          );
      final agentRun = await db
          .into(db.agentRuns)
          .insertReturning(
            AgentRunsCompanion.insert(
              conversationId: Value(conversation.id),
              assistantMessageId: Value(message.id),
              title: 'Retained run',
              query: 'Test cascade deletion',
              status: AgentRunStatus.completed,
            ),
          );

      await db.transaction(() async {
        await db.deleteConversationChildrenCascade(conversation.id);
        await (db.delete(
          db.conversations,
        )..where((table) => table.id.equals(conversation.id))).go();
      });

      expect(await db.select(db.conversations).get(), isEmpty);
      expect(await db.select(db.messages).get(), isEmpty);
      expect(await db.select(db.attachments).get(), isEmpty);
      expect(await db.select(db.citations).get(), isEmpty);
      expect(await db.select(db.searchImages).get(), isEmpty);
      expect(await db.select(db.toolData).get(), isEmpty);

      final retainedRun = await (db.select(
        db.agentRuns,
      )..where((table) => table.id.equals(agentRun.id))).getSingle();
      expect(retainedRun.assistantMessageId, isNull);
      expect(retainedRun.conversationId, isNull);
    },
  );
}
