// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';

import '../../../../../helpers/test_database.dart';
import 'runtime_facade_harness.dart';

void main() {
  test('a finished turn keeps every model call reasoning on its row', () async {
    // Phone check 1.5.156 N7: the live "Thinking" text vanished once the
    // agent turn ended, because only the session transcript stored it.
    final db = createTestDatabase();
    addTearDown(db.close);
    final conversations = ConversationRepositoryImpl(db);
    final conversation = await conversations.createConversation(
      title: 'Synthetic reasoning',
    );
    final messages = MessageRepositoryImpl(db);
    final model = ScriptedModel([
      () async* {
        yield const StreamingChunk(reasoning: '**Checking the list**');
        yield* toolCallReply('todo-1')();
      },
      () async* {
        yield const StreamingChunk(reasoning: '**Answering**');
        yield const StreamingChunk(content: 'Done.');
      },
    ]);
    final facade = buildHarnessFacade(
      db: db,
      sessions: DriftSessionStore(db),
      runs: AgentRunRepository(db),
      messages: messages,
      conversations: conversations,
      model: model,
      gateway: CountingGateway(),
    );
    addTearDown(facade.dispose);
    final finished = facade
        .watchTurn(conversation.id)
        .firstWhere(
          (state) =>
              !state.active && state.lastStopReason == TurnStopReason.completed,
        );

    final sent = await facade.send(
      RuntimeSendRequest(
        conversationId: conversation.id,
        isNewConversation: true,
        text: 'Check my list.',
        model: harnessModel,
        identity: db.localDataIdentity,
      ),
    );
    await finished.timeout(const Duration(seconds: 5));

    final row = await messages.getMessage(sent.assistantMessageId!);
    expect(row!.content, 'Done.');
    expect(row.thinkingContent, '**Checking the list**\n\n**Answering**');
  });

  test('a turn without reasoning leaves the row without thinking', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final conversations = ConversationRepositoryImpl(db);
    final conversation = await conversations.createConversation(
      title: 'Synthetic plain',
    );
    final messages = MessageRepositoryImpl(db);
    final facade = buildHarnessFacade(
      db: db,
      sessions: DriftSessionStore(db),
      runs: AgentRunRepository(db),
      messages: messages,
      conversations: conversations,
      model: ScriptedModel([textReply('Plain.')]),
      gateway: CountingGateway(),
    );
    addTearDown(facade.dispose);
    final finished = facade
        .watchTurn(conversation.id)
        .firstWhere(
          (state) =>
              !state.active && state.lastStopReason == TurnStopReason.completed,
        );

    final sent = await facade.send(
      RuntimeSendRequest(
        conversationId: conversation.id,
        isNewConversation: true,
        text: 'Say plain.',
        model: harnessModel,
        identity: db.localDataIdentity,
      ),
    );
    await finished.timeout(const Duration(seconds: 5));

    final row = await messages.getMessage(sent.assistantMessageId!);
    expect(row!.content, 'Plain.');
    expect(row.thinkingContent, isNull);
  });
}
