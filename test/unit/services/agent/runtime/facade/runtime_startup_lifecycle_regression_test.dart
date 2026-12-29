// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_settings.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/agent/runtime/contracts/prompt_types.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/prompt/prompt_inputs_resolver.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/agent_orchestrator_service.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/agent/runtime/bridge/orchestrator_runtime_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/model_call.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';

import '../../../../../helpers/test_database.dart';
import 'runtime_facade_harness.dart';

class _HeldInputs extends Fake implements PromptInputsResolver {
  final entered = Completer<void>();
  final release = Completer<PromptBuildInputs>();
  @override
  Future<PromptBuildInputs> resolve({
    required AgentSessionRecord session,
    required int? projectId,
    required UnifiedModel model,
    required ToolSurface surface,
    required bool privateChat,
    required AgentRuntimeSettings settings,
    SkillIndexSource? skillSource,
  }) {
    entered.complete();
    return release.future;
  }
}

class _UnusedModels extends Fake implements AgentModelResolver {}

class _HeldOwnedRunRead extends AgentRunRepository {
  _HeldOwnedRunRead(super.db, this.registry);
  final AgentRunLifecycleRegistry registry;
  final entered = Completer<AgentRun>();
  final release = Completer<AgentRun>();
  bool refuseTerminal = false;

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
    if (refuseTerminal) throw StateError('Synthetic terminal storage refusal');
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

  @override
  Future<AgentRun> getRun(int id) async {
    final row = await super.getRun(id);
    if (!entered.isCompleted && registry.isActive(row.syncId!)) {
      entered.complete(row);
      return release.future;
    }
    return row;
  }
}

void main() {
  late AppDatabase db;
  setUp(() => db = createTestDatabase());
  tearDown(() => db.close());

  test(
    'registered startup cleanup refusal keeps debt and blocks partition drain',
    () async {
      final registry = AgentRunLifecycleRegistry();
      final runs = _HeldOwnedRunRead(db, registry);
      final orchestrator = AgentOrchestratorService(
        runRepository: runs,
        lifecycleRegistry: registry,
      );
      final gateway = OrchestratorRuntimeGateway(
        orchestrator: orchestrator,
        kernel: AgentCapabilityKernel(
          [],
          runRepository: runs,
          permissionService: AgentPermissionService(runs),
        ),
        models: _UnusedModels(),
      );
      final conversations = ConversationRepositoryImpl(db);
      final model = ScriptedModel([textReply('must not dispatch')]);
      final facade = buildHarnessFacade(
        db: db,
        sessions: DriftSessionStore(db),
        runs: runs,
        messages: MessageRepositoryImpl(db),
        conversations: conversations,
        model: model,
        gateway: gateway,
      );
      final chat = await conversations.createConversation(
        title: 'Cleanup refusal',
      );
      final send = facade.send(
        RuntimeSendRequest(
          conversationId: chat.id,
          isNewConversation: false,
          text: 'Start',
          model: harnessModel,
          identity: db.localDataIdentity,
        ),
      );
      final run = await runs.entered.future.timeout(const Duration(seconds: 2));
      final entry = registry.bySyncId(run.syncId!)!;
      final failedCompletion = expectLater(entry.completion, throwsStateError);
      runs.refuseTerminal = true;
      await expectLater(
        facade.barrier.closeAndWait().timeout(const Duration(seconds: 2)),
        throwsA(isA<LocalDataWorkAdmissionCloseException>()),
      );
      expect(
        (await send.timeout(const Duration(seconds: 2))).status,
        RuntimeSendStatus.persistenceFailed,
      );
      await failedCompletion;
      expect(facade.hasActiveTurns, isTrue);
      expect(registry.bySyncId(run.syncId!), same(entry));
      expect(registry.activeEntries, hasLength(1));
      expect(model.seen, isEmpty);
      runs.release.completeError(StateError('Synthetic late row failure'));
      await Future<void>.delayed(Duration.zero);
      expect(registry.activeEntries, hasLength(1));
      expect(model.seen, isEmpty);
    },
  );

  test(
    'direct orchestrator cancellation joins held registered startup read',
    () async {
      final registry = AgentRunLifecycleRegistry();
      final runs = _HeldOwnedRunRead(db, registry);
      final orchestrator = AgentOrchestratorService(
        runRepository: runs,
        lifecycleRegistry: registry,
      );
      final gateway = OrchestratorRuntimeGateway(
        orchestrator: orchestrator,
        kernel: AgentCapabilityKernel(
          [],
          runRepository: runs,
          permissionService: AgentPermissionService(runs),
        ),
        models: _UnusedModels(),
      );
      final conversations = ConversationRepositoryImpl(db);
      final model = ScriptedModel([textReply('must not dispatch')]);
      final facade = buildHarnessFacade(
        db: db,
        sessions: DriftSessionStore(db),
        runs: runs,
        messages: MessageRepositoryImpl(db),
        conversations: conversations,
        model: model,
        gateway: gateway,
      );
      final chat = await conversations.createConversation(
        title: 'Direct cancellation',
      );
      final send = facade.send(
        RuntimeSendRequest(
          conversationId: chat.id,
          isNewConversation: false,
          text: 'Start',
          model: harnessModel,
          identity: db.localDataIdentity,
        ),
      );
      final run = await runs.entered.future.timeout(const Duration(seconds: 2));
      final entry = registry.bySyncId(run.syncId!)!;
      await orchestrator
          .cancelRun(run.syncId!)
          .timeout(const Duration(seconds: 2));
      expect(
        (await send.timeout(const Duration(seconds: 2))).status,
        RuntimeSendStatus.persistenceFailed,
      );
      await entry.completion.timeout(const Duration(seconds: 2));
      await facade.barrier.closeAndWait().timeout(const Duration(seconds: 2));
      expect(facade.hasActiveTurns, isFalse);
      expect(facade.contexts.lookup(run.id), isNull);
      expect((await runs.getRun(run.id)).status, AgentRunStatus.cancelled);
      expect(model.seen, isEmpty);
      runs.release.completeError(StateError('late synthetic row read failure'));
      await Future<void>.delayed(Duration.zero);
      expect(registry.activeEntries, isEmpty);
      expect(model.seen, isEmpty);
    },
  );

  for (final bootstrapWait in [false, true]) {
    test(
      'Stop before run creation settles held ${bootstrapWait ? 'real bootstrap' : 'budget'}',
      () async {
        final conversations = ConversationRepositoryImpl(db);
        final model = ScriptedModel([textReply('must not dispatch')]);
        final entered = Completer<void>();
        final budget = Completer<bool>();
        final inputs = _HeldInputs();
        final facade = buildHarnessFacade(
          db: db,
          sessions: DriftSessionStore(db),
          runs: AgentRunRepository(db),
          messages: MessageRepositoryImpl(db),
          conversations: conversations,
          model: model,
          gateway: CountingGateway(),
          promptInputs: bootstrapWait ? inputs : null,
          budgetWait: bootstrapWait
              ? null
              : () {
                  entered.complete();
                  return budget.future;
                },
        );
        final chat = await conversations.createConversation(
          title: 'Early startup',
        );
        final send = facade.send(
          RuntimeSendRequest(
            conversationId: chat.id,
            isNewConversation: false,
            text: 'Start',
            model: harnessModel,
            identity: db.localDataIdentity,
          ),
        );
        await (bootstrapWait ? inputs.entered.future : entered.future).timeout(
          const Duration(seconds: 2),
        );
        expect(facade.isTurnInProgress(chat.id), isTrue);
        await facade.stop(chat.id);
        if (bootstrapWait) {
          // Stop revokes publication immediately; the original prompt read
          // still owns its native close and must settle before partition drain.
          var sendSettled = false;
          final observedSend = send.then((result) {
            sendSettled = true;
            return result;
          });
          var drained = false;
          final drain = facade.barrier.closeAndWait().then((_) {
            drained = true;
          });
          await Future<void>.delayed(Duration.zero);
          expect(sendSettled, isFalse);
          expect(drained, isFalse);
          expect(facade.hasActiveTurns, isTrue);
          expect(model.seen, isEmpty);
          inputs.release.completeError(StateError('late input read failure'));
          expect(
            (await observedSend.timeout(const Duration(seconds: 2))).status,
            RuntimeSendStatus.persistenceFailed,
          );
          await drain.timeout(const Duration(seconds: 2));
        }
        expect(
          (await send.timeout(const Duration(seconds: 2))).status,
          RuntimeSendStatus.persistenceFailed,
        );
        await facade.barrier.closeAndWait().timeout(const Duration(seconds: 2));
        expect(facade.hasActiveTurns, isFalse);
        expect(model.seen, isEmpty);
        if (!bootstrapWait) {
          budget.completeError(StateError('late budget read failure'));
        }
        await Future<void>.delayed(Duration.zero);
        expect(await (db.select(db.agentRuns)).get(), isEmpty);
        expect(model.seen, isEmpty);
      },
    );
  }

  for (final closeAdmission in [false, true]) {
    for (final lateFailure in [false, true]) {
      test('held fallback settles before release '
          'close=$closeAdmission lateFailure=$lateFailure', () async {
        final conversations = ConversationRepositoryImpl(db);
        final model = ScriptedModel([textReply('must not dispatch')]);
        final entered = Completer<void>();
        final lookup = Completer<UnifiedModel?>();
        final facade = buildHarnessFacade(
          db: db,
          sessions: DriftSessionStore(db),
          runs: AgentRunRepository(db),
          messages: MessageRepositoryImpl(db),
          conversations: conversations,
          model: model,
          gateway: CountingGateway(),
          fallbackLookup: (_) {
            entered.complete();
            return lookup.future;
          },
        );
        final chat = await conversations.createConversation(title: 'Held');
        final send = facade.send(
          RuntimeSendRequest(
            conversationId: chat.id,
            isNewConversation: false,
            text: 'Wait',
            model: harnessModel,
            identity: db.localDataIdentity,
          ),
        );
        await entered.future.timeout(const Duration(seconds: 2));
        if (closeAdmission) {
          await facade.barrier.closeAndWait().timeout(
            const Duration(seconds: 2),
          );
        } else {
          await facade.stop(chat.id);
        }
        expect(
          (await send.timeout(const Duration(seconds: 2))).status,
          RuntimeSendStatus.persistenceFailed,
        );
        expect(facade.isTurnInProgress(chat.id), isFalse);
        expect(model.seen, isEmpty);
        if (lateFailure) {
          lookup.completeError(StateError('late synthetic lookup failure'));
        } else {
          lookup.complete(null);
        }
        await Future<void>.delayed(Duration.zero);
        expect(model.seen, isEmpty);
        expect(facade.isTurnInProgress(chat.id), isFalse);
      });
    }
  }

  test(
    'failed startup releases the conversation and a later send answers',
    () async {
      final conversations = ConversationRepositoryImpl(db);
      final messages = MessageRepositoryImpl(db);
      final model = ScriptedModel([textReply('The next answer')]);
      var failLookup = true;
      final facade = buildHarnessFacade(
        db: db,
        sessions: DriftSessionStore(db),
        runs: AgentRunRepository(db),
        messages: messages,
        conversations: conversations,
        model: model,
        gateway: CountingGateway(),
        fallbackLookup: (_) async {
          if (failLookup) throw StateError('synthetic catalog unavailable');
          return null;
        },
      );
      final chat = await conversations.createConversation(title: 'Startup');
      RuntimeSendRequest request(String text) => RuntimeSendRequest(
        conversationId: chat.id,
        isNewConversation: false,
        text: text,
        model: harnessModel,
        identity: db.localDataIdentity,
      );
      final failed = await facade.send(request('First ask'));
      expect(failed.status, RuntimeSendStatus.persistenceFailed);
      expect(facade.isTurnInProgress(chat.id), isFalse);
      final rows = await messages.getMessages(chat.id);
      expect(rows.last.status, MessageStatus.failed);
      failLookup = false;
      final settled = facade
          .watchTurn(chat.id)
          .firstWhere(
            (state) =>
                !state.active &&
                state.lastStopReason == TurnStopReason.completed,
          );
      expect(
        (await facade.send(request('Second ask'))).status,
        RuntimeSendStatus.started,
      );
      await settled.timeout(const Duration(seconds: 2));
      // Terminal UI state precedes actual background/continuation retirement.
      // Stop joins that already-terminal owner before checking idle admission.
      await facade.stop(chat.id).timeout(const Duration(seconds: 2));
      expect(model.seen, hasLength(1));
      final completed = (await messages.getMessages(chat.id)).last;
      expect(completed.content, 'The next answer');
      expect(completed.status, MessageStatus.sent);
      expect(facade.isTurnInProgress(chat.id), isFalse);
    },
  );
}
