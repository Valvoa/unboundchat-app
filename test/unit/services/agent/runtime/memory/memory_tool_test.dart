// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/agent/domain/memory_store/memory_store.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_batch_planner.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_read_models.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_memory_store_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_settings.dart';
import 'package:unboundchat/services/agent/runtime/contracts/run_context_registry.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/memory/memory_tool.dart';
import 'package:unboundchat/services/agent/trace/agent_fault_classifier.dart';
import '../../../../../helpers/test_database.dart';

void main() {
  test(
    'memory context policy and parser failures classify across result boundary',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final run = await AgentRunRepository(
        db,
      ).createRun(query: 'test', title: 'test');
      final token = AgentRunCancellationToken(
        runId: run.id,
        syncId: run.syncId!,
      );
      addTearDown(token.dispose);
      RuntimeTurnScope scope({
        bool privateChat = false,
        AgentRuntimeSettings settings = const AgentRuntimeSettings(),
      }) {
        final ledger = SkillReadLedger();
        final now = DateTime.now();
        return RuntimeTurnScope(
          run: run,
          session: AgentSessionRecord(
            id: 1,
            sessionUuid: 'session',
            kind: AgentSessionKind.chat,
            compressionCount: 0,
            counters: const SessionNudgeCounters(),
            todos: const [],
            state: const {},
            createdAt: now,
            updatedAt: now,
          ),
          kind: TurnKind.live,
          model: const UnifiedModel(
            id: 'test',
            name: 'Test',
            provider: ApiProviderType.openRouter,
          ),
          workspace: const WorkspaceScopeBinding(conversationId: 1),
          token: token,
          surface: ToolSurface.empty,
          skillLedger: ledger,
          skillViews: SkillReadSession(ledger),
          memoryApplier: MemoryBatchApplier(),
          trustedUrlFetchHosts: const {},
          attended: true,
          skillActor: SkillActor.foregroundAgent,
          userRequestedSkillEdit: false,
          privateChat: privateChat,
          projectId: null,
          settings: settings,
        );
      }

      final contexts = InMemoryRuntimeRunContextRegistry();
      final capability = RuntimeMemoryCapability(
        DriftMemoryRepository(db),
        contexts,
      );
      Future<void> check(Map<String, dynamic> args, String expected) async {
        final result = await capability.execute(
          AgentCapabilityCall(
            run: run,
            name: 'v2_memory',
            arguments: args,
            executionScope: AgentCapabilityExecutionScope(
              runtimeTier: AgentCapabilityTier.agent,
              advertisedCapabilityNames: {'v2_memory'},
            ),
          ),
        );
        final fault = AgentFaultClassifier.capability(result, 'v2_memory')!;
        expect(fault.code, expected);
        expect(fault.origin, 'kernel.result');
      }

      await check({}, 'tool_state_invalid');
      contexts.bind(run.id, scope(privateChat: true));
      await check({}, 'permission_denied');
      contexts.bind(
        run.id,
        scope(
          settings: const AgentRuntimeSettings(
            memoryEnabled: false,
            userProfileEnabled: false,
          ),
        ),
      );
      for (final target in ['memory', 'user']) {
        await check({
          'target': target,
          'action': 'add',
          'content': 'test',
        }, 'permission_denied');
      }
      contexts.bind(run.id, scope());
      for (final args in <Map<String, dynamic>>[
        {'target': 'invalid'},
        {'operations': 'invalid'},
        {
          'operations': [42],
        },
        {'action': 'invalid'},
        {},
      ]) {
        await check(args, 'arguments_invalid');
      }
    },
  );
}
