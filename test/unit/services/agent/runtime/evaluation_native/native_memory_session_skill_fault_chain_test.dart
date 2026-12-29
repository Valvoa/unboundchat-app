// SPDX-License-Identifier: MIT
// Zero inference: production native SQLite stores and capability executors.
// This composes storage/executor semantics; it does not claim model-turn,
// permission-gateway, external-provider, or full tool-surface qualification.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart'
    show MessageRole, MessageStatus;
import 'package:unboundchat/features/agent/data/repositories/agent_memory_store_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_skill_store_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/memory_store/memory_store.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_settings.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_batch_planner.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_model.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_read_models.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/runtime/contracts/run_context_registry.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/memory/memory_tool.dart';
import 'package:unboundchat/services/agent/runtime/recall/session_search_service.dart';
import 'package:unboundchat/services/agent/runtime/recall/session_search_tool.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';
import 'package:unboundchat/services/agent/runtime/skills/skill_tools.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../../../../helpers/test_database.dart';

const _model = UnifiedModel(
  id: 'zero-inference',
  name: 'zero-inference',
  provider: ApiProviderType.selfHosted,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'native memory abort recovers through session persistence recall and skill fence',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final memories = DriftMemoryRepository(db, SyncQueueManager(db));
      final skills = DriftSkillRepository(db);
      final sessions = DriftSessionStore(db);
      final contexts = InMemoryRuntimeRunContextRegistry();
      final sourceId = await db
          .into(db.conversations)
          .insert(ConversationsCompanion.insert(title: 'Synthetic source'));
      final readerId = await db
          .into(db.conversations)
          .insert(ConversationsCompanion.insert(title: 'Synthetic reader'));
      final session = await sessions.openChatSession(sourceId);
      final run = await AgentRunRepository(db).createRun(
        query: 'synthetic',
        title: 'native chain',
        conversationId: sourceId,
      );
      void bind(
        AgentSessionRecord active, {
        bool private = false,
        SkillActor actor = SkillActor.foregroundAgent,
      }) {
        final ledger = SkillReadLedger();
        contexts.bind(
          run.id,
          RuntimeTurnScope(
            run: run,
            session: active,
            kind: TurnKind.live,
            model: _model,
            workspace: WorkspaceScopeBinding(
              conversationId: active.conversationId,
            ),
            token: AgentRunCancellationToken(
              runId: run.id,
              syncId: run.syncId!,
            ),
            surface: ToolSurface.empty,
            skillLedger: ledger,
            skillViews: SkillReadSession(ledger),
            memoryApplier: MemoryBatchApplier(),
            trustedUrlFetchHosts: const {},
            attended: true,
            skillActor: actor,
            userRequestedSkillEdit: false,
            privateChat: private,
            projectId: null,
            settings: const AgentRuntimeSettings(),
          ),
        );
      }

      Future<AgentCapabilityResult> call(
        AgentCapabilityExecutor executor,
        Map<String, dynamic> args,
      ) => executor.execute(
        AgentCapabilityCall(
          run: run,
          name: executor.definition.name,
          arguments: args,
          executionScope: null,
        ),
      );
      bind(session);
      final memory = RuntimeMemoryCapability(memories, contexts);
      final seeded = await call(memory, {
        'target': 'memory',
        'operations': [
          {'action': 'add', 'content': 'synthetic-first'},
          {'action': 'add', 'content': 'synthetic-second'},
        ],
      });
      expect(seeded.data['success'], true);
      final queueBefore = (await db.select(db.syncQueue).get())
          .map((r) => r.toJson())
          .toList();
      final rowsBefore = (await db.select(db.agentMemories).get())
          .map((r) => r.toJson())
          .toList();
      await db.customStatement(
        "CREATE TRIGGER native_chain_abort BEFORE UPDATE ON agent_memories WHEN OLD.summary = 'synthetic-second' BEGIN SELECT RAISE(ABORT, 'synthetic_write_fault'); END",
      );
      await expectLater(
        call(memory, {
          'target': 'memory',
          'operations': [
            {
              'action': 'replace',
              'old_text': 'synthetic-first',
              'content': 'forbidden-partial',
            },
            {
              'action': 'replace',
              'old_text': 'synthetic-second',
              'content': 'forbidden-second',
            },
          ],
        }),
        throwsA(isA<Exception>()),
      );
      expect(
        (await db.select(db.agentMemories).get())
            .map((r) => r.toJson())
            .toList(),
        rowsBefore,
      );
      expect(
        (await db.select(db.syncQueue).get()).map((r) => r.toJson()).toList(),
        queueBefore,
      );
      await db.customStatement('DROP TRIGGER native_chain_abort');
      expect(
        (await call(memory, {
          'target': 'memory',
          'action': 'replace',
          'old_text': 'synthetic-first',
          'content': 'synthetic-recovered',
        })).data['success'],
        true,
      );
      final recovered = (await memories.loadState()).memoryEntries;
      expect(recovered, ['synthetic-recovered', 'synthetic-second']);
      SessionMessageDraft draft(String text, {int? copy}) =>
          SessionMessageDraft(
            role: SessionRole.user,
            kind: SessionMessageKind.normal,
            content: [SessionTextPart(text)],
            copyOfId: copy,
          );
      final persisted = await sessions.append(session.id, [
        draft(recovered.join('|')),
      ]);
      final sessionRowsBefore = (await db.select(db.agentSessions).get())
          .map((r) => r.toJson())
          .toList();
      final transcriptRowsBefore =
          (await db.select(db.agentSessionMessages).get())
              .map((r) => r.toJson())
              .toList();
      await expectLater(
        sessions.append(session.id, [
          draft('forbidden-transcript-partial'),
          draft('bad-copy', copy: 999999),
        ]),
        throwsA(isA<SessionPersistenceException>()),
      );
      expect(
        (await db.select(db.agentSessions).get())
            .map((r) => r.toJson())
            .toList(),
        sessionRowsBefore,
      );
      expect(
        (await db.select(db.agentSessionMessages).get())
            .map((r) => r.toJson())
            .toList(),
        transcriptRowsBefore,
      );
      expect(
        (await sessions.activeMessages(session.id)).map((r) => r.id),
        persisted.map((r) => r.id),
      );
      expect((await sessions.getSession(session.id))!.state, session.state);
      final reopened = DriftSessionStore(db);
      expect((await reopened.activeMessages(session.id)).map((r) => r.text), [
        recovered.join('|'),
      ]);
      expect(
        (await reopened.append(session.id, [
          draft('synthetic-followup'),
        ])).single.seq,
        persisted.single.seq + 1,
      );
      // Recall intentionally indexes visible chat messages, not internal agent rows.
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: sourceId,
              role: MessageRole.assistant,
              content: recovered.join('|'),
              status: MessageStatus.sent,
            ),
          );
      bind(await sessions.openChatSession(readerId));
      final recall = RuntimeSessionSearchCapability(
        DriftSessionSearchService(db, MessageRepositoryImpl(db)),
        contexts,
      );
      final found = await call(recall, {'query': 'synthetic-recovered'});
      final results = found.data['results'] as List;
      expect(results, hasLength(1));
      expect(jsonEncode(results), contains('synthetic-recovered'));
      expect(jsonEncode(results), isNot(contains('forbidden-partial')));
      bind(await sessions.openChatSession(readerId), private: true);
      expect(
        (await call(recall, {'query': 'synthetic-recovered'})).data['success'],
        false,
      );
      expect(
        (await call(memory, {
          'target': 'memory',
          'action': 'add',
          'content': 'private-leak',
        })).data['success'],
        false,
      );
      expect((await memories.loadState()).memoryEntries, recovered);
      await skills.importPackage(
        SkillPackage.fromSkillMd(
          '---\nname: synthetic-chain\ndescription: Synthetic qualification only\n---\nOriginal synthetic body',
        ),
        provenance: SkillProvenance.agent,
      );
      bind(await sessions.openChatSession(readerId));
      final view = RuntimeSkillCapability('v2_skill_view', skills, contexts);
      final manage = RuntimeSkillCapability(
        'v2_skill_manage',
        skills,
        contexts,
      );
      final patch = {
        'action': 'patch',
        'name': 'synthetic-chain',
        'old_string': 'Original synthetic body',
        'new_string': 'Recovered synthetic body',
      };
      expect((await call(manage, patch)).data['success'], false);
      expect(
        (await call(view, {'name': 'synthetic-chain'})).data['success'],
        true,
      );
      expect((await call(manage, patch)).data['success'], true);
      await skills.refresh();
      expect(
        skills.getPackage('synthetic-chain')!.body,
        'Recovered synthetic body',
      );
      // A fresh run context cannot reuse another turn's read-before-write ledger.
      bind(await sessions.openChatSession(readerId));
      final secondPatch = {
        'action': 'patch',
        'name': 'synthetic-chain',
        'old_string': 'Recovered synthetic body',
        'new_string': 'Forbidden unread edit',
      };
      expect((await call(manage, secondPatch)).data['success'], false);
      await skills.refresh();
      expect(
        skills.getPackage('synthetic-chain')!.body,
        'Recovered synthetic body',
      );
      final stale = await skills.snapshotForScope();
      SkillPackage package(String body) => SkillPackage.fromSkillMd(
        '---\nname: synthetic-chain\ndescription: Synthetic qualification only\n---\n$body',
      );
      await skills.commit(
        [
          SkillMutation(
            'synthetic-chain',
            package('Concurrent synthetic edit').copyWith(
              files: const {
                'references/control.md': SkillFile(
                  content: 'Synthetic support bytes',
                  kind: SkillFileKind.references,
                ),
              },
            ),
          ),
        ],
        actor: SkillActor.user,
        reason: 'user_edit',
      );
      final skillRowsBefore = (await db.select(db.agentSkills).get())
          .map((r) => r.toJson())
          .toList();
      final skillFilesBefore = (await db.select(db.agentSkillFiles).get())
          .map((r) => r.toJson())
          .toList();
      expect(skillFilesBefore, hasLength(1));
      final versionsBefore = (await db.select(db.agentSkillVersions).get())
          .map((r) => r.toJson())
          .toList();
      await expectLater(
        stale.commit(
          [SkillMutation('synthetic-chain', package('Forbidden stale edit'))],
          actor: SkillActor.user,
          reason: 'user_edit',
        ),
        throwsFormatException,
      );
      await skills.refresh();
      expect(
        skills.getPackage('synthetic-chain')!.body,
        'Concurrent synthetic edit',
      );
      expect(
        (await db.select(db.agentSkills).get()).map((r) => r.toJson()).toList(),
        skillRowsBefore,
      );
      expect(
        (await db.select(db.agentSkillFiles).get())
            .map((r) => r.toJson())
            .toList(),
        skillFilesBefore,
      );
      expect(
        (await db.select(db.agentSkillVersions).get())
            .map((r) => r.toJson())
            .toList(),
        versionsBefore,
      );
      final receipt =
          Platform.environment['UNBOUND_NATIVE_MEMORY_CHAIN_RECEIPT'];
      if (receipt != null) {
        await File(receipt).writeAsString(
          jsonEncode({
            'scope': 'production_native_executor_storage_composition_only',
            'inference_calls': 0,
            'memory_atomic_abort': true,
            'sync_queue_atomic_abort': true,
            'memory_retry_recovered': true,
            'session_append_atomic_abort': true,
            'session_reopen_and_sequence_recovery': true,
            'visible_history_recall': true,
            'private_memory_and_recall_denied': true,
            'skill_read_before_write_and_fresh_context_fence': true,
            'skill_stale_snapshot_commit_atomic_fence': true,
            'not_qualified': [
              'permission_gateway',
              'model_turn_dispatch',
              'external_providers',
              'process_restart',
            ],
          }),
          flush: true,
        );
      }
    },
  );
}
