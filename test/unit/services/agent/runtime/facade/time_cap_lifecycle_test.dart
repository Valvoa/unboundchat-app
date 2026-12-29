// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/data/runtime/runtime_resend_rewinder.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/facade/agent_runtime_facade_impl.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';

import '../../../../../helpers/test_database.dart';
import 'runtime_facade_harness.dart';

void main() {
  for (final summary in [true, false]) {
    test('time cap settles the visible row and run ($summary)', () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final sessions = DriftSessionStore(db);
      final runs = AgentRunRepository(db);
      final messages = MessageRepositoryImpl(db);
      final conversations = ConversationRepositoryImpl(db);
      final chat = await conversations.createConversation(title: 'Time cap');
      final reason = TurnStopReason.values.byName(
        summary ? 'timeCapSummary' : 'timeCapNoSummary',
      );
      final facade = buildHarnessFacade(
        db: db,
        sessions: sessions,
        runs: runs,
        messages: messages,
        conversations: conversations,
        model: ScriptedModel([]),
        gateway: CountingGateway(),
        loopOverride: _CappedLoop(reason, summary: summary),
      );
      addTearDown(facade.dispose);
      final settled = facade
          .watchTurn(chat.id)
          .firstWhere((turn) => !turn.active && turn.lastStopReason != null);
      final sent = await facade.send(
        RuntimeSendRequest(
          conversationId: chat.id,
          isNewConversation: false,
          text: 'Research',
          model: harnessModel,
          identity: db.localDataIdentity,
        ),
      );
      expect((await settled).lastStopReason, reason);
      final row = (await messages.getMessage(sent.assistantMessageId!))!;
      expect(row.status, summary ? MessageStatus.sent : MessageStatus.failed);
      expect(
        row.content,
        summary
            ? 'Partial report.'
            : 'The turn reached its time limit without an answer.',
      );
      final run = (await db.select(db.agentRuns).get()).single;
      expect(
        run.status,
        summary ? AgentRunStatus.completed : AgentRunStatus.failed,
      );
      expect(runs.decodeMetadata(run.metadata)['statusReason'], reason.name);
      expect(
        await RuntimeResendRewinder(sessions).resumableRunSyncId(chat.id),
        summary ? isNull : run.syncId,
      );
    });
  }

  for (final reason in [
    TurnStopReason.budgetExhausted,
    TurnStopReason.timeCapSummary,
  ]) {
    for (final closing in [TurnClosing.canned, TurnClosing.model]) {
      for (final failFirstWrite in [false, true]) {
        final canned = closing == TurnClosing.canned;
        test('a ${closing.name} closing at ${reason.name} is stored as '
            '${canned ? 'a stop without an answer' : 'completed'}'
            '${failFirstWrite ? ' by the completion fallback' : ''}', () async {
          final db = createTestDatabase();
          addTearDown(db.close);
          final sessions = DriftSessionStore(db);
          final runs = _FirstTerminalWriteFails(db, fail: failFirstWrite);
          final messages = MessageRepositoryImpl(db);
          final conversations = ConversationRepositoryImpl(db);
          final chat = await conversations.createConversation(
            title: 'Time cap',
          );
          final text = canned ? 'Canned closing line.' : 'Model summary.';
          final facade = buildHarnessFacade(
            db: db,
            sessions: sessions,
            runs: runs,
            messages: messages,
            conversations: conversations,
            model: ScriptedModel([]),
            gateway: CountingGateway(),
            loopOverride: _CappedLoop(
              reason,
              summary: true,
              text: text,
              closing: closing,
            ),
          );
          addTearDown(facade.dispose);
          final settled = facade
              .watchTurn(chat.id)
              .firstWhere(
                (turn) => !turn.active && turn.lastStopReason != null,
              );
          final sent = await facade.send(
            RuntimeSendRequest(
              conversationId: chat.id,
              isNewConversation: false,
              text: 'Research',
              model: harnessModel,
              identity: db.localDataIdentity,
            ),
          );
          expect((await settled).lastStopReason, reason);
          // The person keeps the delivered line either way.
          final row = (await messages.getMessage(sent.assistantMessageId!))!;
          expect(row.status, MessageStatus.sent);
          expect(row.content, text);
          final run = (await db.select(db.agentRuns).get()).single;
          expect(runs.attempts, failFirstWrite ? 2 : 1);
          expect(
            run.status,
            canned ? AgentRunStatus.failed : AgentRunStatus.completed,
          );
          expect(
            runs.decodeMetadata(run.metadata)['statusReason'],
            canned ? 'timeCapNoSummary' : reason.name,
          );
          expect(run.resultMarkdown, text);
          // Only a budget stop leaves a resumable run; a research time-cap
          // summary never did, canned or not.
          expect(
            await RuntimeResendRewinder(sessions).resumableRunSyncId(chat.id),
            reason == TurnStopReason.budgetExhausted ? run.syncId : isNull,
          );
        });
      }
    }
  }

  test('runtimeTurnTerminal stores every outcome as the facade did', () {
    const delivered = {
      TurnStopReason.completed,
      TurnStopReason.iterationCapSummary,
      TurnStopReason.timeCapSummary,
      TurnStopReason.budgetExhausted,
    };
    for (final reason in TurnStopReason.values) {
      for (final closing in TurnClosing.values) {
        final terminal = runtimeTurnTerminal(
          TurnOutcome(
            reason: reason,
            iterationsUsed: 1,
            toolCallCount: 0,
            reviewMemory: false,
            reviewSkills: false,
            closing: closing,
          ),
        );
        final cannedAtLimit =
            closing == TurnClosing.canned &&
            (reason == TurnStopReason.budgetExhausted ||
                reason == TurnStopReason.timeCapSummary);
        final label = '${reason.name}/${closing.name}';
        expect(
          terminal.status,
          cannedAtLimit
              ? AgentRunStatus.failed
              : delivered.contains(reason)
              ? AgentRunStatus.completed
              : reason == TurnStopReason.cancelled
              ? AgentRunStatus.cancelled
              : AgentRunStatus.failed,
          reason: label,
        );
        final stored = cannedAtLimit ? 'timeCapNoSummary' : reason.name;
        expect(terminal.statusReason, stored, reason: label);
        expect(terminal.stopReason, stored, reason: label);
      }
    }
    final refused = runtimeTurnTerminal(
      const TurnOutcome(
        reason: TurnStopReason.modelFailed,
        iterationsUsed: 1,
        toolCallCount: 0,
        reviewMemory: false,
        reviewSkills: false,
        errorCode: AppErrorCode.providerInvalidRequest,
      ),
    );
    expect(refused.status, AgentRunStatus.failed);
    expect(refused.statusReason, 'invalidRequest');
    expect(refused.stopReason, 'modelFailed');
  });
}

class _FirstTerminalWriteFails extends AgentRunRepository {
  _FirstTerminalWriteFails(super.db, {required this.fail});
  final bool fail;
  var attempts = 0;

  @override
  Future<bool> markRunTerminalIfActive({
    required int id,
    required AgentRunStatus status,
    String? progressLabel,
    String? resultMarkdown,
    String? errorMessage,
    Map<String, dynamic>? metadataPatch,
    bool clearProgressLabel = true,
  }) {
    attempts++;
    if (fail && attempts == 1) {
      throw const SessionPersistenceException('synthetic_terminal_fault');
    }
    return super.markRunTerminalIfActive(
      id: id,
      status: status,
      progressLabel: progressLabel,
      resultMarkdown: resultMarkdown,
      errorMessage: errorMessage,
      metadataPatch: metadataPatch,
      clearProgressLabel: clearProgressLabel,
    );
  }
}

class _CappedLoop implements TurnLoop {
  _CappedLoop(
    this.reason, {
    required this.summary,
    this.text = 'Partial report.',
    this.closing = TurnClosing.none,
  });
  final TurnStopReason reason;
  final bool summary;
  final String text;
  final TurnClosing closing;

  @override
  TurnHandle start(TurnRequest request) => _CappedHandle(
    request,
    TurnOutcome(
      reason: reason,
      finalText: summary ? text : null,
      iterationsUsed: 9,
      toolCallCount: 3,
      reviewMemory: false,
      reviewSkills: false,
      closing: closing,
    ),
  );
}

class _CappedHandle implements TurnHandle {
  _CappedHandle(this.request, this.result);
  final TurnRequest request;
  final TurnOutcome result;
  @override
  int get runId => request.scope.run.id;
  @override
  String get runSyncId => request.scope.run.syncId!;
  @override
  Stream<TurnEvent> get events => const Stream.empty();
  @override
  Future<TurnOutcome> get outcome async => result;
  @override
  void cancel() => request.scope.token.cancel();
}
