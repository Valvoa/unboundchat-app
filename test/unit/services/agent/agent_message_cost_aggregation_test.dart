// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/features/chat/domain/agent_message_metadata.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../../helpers/test_data_builders.dart';
import '../../../helpers/test_database.dart';

void main() {
  test(
    'concurrent agent settlements atomically add every message cost',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final conversation = await insertTestConversation(db);
      final messageId = await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: conversation.id,
              content: 'agent result',
              role: MessageRole.assistant,
              status: MessageStatus.sent,
            ),
          );
      final repository = MessageRepositoryImpl(db, SyncQueueManager(db));

      final outcomes = await Future.wait(
        List.generate(20, (_) => repository.incrementCost(messageId, 0.01)),
      );

      expect(outcomes, everyElement(isTrue));
      final message = await (db.select(
        db.messages,
      )..where((row) => row.id.equals(messageId))).getSingle();
      expect(message.cost, closeTo(0.20, 0.0000001));
      expect(message.localRevision, 20);
      expect(message.pendingSync, isTrue);
    },
  );

  test('concurrent search settlements atomically add every cost', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final conversation = await insertTestConversation(db);
    final messageId = await db
        .into(db.messages)
        .insert(
          MessagesCompanion.insert(
            conversationId: conversation.id,
            content: 'agent result',
            role: MessageRole.assistant,
            status: MessageStatus.sent,
          ),
        );
    final repository = MessageRepositoryImpl(db, SyncQueueManager(db));

    final outcomes = await Future.wait(
      List.generate(
        20,
        (_) => repository.incrementSearchCost(messageId, 0.005),
      ),
    );

    expect(outcomes, everyElement(isTrue));
    final message = await (db.select(
      db.messages,
    )..where((row) => row.id.equals(messageId))).getSingle();
    expect(message.searchCost, closeTo(0.10, 0.0000001));
    expect(message.webSearchUsed, isTrue);
    expect(message.localRevision, 20);
    expect(message.pendingSync, isTrue);
  });

  test('held and settled generations add once, including zero', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final conversation = await insertTestConversation(db);
    final message = await insertTestMessage(
      db,
      conversationId: conversation.id,
      role: MessageRole.assistant,
      requestMetadata: '{"agentRunSyncId":"run-1"}',
    );
    final repository = MessageRepositoryImpl(db);

    await repository.holdAgentCost(message.id, 'first', 0.25);
    await repository.holdAgentCost(message.id, 'unknown', null);
    var current = await repository.getMessage(message.id);
    expect(current!.cost, isNull);
    expect(
      AgentMessageCostReceipt.fromMetadata(
        current.requestMetadata,
      )!.displayedCost,
      isNull,
    );

    await repository.settleAgentCost(message.id, 'first', 0.25);
    await repository.settleAgentCost(message.id, 'first', 0.25);
    await repository.settleAgentCost(message.id, 'unknown', 0);
    await repository.holdAgentCost(message.id, 'second', 0.75);
    current = await repository.getMessage(message.id);
    final receipt = AgentMessageCostReceipt.fromMetadata(
      current!.requestMetadata,
    )!;
    expect(current.cost, 0.25);
    expect(receipt.displayedCost, 1.0);
    expect(receipt.held, {'second': 0.75});

    await Future.wait(
      List.generate(
        20,
        (_) => repository.settleAgentCost(message.id, 'second', 0.75),
      ),
    );
    current = await repository.getMessage(message.id);
    expect(current!.cost, 1.0);
    expect(
      AgentMessageCostReceipt.fromMetadata(current.requestMetadata)!.settled,
      {'first': 0.25, 'unknown': 0, 'second': 0.75},
    );
  });

  test('a cost already on the message is kept as an exact base', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final conversation = await insertTestConversation(db);
    final message = await insertTestMessage(
      db,
      conversationId: conversation.id,
      role: MessageRole.assistant,
      requestMetadata: '{"agentRunSyncId":"old-run"}',
    );
    final repository = MessageRepositoryImpl(db);
    await repository.updateCost(message.id, 0.40);

    await repository.settleAgentCost(message.id, 'new-generation', 0.10);
    final current = await repository.getMessage(message.id);
    final receipt = AgentMessageCostReceipt.fromMetadata(
      current!.requestMetadata,
    )!;
    expect(current.cost, 0.50);
    expect(receipt.legacyCost, 0.40);
    // An earlier exact cost on the message is kept as the receipt's base.
    expect(receipt.isApproximate, isFalse);
  });

  test('unknown receipt version keeps its saved cost untouched', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final conversation = await insertTestConversation(db);
    const metadata =
        '{"agentRunSyncId":"run-1","agentCostReceipt":{"version":2}}';
    final message = await insertTestMessage(
      db,
      conversationId: conversation.id,
      role: MessageRole.assistant,
      requestMetadata: metadata,
    );
    final repository = MessageRepositoryImpl(db);
    await repository.updateCost(message.id, 0.40);

    await expectLater(
      repository.settleAgentCost(message.id, 'new-generation', 0.10),
      throwsFormatException,
    );
    final current = await repository.getMessage(message.id);
    expect(current!.cost, 0.40);
    expect(current.requestMetadata, metadata);
  });
}
