// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';

import '../../../helpers/test_database.dart';
import '../../services/agent/runtime/facade/runtime_facade_harness.dart';

void main() {
  test(
    'Stop then a new prompt starts with empty live reasoning and answer',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final conversations = ConversationRepositoryImpl(db);
      final conversation = await conversations.createConversation(
        title: 'Two turns',
      );
      final firstReasoning = Completer<void>();
      final releaseFirst = Completer<void>();
      final secondEntered = Completer<void>();
      final releaseSecond = Completer<void>();
      final model = ScriptedModel([
        () async* {
          yield const StreamingChunk(
            reasoning: 'Museum opening hours',
            content: 'Old answer',
          );
          await releaseFirst.future;
        },
        () async* {
          secondEntered.complete();
          await releaseSecond.future;
          yield const StreamingChunk(
            reasoning: 'Sum the squares',
            content: '55',
          );
        },
      ]);
      final facade = buildHarnessFacade(
        db: db,
        sessions: DriftSessionStore(db),
        runs: AgentRunRepository(db),
        messages: MessageRepositoryImpl(db),
        conversations: conversations,
        model: model,
        gateway: CountingGateway(),
      );
      addTearDown(facade.dispose);
      final states = <RuntimeTurnState>[];
      final listener = facade.watchTurn(conversation.id).listen((state) {
        states.add(state);
        if (state.reasoningText == 'Museum opening hours' &&
            !firstReasoning.isCompleted) {
          firstReasoning.complete();
        }
      });
      RuntimeSendRequest request(String text) => RuntimeSendRequest(
        conversationId: conversation.id,
        isNewConversation: false,
        text: text,
        model: harnessModel,
        identity: db.localDataIdentity,
      );
      try {
        final first = await facade.send(request('Find a museum'));
        await firstReasoning.future.timeout(const Duration(seconds: 3));
        final stopping = facade.stop(conversation.id);
        releaseFirst.complete();
        await stopping.timeout(const Duration(seconds: 3));
        final afterStop = states.length;
        final second = await facade.send(request('Sum the squares'));
        await secondEntered.future.timeout(const Duration(seconds: 3));
        expect(second.runSyncId, isNot(first.runSyncId));
        final newStates = states
            .skip(afterStop)
            .where((state) => state.active)
            .toList();
        expect(newStates, isNotEmpty);
        for (final state in newStates) {
          expect(state.runSyncId, second.runSyncId);
          expect(state.reasoningText ?? '', isEmpty);
          expect(state.streamingText ?? '', isEmpty);
        }
        // A newly mounted observer (Home -> chat) must see only the new turn.
        final remounted = await facade.watchTurn(conversation.id).first;
        expect(remounted.runSyncId, second.runSyncId);
        expect(remounted.reasoningText ?? '', isEmpty);
        expect(remounted.streamingText ?? '', isEmpty);
      } finally {
        if (!releaseFirst.isCompleted) releaseFirst.complete();
        if (!releaseSecond.isCompleted) releaseSecond.complete();
        await facade.stop(conversation.id);
        await listener.cancel();
      }
    },
  );
}
