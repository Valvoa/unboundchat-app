// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/data/runtime/runtime_resend_rewinder.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/services/agent/runtime/compression/context_compressor.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';
import 'package:unboundchat/services/agent/runtime/prompt/hermes_prompt_texts_adapter.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../../../helpers/test_database.dart';
import 'runtime_facade_harness.dart';

void main() {
  for (final delivered in [false, true]) {
    test(
      'queued input ${delivered ? 'is handed off' : 'stays unsent'} '
      'after a ${delivered ? 'delivered' : 'non-delivered'} follow-up fault',
      () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final sessions = DriftSessionStore(db);
        final runs = AgentRunRepository(db);
        final messages = MessageRepositoryImpl(db);
        final conversations = ConversationRepositoryImpl(db);
        final chat = await conversations.createConversation(
          title: 'Queued fault',
        );
        final entered = Completer<void>();
        final release = Completer<void>();
        final settled = Completer<void>();
        final model = ScriptedModel([
          () async* {
            entered.complete();
            await release.future;
            yield const StreamingChunk(
              content: 'First answer',
              finishReason: 'stop',
              citations: [
                WebSearchCitation(
                  url: 'https://example.org/a',
                  title: 'Source',
                ),
              ],
            );
          },
          textReply('Next answer'),
        ]);
        final facade = buildHarnessFacade(
          db: db,
          sessions: sessions,
          runs: runs,
          messages: messages,
          conversations: conversations,
          model: model,
          gateway: CountingGateway(),
        );
        addTearDown(facade.dispose);
        facade.onWorkSettled = () {
          if (!facade.hasActiveTurns && !settled.isCompleted) {
            settled.complete();
          }
        };
        RuntimeSendRequest request(String text) => RuntimeSendRequest(
          conversationId: chat.id,
          isNewConversation: false,
          text: text,
          model: harnessModel,
          identity: db.localDataIdentity,
        );
        final sent = await facade.send(request('First input'));
        await entered.future;
        if (delivered) {
          await db.customStatement("""
            CREATE TRIGGER fail_citation BEFORE INSERT ON citations
            BEGIN SELECT RAISE(ABORT, 'private follow-up detail'); END
          """);
        } else {
          await db.customStatement("""
            CREATE TRIGGER fail_delivery BEFORE UPDATE OF status ON messages
            WHEN NEW.role = 'assistant' AND NEW.status = 'sent'
            BEGIN SELECT RAISE(ABORT, 'private delivery detail'); END
          """);
        }
        try {
          final queued = await facade.send(request('Queued input'));
          expect(queued.status, RuntimeSendStatus.queuedAsSteer);
          release.complete();
          await settled.future.timeout(const Duration(seconds: 5));
          expect(model.seen, hasLength(delivered ? 2 : 1));
          expect(
            await db.select(db.agentRuns).get(),
            hasLength(delivered ? 2 : 1),
          );
          expect(
            (await messages.getMessage(sent.assistantMessageId!))!.status,
            delivered ? MessageStatus.sent : MessageStatus.failed,
          );
          expect(
            (await (db.select(db.messages)
                      ..where((row) => row.content.equals('Queued input')))
                    .getSingle())
                .role,
            MessageRole.user,
          );
          expect(
            (await runs.getRunBySyncId(sent.runSyncId!))!.status,
            delivered ? AgentRunStatus.completed : AgentRunStatus.failed,
          );
        } finally {
          if (!release.isCompleted) release.complete();
          await facade.stop(chat.id);
        }
      },
    );
  }

  test(
    'tool result write failure cannot resume or run the tool twice',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final sessions = DriftSessionStore(db);
      final runs = AgentRunRepository(db);
      final messages = MessageRepositoryImpl(db);
      final conversations = ConversationRepositoryImpl(db);
      final chat = await conversations.createConversation(title: 'Tool save');
      final gateway = CountingGateway();
      final model = ScriptedModel([
        () => Stream.value(
          const StreamingChunk(
            finishReason: 'tool_calls',
            toolCalls: [
              {
                'id': 'call-1',
                'function': {
                  'name': 'read_file',
                  'arguments': '{"path":"/chat/a"}',
                },
              },
            ],
          ),
        ),
        textReply('should never run'),
      ]);
      final facade = buildHarnessFacade(
        db: db,
        sessions: sessions,
        runs: runs,
        messages: messages,
        conversations: conversations,
        model: model,
        gateway: gateway,
      );
      await db.customStatement("""
      CREATE TRIGGER fail_tool BEFORE INSERT ON agent_session_messages
      WHEN NEW.role = 'tool'
      BEGIN SELECT RAISE(ABORT, 'private result detail'); END
    """);
      final sent = await facade.send(
        RuntimeSendRequest(
          conversationId: chat.id,
          isNewConversation: false,
          text: 'Read it',
          model: harnessModel,
          identity: db.localDataIdentity,
        ),
      );
      expect(sent.status, RuntimeSendStatus.started);
      final end = await facade
          .watchTurn(chat.id)
          .firstWhere((s) => !s.active && s.lastStopReason != null);
      expect(end.lastStopReason, TurnStopReason.persistenceFailed);
      expect(gateway.invoked, hasLength(1));
      final rewinder = RuntimeResendRewinder(sessions);
      expect(await rewinder.resumableRunSyncId(chat.id), isNull);
      expect(
        (await rewinder.plan(
          conversationId: chat.id,
          userMessageId: sent.userMessageId!,
        )).status,
        RuntimeResendStatus.usedTools,
      );
      await db.customStatement('DROP TRIGGER fail_tool');
      final retry = await facade.resumeInterrupted(
        chat.id,
        identity: db.localDataIdentity,
      );
      expect(retry.status, isNot(RuntimeSendStatus.started));
      expect(gateway.invoked, hasLength(1));
      expect(model.seen, hasLength(1));
      expect(
        (await messages.getMessage(sent.assistantMessageId!))!.status,
        MessageStatus.failed,
      );
      expect(
        (await runs.getRunBySyncId(sent.runSyncId!))!.status,
        AgentRunStatus.failed,
      );
    },
  );
  test(
    'real compaction then URL bookkeeping keeps the delivered answer sent',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final sessions = DriftSessionStore(db);
      final runs = AgentRunRepository(db);
      final messages = MessageRepositoryImpl(db);
      final conversations = ConversationRepositoryImpl(db);
      final chat = await conversations.createConversation(
        title: 'Full evidence',
      );
      final session = await sessions.openChatSession(chat.id);
      await sessions.patchSession(
        session.id,
        AgentSessionStatePatch(stateUpdates: {'existingControl': 'x' * 40000}),
      );
      final history = await sessions.append(session.id, [
        for (var i = 0; i < 40; i++) ...[
          SessionMessageDraft(
            role: SessionRole.assistant,
            kind: SessionMessageKind.normal,
            content: const [],
            toolCalls: [
              SessionToolCall(
                id: 'source-$i',
                name: 'read_file',
                argumentsJson: jsonEncode({
                  'path': '/chat/${'界' * 100}-$i.txt',
                }),
              ),
            ],
          ),
          SessionMessageDraft(
            role: SessionRole.tool,
            kind: SessionMessageKind.normal,
            toolCallId: 'source-$i',
            toolName: 'read_file',
            content: [
              SessionTextPart(
                jsonEncode({
                  'path': '/chat/${'界' * 100}-$i.txt',
                  'revision': 1,
                  'content': 'Synthetic evidence $i',
                  'total_lines': 1,
                  'truncated': false,
                }),
              ),
            ],
          ),
        ],
        for (var i = 0; i < 30; i++)
          SessionMessageDraft(
            role: i.isEven ? SessionRole.user : SessionRole.assistant,
            kind: SessionMessageKind.normal,
            content: [SessionTextPart('Later $i')],
          ),
      ]);
      final compressed =
          await ContextCompressor(
            texts: const HermesPromptTextsAdapter(),
          ).compress(
            store: sessions,
            session: (await sessions.getSession(session.id))!,
            active: history,
            contextLength: 128000,
            force: true,
            summarizer:
                ({
                  required instructions,
                  required transcript,
                  required maxOutputTokens,
                }) async => 'Short summary',
          );
      expect(compressed.applied, isTrue);
      expect(
        utf8
            .encode(jsonEncode((await sessions.getSession(session.id))!.state))
            .length,
        lessThanOrEqualTo(40960),
        reason: 'Leave 24 KiB for later bookkeeping',
      );
      final model = ScriptedModel([
        () async* {
          final run = await db.select(db.agentRuns).getSingle();
          await runs.updateMetadata(
            id: run.id,
            update: (metadata) => {
              ...metadata,
              agentObservedUrlDigestsMetadataKey: List.generate(
                500,
                (i) => i.toRadixString(16).padLeft(32, '0'),
              ),
            },
          );
          yield const StreamingChunk(
            content: 'Delivered answer',
            finishReason: 'stop',
          );
        },
      ]);
      final facade = buildHarnessFacade(
        db: db,
        sessions: sessions,
        runs: runs,
        messages: messages,
        conversations: conversations,
        model: model,
        gateway: CountingGateway(),
      );
      final sent = await facade.send(
        RuntimeSendRequest(
          conversationId: chat.id,
          isNewConversation: false,
          text: 'Next turn',
          model: harnessModel,
          identity: db.localDataIdentity,
        ),
      );
      expect(sent.status, RuntimeSendStatus.started);
      final end = await facade
          .watchTurn(chat.id)
          .firstWhere((s) => !s.active && s.lastStopReason != null);
      expect(end.lastStopReason, TurnStopReason.completed);
      final row = (await messages.getMessage(sent.assistantMessageId!))!;
      expect(row.status, MessageStatus.sent);
      expect(row.content, 'Delivered answer');
      expect(
        (await runs.getRunBySyncId(sent.runSyncId!))!.status,
        AgentRunStatus.completed,
      );
      final saved = (await sessions.getSession(session.id))!;
      expect(saved.state['existingControl'], 'x' * 40000);
      expect(
        utf8.encode(jsonEncode(saved.state)).length,
        lessThanOrEqualTo(65536),
      );
      expect(saved.state[agentObservedUrlDigestsMetadataKey], hasLength(500));
      // Compaction leaves the original evidence available for a later reread.
      final original = await sessions.page(session.id, limit: 1000);
      expect(
        original.singleWhere((r) => r.id == history[1].id).text,
        history[1].text,
      );
    },
  );
  for (final phase in ['url_state', 'citation']) {
    test(
      '$phase follow-up write failure cannot revoke a delivered answer',
      () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final sessions = DriftSessionStore(db);
        final runs = AgentRunRepository(db);
        final messages = MessageRepositoryImpl(db);
        final conversations = ConversationRepositoryImpl(db);
        final chat = await conversations.createConversation(
          title: 'Follow-up fault',
        );
        if (phase == 'url_state') {
          await db.customStatement("""
          CREATE TRIGGER fail_metadata BEFORE UPDATE OF state_json ON agent_sessions
          WHEN json_extract(NEW.state_json, '\$.agentObservedUrlDigests') IS NOT NULL
          BEGIN SELECT RAISE(ABORT, 'private follow-up detail'); END
        """);
        } else {
          await db.customStatement("""
          CREATE TRIGGER fail_citation BEFORE INSERT ON citations
          BEGIN SELECT RAISE(ABORT, 'private follow-up detail'); END
        """);
        }
        final model = ScriptedModel([
          () async* {
            final run = await db.select(db.agentRuns).getSingle();
            await runs.updateMetadata(
              id: run.id,
              update: (metadata) => {
                ...metadata,
                agentObservedUrlDigestsMetadataKey: ['a' * 32],
              },
            );
            yield const StreamingChunk(
              content: 'Delivered answer',
              finishReason: 'stop',
              citations: [
                WebSearchCitation(
                  url: 'https://example.org/a',
                  title: 'Source',
                ),
              ],
            );
          },
        ]);
        final facade = buildHarnessFacade(
          db: db,
          sessions: sessions,
          runs: runs,
          messages: messages,
          conversations: conversations,
          model: model,
          gateway: CountingGateway(),
        );
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final sent = await facade.send(
          RuntimeSendRequest(
            conversationId: chat.id,
            isNewConversation: false,
            text: 'Read',
            model: harnessModel,
            identity: db.localDataIdentity,
          ),
        );
        final end = await facade
            .watchTurn(chat.id)
            .firstWhere((s) => !s.active && s.lastStopReason != null);
        expect(end.lastStopReason, TurnStopReason.completed);
        final row = (await messages.getMessage(sent.assistantMessageId!))!;
        expect(row.status, MessageStatus.sent);
        expect(row.content, 'Delivered answer');
        expect(
          (await runs.getRunBySyncId(sent.runSyncId!))!.status,
          AgentRunStatus.completed,
        );
        expect(
          lines.join('\n'),
          contains('agent.runtime_bookkeeping.degraded'),
        );
        expect(lines.join('\n'), contains('causeCode='));
        if (phase == 'citation') {
          final afterDelivery = lines.singleWhere(
            (line) => line.contains('phase=after_delivery'),
          );
          expect(afterDelivery, contains('step=citations'));
          expect(afterDelivery, contains('causeCode=agent_session_sql_failed'));
          expect(afterDelivery, contains('sqlResultCode=19'));
          expect(afterDelivery, contains('sqlExtendedResultCode=1811'));
        }
        expect(lines.join('\n'), isNot(contains('private follow-up detail')));
        expect(lines.join('\n'), isNot(contains('Delivered answer')));
        expect(lines.join('\n'), isNot(contains('https://example.org/a')));
      },
    );
  }
}
