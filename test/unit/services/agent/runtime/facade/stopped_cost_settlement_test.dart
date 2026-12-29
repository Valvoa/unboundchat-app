// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/domain/agent_run_usage.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/cost/cost_reservation_ledger.dart';

import '../../../../../helpers/test_database.dart';
import 'runtime_facade_harness.dart';

// The bridge's pending-cost exception is private and has no error code.
final class _PendingCostException implements Exception {
  const _PendingCostException();
}

class _JoiningSessionStore extends DriftSessionStore {
  _JoiningSessionStore(super.db);
  final cleanupStarted = Completer<void>();
  final cleanupRelease = Completer<void>();

  @override
  Future<void> patchSession(int id, AgentSessionStatePatch patch) async {
    if (patch.clearActiveTurn) {
      cleanupStarted.complete();
      await cleanupRelease.future;
    }
    await super.patchSession(id, patch);
  }
}

class _CostSettlementGateway extends CountingGateway {
  _CostSettlementGateway(this.runs, {required this.pending});
  final AgentRunRepository runs;
  final bool pending;

  @override
  Future<void> recordModelCallUsage(
    RuntimeTurnScope turn, {
    required UnifiedModel model,
    String? generationId,
    TokenUsage? usage,
    GenerationAdmissionReservation? admission,
    Object? failure,
  }) async {
    await runs.updateMetadata(
      id: turn.run.id,
      update: (metadata) => {
        ...metadata,
        agentRunUsageMetadataKey: AgentRunUsage(
          generationCount: 1,
          pendingCostCount: pending ? 1 : 0,
          unavailableCostCount: pending ? 0 : 1,
        ).toJson(),
        if (pending)
          agentPendingCostSettlementsMetadataKey: [
            AgentPendingCostSettlement(
              generationId: 'synthetic-generation',
              modelId: model.id,
              provider: model.provider.name,
              createdAt: DateTime.utc(2026, 10, 6),
            ).toJson(),
          ],
      },
    );
    if (pending) throw const _PendingCostException();
    throw StateError('synthetic cost settlement failure');
  }
}

void main() {
  test('Stop saves partial answer text without a stop notice', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final messages = MessageRepositoryImpl(db);
    final conversations = ConversationRepositoryImpl(db);
    final chat = await conversations.createConversation(title: 'Partial');
    final reply = StreamController<StreamingChunk>();
    final facade = buildHarnessFacade(
      db: db,
      sessions: DriftSessionStore(db),
      runs: AgentRunRepository(db),
      messages: messages,
      conversations: conversations,
      model: ScriptedModel([() => reply.stream]),
      gateway: CountingGateway(),
    );
    addTearDown(facade.dispose);
    final partial = facade
        .watchTurn(chat.id)
        .firstWhere(
          (state) => state.active && state.streamingText == 'Partial answer',
        );
    final settled = facade
        .watchTurn(chat.id)
        .firstWhere((state) => !state.active && state.lastStopReason != null);
    final sent = await facade.send(
      RuntimeSendRequest(
        conversationId: chat.id,
        isNewConversation: false,
        text: 'hello',
        model: harnessModel,
        identity: db.localDataIdentity,
      ),
    );
    expect(sent.status, RuntimeSendStatus.started);
    reply.add(const StreamingChunk(content: 'Partial answer'));
    await partial;
    final stop = facade.stop(chat.id);
    await reply.close();
    await stop;
    expect((await settled).lastStopReason, TurnStopReason.cancelled);
    final row = (await messages.getMessage(sent.assistantMessageId!))!;
    expect(row.status, MessageStatus.cancelled);
    expect(row.content, 'Partial answer');
  });

  for (final pending in [true, false]) {
    test(
      'Stop keeps ${pending ? 'pending' : 'failed'} cost separate',
      () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final sessions = _JoiningSessionStore(db);
        final runs = AgentRunRepository(db);
        final messages = MessageRepositoryImpl(db);
        final conversations = ConversationRepositoryImpl(db);
        final chat = await conversations.createConversation(title: 'Stop');
        final facade = buildHarnessFacade(
          db: db,
          sessions: sessions,
          runs: runs,
          messages: messages,
          conversations: conversations,
          model: ScriptedModel([textReply('answer')]),
          gateway: _CostSettlementGateway(runs, pending: pending),
        );
        final settled = facade
            .watchTurn(chat.id)
            .firstWhere(
              (state) => !state.active && state.lastStopReason != null,
            );
        final sent = await facade.send(
          RuntimeSendRequest(
            conversationId: chat.id,
            isNewConversation: false,
            text: 'hello',
            model: harnessModel,
            identity: db.localDataIdentity,
          ),
        );
        expect(sent.status, RuntimeSendStatus.started);
        await sessions.cleanupStarted.future;
        final stop = facade.stop(chat.id);
        sessions.cleanupRelease.complete();
        await stop;
        expect((await settled).lastStopReason, TurnStopReason.cancelled);
        final row = (await messages.getMessage(sent.assistantMessageId!))!;
        expect(row.status, MessageStatus.cancelled);
        // Settlement failed before an answer was published. B19 leaves the
        // saved text empty and presents Stop separately from answer content.
        expect(row.content, isEmpty);
        final run = (await runs.getRunBySyncId(sent.runSyncId!))!;
        expect(run.status, AgentRunStatus.cancelled);
        final metadata = runs.decodeMetadata(run.metadata);
        expect(metadata['statusReason'], 'cancelled');
        final cost = AgentRunUsage.fromMetadata(metadata);
        expect(cost.pendingCostCount, pending ? 1 : 0);
        expect(cost.unavailableCostCount, pending ? 0 : 1);
        expect(
          AgentPendingCostSettlement.fromMetadata(metadata),
          hasLength(pending ? 1 : 0),
        );
        final session = (await sessions.getChatSession(chat.id))!;
        expect(session.activeTurnRunId, isNull);
        expect(session.state.containsKey('interruptedRunSyncId'), isFalse);
        facade.dispose();
      },
    );
  }
}
