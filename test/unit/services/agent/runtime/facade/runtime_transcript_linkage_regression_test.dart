// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:async';
import 'dart:io';

import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';

import '../../../../../helpers/test_database.dart';
import 'runtime_facade_harness.dart';

part 'runtime_cancellation_boundary_fixtures.dart';

void main() {
  _registerCancellationBoundaryTests();
  test('adopted audio imports only preceding history and inserts once', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final conversations = ConversationRepositoryImpl(db);
    final messages = MessageRepositoryImpl(db);
    final sessions = DriftSessionStore(db);
    final chat = await conversations.createConversation(title: 'Synced chat');
    final priorUser = (await messages.createMessage(
      conversationId: chat.id,
      content: 'Earlier question',
      role: MessageRole.user,
    ))!;
    final priorAnswer = (await messages.createMessage(
      conversationId: chat.id,
      content: 'Earlier answer',
      role: MessageRole.assistant,
      status: MessageStatus.sent,
    ))!;
    final audio = (await messages.createMessage(
      conversationId: chat.id,
      content: 'Spoken question',
      role: MessageRole.user,
    ))!;
    // A concurrent/synced later row must not enter this turn's model context.
    await messages.createMessage(
      conversationId: chat.id,
      content: 'Later synced row',
      role: MessageRole.user,
    );
    final model = ScriptedModel([textReply('Audio answer')]);
    final facade = buildHarnessFacade(
      db: db,
      sessions: sessions,
      runs: AgentRunRepository(db),
      messages: messages,
      conversations: conversations,
      model: model,
      gateway: CountingGateway(),
    );
    addTearDown(facade.dispose);
    final done = facade
        .watchTurn(chat.id)
        .firstWhere((state) => !state.active && state.lastStopReason != null);
    final sent = await facade.send(
      RuntimeSendRequest(
        conversationId: chat.id,
        isNewConversation: false,
        text: audio.content,
        model: harnessModel,
        identity: db.localDataIdentity,
        existingUserMessageId: audio.id,
        adoptExistingUserMessage: true,
      ),
    );
    expect(sent.status, RuntimeSendStatus.started);
    await done.timeout(const Duration(seconds: 2));
    expect(model.seen.single.skip(1).map((row) => row.content), [
      'Earlier question',
      'Earlier answer',
      'Spoken question',
    ]);
    final session = (await sessions.getChatSession(chat.id))!;
    final rows = await sessions.activeMessages(session.id);
    expect(rows.take(3).map((row) => row.chatMessageId), [
      priorUser.id,
      priorAnswer.id,
      audio.id,
    ]);
    expect(rows.where((row) => row.chatMessageId == audio.id), hasLength(1));
    // A later ordinary import sees the adopted row's link and cannot duplicate it.
    await sessions.importChatHistory(session.id, chat.id);
    expect(
      (await sessions.activeMessages(
        session.id,
      )).where((row) => row.chatMessageId == audio.id),
      hasLength(1),
    );
  });

  test(
    'Stop preserves the streamed prefix with cancelled durable status',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final conversations = ConversationRepositoryImpl(db);
      final messages = MessageRepositoryImpl(db);
      final sessions = DriftSessionStore(db);
      final release = Completer<void>();
      final model = ScriptedModel([
        () async* {
          yield const StreamingChunk(content: 'Visible prefix');
          await release.future;
          throw const SocketException('Synthetic cancelled stream');
        },
      ]);
      final facade = buildHarnessFacade(
        db: db,
        sessions: sessions,
        runs: AgentRunRepository(db),
        messages: messages,
        conversations: conversations,
        model: model,
        gateway: CountingGateway(),
      );
      final chat = await conversations.createConversation(
        title: 'Cancelled prefix',
      );
      final prefix = facade
          .watchTurn(chat.id)
          .firstWhere((state) => state.streamingText == 'Visible prefix');
      final done = facade
          .watchTurn(chat.id)
          .firstWhere(
            (state) =>
                !state.active &&
                state.lastStopReason == TurnStopReason.cancelled,
          );
      await facade.send(
        RuntimeSendRequest(
          conversationId: chat.id,
          isNewConversation: false,
          text: 'Synthetic question',
          model: harnessModel,
          identity: db.localDataIdentity,
        ),
      );
      await prefix.timeout(const Duration(seconds: 2));
      var stopJoined = false;
      final stopping = facade.stop(chat.id).then((_) => stopJoined = true);
      await Future<void>.delayed(Duration.zero);
      // This provider fixture ignores CancelToken and owns the held response;
      // Stop must retain its turn until that response actually settles.
      expect(stopJoined, isFalse);
      release.complete();
      await stopping.timeout(const Duration(seconds: 2));
      await done.timeout(const Duration(seconds: 2));
      final visible = (await messages.getMessages(
        chat.id,
      )).where((row) => row.role == MessageRole.assistant).single;
      expect(visible.content, startsWith('Visible prefix'));
      expect(visible.status, MessageStatus.cancelled);
      final session = (await sessions.getChatSession(chat.id))!;
      expect(
        (await sessions.activeMessages(session.id)).where(
          (row) =>
              row.role == SessionRole.assistant && row.text == 'Visible prefix',
        ),
        hasLength(1),
      );
      expect(model.seen, hasLength(1));
    },
  );
  test(
    'prior answers appear once across turns and reconstructed facade',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final conversations = ConversationRepositoryImpl(db);
      final messages = MessageRepositoryImpl(db);
      final model = ScriptedModel([
        textReply('First answer'),
        textReply('Second answer'),
        textReply('Third answer'),
      ]);
      final sessions = DriftSessionStore(db);
      build() => buildHarnessFacade(
        db: db,
        sessions: sessions,
        runs: AgentRunRepository(db),
        messages: messages,
        conversations: conversations,
        model: model,
        gateway: CountingGateway(),
      );
      var facade = build();
      final chat = await conversations.createConversation(title: 'Transcript');
      for (var turn = 0; turn < 3; turn++) {
        if (turn == 2) facade = build();
        final done = facade
            .watchTurn(chat.id)
            .skipWhile((state) => !state.active)
            .firstWhere(
              (state) =>
                  !state.active &&
                  state.lastStopReason == TurnStopReason.completed,
            );
        expect(
          (await facade.send(
            RuntimeSendRequest(
              conversationId: chat.id,
              isNewConversation: false,
              text: 'Question $turn',
              model: harnessModel,
              identity: db.localDataIdentity,
            ),
          )).status,
          RuntimeSendStatus.started,
        );
        await done.timeout(const Duration(seconds: 2));
      }
      expect(model.seen, hasLength(3));
      for (final request in model.seen.skip(1)) {
        expect(
          request.where(
            (row) => row.role == 'assistant' && row.content == 'First answer',
          ),
          hasLength(1),
        );
      }
      expect(
        model.seen.last.where(
          (row) => row.role == 'assistant' && row.content == 'Second answer',
        ),
        hasLength(1),
      );
    },
  );
  test(
    'continued answer stays linked once after facade reconstruction',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final conversations = ConversationRepositoryImpl(db);
      final messages = MessageRepositoryImpl(db);
      final sessions = DriftSessionStore(db);
      final model = ScriptedModel([
        () => Stream.value(
          const StreamingChunk(
            content: 'Prefix answer',
            finishReason: 'length',
          ),
        ),
        textReply('Suffix answer'),
        textReply('Next answer'),
      ]);
      build() => buildHarnessFacade(
        db: db,
        sessions: sessions,
        runs: AgentRunRepository(db),
        messages: messages,
        conversations: conversations,
        model: model,
        gateway: CountingGateway(),
      );
      final chat = await conversations.createConversation(
        title: 'Continued transcript',
      );
      for (var turn = 0; turn < 2; turn++) {
        final facade = build();
        final done = facade
            .watchTurn(chat.id)
            .skipWhile((state) => !state.active)
            .firstWhere(
              (state) =>
                  !state.active &&
                  state.lastStopReason == TurnStopReason.completed,
            );
        expect(
          (await facade.send(
            RuntimeSendRequest(
              conversationId: chat.id,
              isNewConversation: false,
              text: 'Question $turn',
              model: harnessModel,
              identity: db.localDataIdentity,
            ),
          )).status,
          RuntimeSendStatus.started,
        );
        await done.timeout(const Duration(seconds: 2));
      }
      expect(model.seen, hasLength(3));
      for (final text in ['Prefix answer', 'Suffix answer']) {
        expect(
          model.seen.last.where(
            (row) => row.role == 'assistant' && row.content.contains(text),
          ),
          hasLength(1),
        );
      }
      final session = (await sessions.getChatSession(chat.id))!;
      final linked = (await sessions.activeMessages(session.id)).where(
        (row) =>
            row.role == SessionRole.assistant && row.text.contains('answer'),
      );
      expect(linked.every((row) => row.chatMessageId != null), isTrue);
      final firstRun = linked.first.turnRunId;
      expect(
        linked
            .where((row) => row.turnRunId == firstRun)
            .map((row) => row.chatMessageId)
            .toSet(),
        hasLength(1),
      );
    },
  );

  test(
    'repair removes proven imported answer copies and preserves owned tools and equal text',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final conversations = ConversationRepositoryImpl(db);
      final messages = MessageRepositoryImpl(db);
      final sessions = DriftSessionStore(db);
      final runs = AgentRunRepository(db);
      final chat = await conversations.createConversation(
        title: 'Old transcript',
      );
      final visible = (await messages.createMessage(
        conversationId: chat.id,
        content: 'Old answer',
        role: MessageRole.assistant,
        status: MessageStatus.sent,
      ))!;
      final run = await runs.createRun(
        query: 'Old request',
        title: 'Old run',
        conversationId: chat.id,
        assistantMessageId: visible.id,
        runType: 'agent_v2',
      );
      await messages.updateRequestMetadata(
        visible.id,
        jsonEncode({'agentRuntimeVersion': 2, 'agentRunSyncId': run.syncId}),
      );
      final session = await sessions.openChatSession(chat.id);
      final rows = await sessions.append(session.id, [
        SessionMessageDraft(
          role: SessionRole.assistant,
          kind: SessionMessageKind.normal,
          content: const [SessionTextPart('Old answer')],
          turnRunId: run.id,
        ),
        SessionMessageDraft(
          role: SessionRole.assistant,
          kind: SessionMessageKind.normal,
          content: const [SessionTextPart('Old answer')],
          chatMessageId: visible.id,
        ),
        const SessionMessageDraft(
          role: SessionRole.assistant,
          kind: SessionMessageKind.normal,
          content: [SessionTextPart('Old answer')],
        ),
        SessionMessageDraft(
          role: SessionRole.assistant,
          kind: SessionMessageKind.normal,
          content: const [],
          turnRunId: run.id,
          toolCalls: const [
            SessionToolCall(
              id: 'owned-call',
              name: 'read_file',
              argumentsJson: '{}',
            ),
          ],
        ),
        SessionMessageDraft(
          role: SessionRole.tool,
          kind: SessionMessageKind.normal,
          content: const [SessionTextPart('Owned tool result')],
          turnRunId: run.id,
          toolCallId: 'owned-call',
          toolName: 'read_file',
        ),
      ]);
      final copies = await sessions.append(session.id, [
        SessionMessageDraft(
          role: SessionRole.assistant,
          kind: SessionMessageKind.normal,
          content: const [SessionTextPart('Old answer')],
          chatMessageId: visible.id,
          copyOfId: rows[1].id,
        ),
        SessionMessageDraft(
          role: SessionRole.assistant,
          kind: SessionMessageKind.normal,
          content: const [SessionTextPart('A separately changed descendant')],
          chatMessageId: visible.id,
          copyOfId: rows[1].id,
        ),
        SessionMessageDraft(
          role: SessionRole.assistant,
          kind: SessionMessageKind.normal,
          content: const [SessionTextPart('Old answer')],
          chatMessageId: visible.id,
          copyOfId: rows[1].id,
          toolCalls: const [
            SessionToolCall(
              id: 'separate-tool',
              name: 'read_file',
              argumentsJson: '{}',
            ),
          ],
        ),
      ]);
      expect(await sessions.importChatHistory(session.id, chat.id), 0);
      expect(await sessions.importChatHistory(session.id, chat.id), 0);
      final active = await sessions.activeMessages(session.id);
      expect(
        active.map((row) => row.id),
        containsAll([rows[0].id, rows[2].id, rows[3].id, rows[4].id]),
      );
      expect(active.map((row) => row.id), isNot(contains(rows[1].id)));
      expect(active.map((row) => row.id), isNot(contains(copies.first.id)));
      expect(
        active.map((row) => row.id),
        containsAll([copies[1].id, copies[2].id]),
      );
      expect(
        active.firstWhere((row) => row.id == rows[0].id).chatMessageId,
        visible.id,
      );
      expect(
        active.firstWhere((row) => row.id == rows[3].id).chatMessageId,
        isNull,
      );
      expect(
        active.firstWhere((row) => row.id == rows[4].id).text,
        'Owned tool result',
      );
    },
  );

  test(
    'legacy answers import once while failed and cancelled notices stay out',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final conversations = ConversationRepositoryImpl(db);
      final messages = MessageRepositoryImpl(db);
      final sessions = DriftSessionStore(db);
      final chat = await conversations.createConversation(
        title: 'Legacy transcript',
      );
      await messages.createMessage(
        conversationId: chat.id,
        content: 'Legacy answer',
        role: MessageRole.assistant,
        status: MessageStatus.sent,
      );
      for (final status in [
        MessageStatus.streaming,
        MessageStatus.failed,
        MessageStatus.cancelled,
      ]) {
        await messages.createMessage(
          conversationId: chat.id,
          content: 'Notice ${status.name}',
          role: MessageRole.assistant,
          status: status,
        );
      }
      final session = await sessions.openChatSession(chat.id);
      expect(await sessions.importChatHistory(session.id, chat.id), 1);
      expect(await sessions.importChatHistory(session.id, chat.id), 0);
      expect(
        (await sessions.activeMessages(session.id)).map((row) => row.text),
        ['Legacy answer'],
      );
    },
  );
}
