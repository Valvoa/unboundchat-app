// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/prompt_types.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';
import 'package:unboundchat/services/agent/runtime/session/session_tail_repair.dart';

import '../../../../../helpers/test_database.dart';

class _Gateway extends Fake implements RuntimeCapabilityGateway {
  @override
  Future<void> recordSearchSourceUrls(
    RuntimeTurnScope turn,
    Iterable<String> urls,
  ) async {}

  @override
  AgentCapabilityDefinition? definition(String kernelName) =>
      AgentCapabilityDefinition(
        name: kernelName,
        description: '',
        parameters: const {},
        requiredPermissionCategory:
            AgentPermissionCategory.workspaceContentRead,
        purity: kernelName == 'read'
            ? AgentCapabilityPurity.pureRead
            : AgentCapabilityPurity.sideEffecting,
        costClass: AgentCapabilityCostClass.cheap,
      );
}

void main() {
  test(
    'repair closes read-only and side-effecting calls with different effects',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final conversationId = await db
          .into(db.conversations)
          .insert(ConversationsCompanion.insert(title: 'Repair'));
      final store = DriftSessionStore(db);
      final session = await store.openChatSession(conversationId);
      final surface = ToolSurface(
        tools: [
          for (final (name, kernel, effect) in [
            ('read_file', 'read', ToolEffectClass.readOnly),
            ('write_file', 'write', ToolEffectClass.localWrite),
          ])
            RuntimeToolSpec(
              name: name,
              functionSchema: const {},
              binding: KernelDirectBinding(kernel),
              parallelClass: ToolParallelClass.barrier,
              effectClass: effect,
              kernelNames: {kernel},
              familyId: 'files',
            ),
        ],
        serverTools: const [],
        aliases: const {},
      );
      await store.freezePrompt(
        session.id,
        FrozenPrompt(
          systemPrompt: 'system',
          stableChars: 6,
          toolSchemas: const [],
          surface: surface.toManifest(),
          inputsFingerprint: 'f',
          modelKey: 'm',
          frozenAt: DateTime(2026),
        ),
      );
      await store.append(session.id, [
        const SessionMessageDraft(
          role: SessionRole.assistant,
          kind: SessionMessageKind.normal,
          content: [],
          toolCalls: [
            SessionToolCall(id: 'r', name: 'read_file', argumentsJson: '{}'),
            SessionToolCall(id: 'w', name: 'write_file', argumentsJson: '{}'),
          ],
        ),
      ]);
      final repaired = await SessionTailRepair(
        store,
      ).repair(session.id, _Gateway());
      expect(
        repaired
            .where((row) => row.role == SessionRole.tool)
            .map((row) => row.effect),
        [SessionEffect.none, SessionEffect.unknown],
      );
      expect(repaired.last.role, SessionRole.notice);
      expect((await store.getSession(session.id))!.activeTurnRunId, isNull);
      expect(
        await SessionTailRepair(store).repair(session.id, _Gateway()),
        isEmpty,
      );
    },
  );
}
