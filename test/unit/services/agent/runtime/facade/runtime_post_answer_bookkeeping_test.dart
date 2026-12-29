// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart' show AgentRun;
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../learning/learning_rig.dart' show LearningRig;
import 'runtime_facade_harness.dart';

class _FaultyRuns extends AgentRunRepository {
  _FaultyRuns(super.db, this.fault);
  final String fault;
  var attempts = 0;
  var failRead = false;
  final terminalEntered = Completer<void>();
  final terminalRelease = Completer<void>();

  @override
  Future<AgentRun> getRun(int id) {
    if (failRead) {
      failRead = false;
      throw const SessionPersistenceException('synthetic_read_fault');
    }
    return super.getRun(id);
  }

  @override
  Future<bool> markRunTerminalIfActive({
    required int id,
    required AgentRunStatus status,
    String? progressLabel,
    String? resultMarkdown,
    String? errorMessage,
    Map<String, dynamic>? metadataPatch,
    bool clearProgressLabel = true,
  }) async {
    attempts++;
    if (fault == 'held_terminal' && attempts == 1) {
      terminalEntered.complete();
      await terminalRelease.future;
    }
    if (fault == 'run_terminal' && attempts == 1) {
      throw const SessionPersistenceException('synthetic_terminal_fault');
    }
    final saved = await super.markRunTerminalIfActive(
      id: id,
      status: status,
      progressLabel: progressLabel,
      resultMarkdown: resultMarkdown,
      errorMessage: errorMessage,
      metadataPatch: metadataPatch,
      clearProgressLabel: clearProgressLabel,
    );
    if (fault == 'run_metadata' && attempts == 1) failRead = true;
    if (fault == 'terminal_timeout' && attempts == 1) {
      throw TimeoutException('private unknown write outcome');
    }
    return saved;
  }
}

void main() {
  for (final fault in [
    'none',
    'held_terminal',
    'citations',
    'learning',
    'run_terminal',
    'run_metadata',
    'terminal_timeout',
  ]) {
    test(
      '$fault fault keeps the delivered run complete and hands off input',
      () async {
        final rig = await LearningRig.create();
        final db = rig.db;
        final sessions = rig.sessions;
        final runs = _FaultyRuns(db, fault);
        final messages = MessageRepositoryImpl(db);
        final conversations = ConversationRepositoryImpl(db);
        final chatId = rig.conversationId;
        final session = await sessions.openChatSession(chatId);
        await sessions.patchSession(
          session.id,
          AgentSessionStatePatch(
            counters: session.counters.copyWith(turnsSinceMemory: 9),
          ),
        );
        if (fault == 'citations') {
          await db.customStatement("""
          CREATE TRIGGER fail_citation BEFORE INSERT ON citations
          BEGIN SELECT RAISE(ABORT, 'private citation fault'); END
        """);
        } else if (fault == 'learning') {
          await db.customStatement("""
          CREATE TRIGGER fail_learning BEFORE INSERT ON agent_learning_jobs
          BEGIN SELECT RAISE(ABORT, 'private learning fault'); END
        """);
        }
        final entered = Completer<void>();
        final release = Completer<void>();
        final settled = Completer<void>();
        final gateway = CountingGateway();
        final model = ScriptedModel([
          toolCallReply('one-tool'),
          () async* {
            entered.complete();
            await release.future;
            yield const StreamingChunk(
              content: 'Delivered answer',
              finishReason: 'stop',
              citations: [
                WebSearchCitation(
                  url: 'https://example.org/source',
                  title: 'Source',
                ),
              ],
            );
          },
          textReply('Queued answer'),
        ]);
        final facade = buildHarnessFacade(
          db: db,
          sessions: sessions,
          runs: runs,
          messages: messages,
          conversations: conversations,
          model: model,
          gateway: gateway,
          learning: rig.coordinator,
        );
        addTearDown(facade.dispose);
        facade.onWorkSettled = () {
          if (!facade.hasActiveTurns && !settled.isCompleted) {
            settled.complete();
          }
        };
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        RuntimeSendRequest request(String text) => RuntimeSendRequest(
          conversationId: chatId,
          isNewConversation: false,
          text: text,
          model: harnessModel,
          identity: db.localDataIdentity,
        );
        final sent = await facade.send(request('First input'));
        try {
          await entered.future.timeout(const Duration(seconds: 5));
          if (fault == 'held_terminal') {
            release.complete();
            await runs.terminalEntered.future.timeout(
              const Duration(seconds: 5),
            );
          }
          expect(
            (await facade.send(request('Queued input'))).status,
            RuntimeSendStatus.queuedAsSteer,
          );
          if (!release.isCompleted) release.complete();
          if (fault == 'held_terminal') runs.terminalRelease.complete();
          await settled.future.timeout(const Duration(seconds: 10));
          await rig.coordinator.idle();

          final row = (await messages.getMessage(sent.assistantMessageId!))!;
          expect(row.status, MessageStatus.sent);
          expect(row.content, 'Delivered answer');
          final run = (await runs.getRunBySyncId(sent.runSyncId!))!;
          expect(run.status, AgentRunStatus.completed);
          expect(run.completedAt, isNotNull);
          final metadata = runs.decodeMetadata(run.metadata);
          expect(metadata['v2ToolCallCount'], 1);
          expect(metadata['statusReason'], 'completed');
          expect(gateway.invoked, hasLength(1));
          expect(model.seen, hasLength(3));
          final rows = await messages.getMessages(chatId);
          expect(
            rows.where((row) => row.content == 'Queued input'),
            hasLength(1),
          );
          expect(
            rows.where((row) => row.role == MessageRole.assistant),
            hasLength(2),
          );
          expect(
            rows.where((row) => row.content == 'Queued answer'),
            hasLength(1),
          );
          expect(
            await messages.getCitations(row.id),
            hasLength(fault == 'citations' ? 0 : 1),
          );
          final jobs = await rig.allJobs();
          if (fault == 'learning') {
            expect(jobs, isEmpty);
          } else {
            expect(jobs.single.turnRunId, run.id);
            expect(jobs.single.reviewMemory, isTrue);
          }
          final failures = lines.where(
            (line) => line.contains('agent.runtime_bookkeeping.degraded'),
          );
          expect(
            failures,
            hasLength(['none', 'held_terminal'].contains(fault) ? 0 : 1),
          );
          if (!['none', 'held_terminal'].contains(fault)) {
            final step = switch (fault) {
              'terminal_timeout' => 'run_terminal',
              'run_metadata' => 'url_digests',
              _ => fault,
            };
            expect(failures.single, contains('step=$step'));
            expect(failures.single, contains('causeCode='));
            if (fault == 'terminal_timeout') {
              expect(failures.single, contains('timedOut=true'));
              expect(
                failures.single,
                contains(
                  'causeCode=remote_operation_outcome_unknown_unclassified',
                ),
              );
              expect(
                runs.attempts,
                2,
                reason: 'One write for each distinct turn',
              );
            }
          }
          expect(lines.join('\n'), isNot(contains('private citation fault')));
          expect(lines.join('\n'), isNot(contains('private learning fault')));
          expect(lines.join('\n'), isNot(contains('Delivered answer')));
          expect(
            lines.join('\n'),
            isNot(contains('https://example.org/source')),
          );
        } finally {
          if (!release.isCompleted) release.complete();
          if (!runs.terminalRelease.isCompleted) {
            runs.terminalRelease.complete();
          }
          await facade.stop(chatId);
          await rig.coordinator.idle();
        }
      },
    );
  }
}
