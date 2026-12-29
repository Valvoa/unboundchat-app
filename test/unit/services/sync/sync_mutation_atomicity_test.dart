// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_memory_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_memory.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/features/chat/data/repositories/tool_data_repository.dart';
import 'package:unboundchat/features/folders/data/repositories/folder_repository.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../../helpers/test_data_builders.dart';
import '../../../helpers/test_database.dart';

void main() {
  late AppDatabase db;
  late SyncQueueManager queueManager;

  setUp(() {
    db = createTestDatabase();
    queueManager = SyncQueueManager(db);
  });

  tearDown(() => db.close());

  Future<void> rejectQueueInserts() => db.customStatement('''
    CREATE TRIGGER reject_sync_queue_insert
    BEFORE INSERT ON sync_queue
    BEGIN
      SELECT RAISE(ABORT, 'injected queue failure');
    END
  ''');

  test('conversation update rolls back when queue insertion fails', () async {
    final repository = ConversationRepositoryImpl(db, queueManager);
    final conversation = await repository.createConversation(title: 'Original');
    await rejectQueueInserts();

    await expectLater(
      repository.updateTitle(conversation.id, 'Uncommitted'),
      throwsA(anything),
    );

    final stored = await repository.getConversation(conversation.id);
    expect(stored!.title, 'Original');
    expect(stored.pendingSync, isFalse);
    expect(stored.localRevision, conversation.localRevision);
  });

  test('message update rolls back when queue insertion fails', () async {
    final conversation = await insertTestConversation(db);
    final message = await insertTestMessage(
      db,
      conversationId: conversation.id,
      content: 'Original',
    );
    final repository = MessageRepositoryImpl(db, queueManager);
    await rejectQueueInserts();

    await expectLater(
      repository.updateContent(message.id, 'Uncommitted'),
      throwsA(anything),
    );

    final stored = await repository.getMessage(message.id);
    expect(stored!.content, 'Original');
    expect(stored.pendingSync, message.pendingSync);
    expect(stored.localRevision, message.localRevision);
  });

  test('folder create rolls back when queue insertion fails', () async {
    final repository = FolderRepositoryImpl(db, queueManager);
    await rejectQueueInserts();

    await expectLater(
      repository.createFolder(name: 'Uncommitted'),
      throwsA(anything),
    );

    expect(await db.select(db.folders).get(), isEmpty);
  });

  test('tool-data create rolls back when queue insertion fails', () async {
    final conversation = await insertTestConversation(db);
    final repository = ToolDataRepository(db, queueManager);
    await rejectQueueInserts();

    await expectLater(
      repository.createRecord(
        conversationId: conversation.id,
        category: 'note',
        data: const {'value': 1},
      ),
      throwsA(anything),
    );

    expect(await db.select(db.toolData).get(), isEmpty);
  });

  test('agent-memory create rolls back when queue insertion fails', () async {
    final repository = AgentMemoryRepository(db, queueManager);
    await rejectQueueInserts();

    await expectLater(
      repository.createApprovedMemory(
        const AgentMemoryDraft(
          type: AgentMemoryType.preference,
          title: 'Uncommitted',
          summary: 'Must roll back with its queue write.',
          scope: AgentMemoryScope.global,
          confidence: 0.9,
          confidenceReason: 'Regression test',
        ),
      ),
      throwsA(anything),
    );

    expect(await db.select(db.agentMemories).get(), isEmpty);
  });
}
