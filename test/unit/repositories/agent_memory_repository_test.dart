// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/drift.dart' show Value, Variable;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_memory_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_memory.dart';
import 'package:unboundchat/features/agent/domain/agent_memory_relevance_scorer.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../helpers/test_database.dart';
import '../../helpers/test_data_builders.dart';

void main() {
  late AppDatabase db;
  late AgentMemoryRepository repository;

  setUp(() {
    db = createTestDatabase();
    repository = AgentMemoryRepository(db);
  });

  tearDown(() async {
    await db.close();
  });

  group('AgentMemoryRepository', () {
    test(
      'creates, updates, soft-deletes, and restores visible local memories',
      () async {
        final project = await _createProject(db);

        final created = await repository.createApprovedMemory(
          AgentMemoryDraft(
            type: AgentMemoryType.preference,
            title: 'Writing tone',
            summary: 'Use direct summaries for release notes.',
            details: const {'label': 'release_notes', 'priority': 2},
            scope: AgentMemoryScope.project,
            projectId: project.id,
            provenance: const {'kind': 'manual', 'sourceCount': 1},
            confidence: 0.9,
            confidenceReason: 'Approved by user',
          ),
        );

        expect(created.memoryUuid, isNotEmpty);
        expect(created.isUserVisible, isTrue);
        expect(created.includeInHydration, isTrue);
        expect(created.createdBy, 'user');
        expect(await db.select(db.syncQueue).get(), isEmpty);

        final projectRows = await repository.listMemories(
          AgentMemoryFilter(projectId: project.id),
        );
        expect(projectRows.single.memoryUuid, created.memoryUuid);

        final updated = await repository.updateMemory(
          created.memoryUuid,
          const AgentMemoryPatch(
            title: 'Release note tone',
            includeInHydration: false,
            details: {'label': 'release_notes', 'priority': 1},
          ),
          actor: 'user',
        );

        expect(updated!.title, 'Release note tone');
        expect(updated.includeInHydration, isFalse);
        expect(jsonDecode(updated.detailsJson!) as Map<String, dynamic>, {
          'label': 'release_notes',
          'priority': 1,
        });
        expect(await db.select(db.syncQueue).get(), isEmpty);

        expect(
          await repository.softDeleteMemory(created.memoryUuid, actor: 'user'),
          isTrue,
        );
        expect(await repository.getMemoryByUuid(created.memoryUuid), isNull);
        final deleted = await repository.getMemoryByUuid(
          created.memoryUuid,
          includeDeleted: true,
        );
        expect(deleted!.isDeleted, isTrue);
        expect(deleted.deletedAt, isNotNull);
        expect(deleted.deletedBy, 'user');
        expect(await db.select(db.syncQueue).get(), isEmpty);

        expect(
          await repository.restoreMemory(created.memoryUuid, actor: 'user'),
          isTrue,
        );
        final restored = await repository.getMemoryByUuid(created.memoryUuid);
        expect(restored!.isDeleted, isFalse);
        expect(restored.deletedAt, isNull);
        expect(restored.deletedBy, isNull);
        expect(restored.includeInHydration, isFalse);
        expect(await db.select(db.syncQueue).get(), isEmpty);
      },
    );

    test('synced delete preserves an attempted unknown server base', () async {
      final queueManager = SyncQueueManager(db);
      final syncRepository = AgentMemoryRepository(db, queueManager);
      final created = await syncRepository.createApprovedMemory(
        const AgentMemoryDraft(
          type: AgentMemoryType.preference,
          title: 'Legacy pending memory',
          summary: 'Preserve the ambiguous server base during delete.',
          scope: AgentMemoryScope.global,
        ),
      );
      await (db.update(
        db.agentMemories,
      )..where((t) => t.id.equals(created.id))).write(
        const AgentMemoriesCompanion(
          syncId: Value('memory-legacy-delete'),
          localRevision: Value(2),
        ),
      );
      await queueManager.removeForEntity(
        entityType: 'agent_memory',
        entityId: created.id,
      );
      final originalQueue = await insertTestSyncQueueItem(
        db,
        entityType: 'agent_memory',
        entityId: created.id,
        syncId: 'memory-legacy-delete',
        operation: SyncOperation.update,
        hasAttemptedWrite: true,
      );

      await syncRepository.softDeleteMemory(created.memoryUuid);

      final queued = (await db.select(db.syncQueue).get()).single;
      expect(queued.id, originalQueue.id);
      expect(queued.operation, SyncOperation.delete);
      expect(queued.baseRevision, isNull);
      expect(queued.hasAttemptedWrite, isTrue);
    });

    test('restoring a synced tombstone creates a new sync identity', () async {
      final queueManager = SyncQueueManager(db);
      final syncRepository = AgentMemoryRepository(db, queueManager);
      final created = await syncRepository.createApprovedMemory(
        const AgentMemoryDraft(
          type: AgentMemoryType.preference,
          title: 'Restorable memory',
          summary: 'Preserve this content under a fresh identity.',
          scope: AgentMemoryScope.global,
        ),
      );
      await (db.update(
        db.agentMemories,
      )..where((t) => t.id.equals(created.id))).write(
        const AgentMemoriesCompanion(
          syncId: Value('memory-server-tombstone'),
          localRevision: Value(2),
        ),
      );
      await queueManager.removeForEntity(
        entityType: 'agent_memory',
        entityId: created.id,
      );
      await syncRepository.softDeleteMemory(created.memoryUuid);
      await queueManager.removeForEntity(
        entityType: 'agent_memory',
        entityId: created.id,
      );

      expect(await syncRepository.restoreMemory(created.memoryUuid), isTrue);

      final memories = await db.select(db.agentMemories).get();
      expect(memories, hasLength(2));
      final tombstone = memories.singleWhere((row) => row.id == created.id);
      final restored = memories.singleWhere((row) => row.id != created.id);
      expect(tombstone.isDeleted, isTrue);
      expect(tombstone.syncId, 'memory-server-tombstone');
      expect(restored.isDeleted, isFalse);
      expect(restored.memoryUuid, isNot(created.memoryUuid));
      expect(restored.syncId, isNot('memory-server-tombstone'));
      expect(restored.localRevision, 1);
      expect(restored.pendingSync, isTrue);
      expect(restored.title, created.title);
      final queued = (await db.select(db.syncQueue).get()).single;
      expect(queued.entityId, restored.id);
      expect(queued.operation, SyncOperation.create);
    });

    test(
      'enforces memory scope rules and conversation project matching',
      () async {
        final projectA = await _createProject(db, name: 'Project A');
        final projectB = await _createProject(db, name: 'Project B');
        final conversation = await _createConversation(
          db,
          projectId: projectA.id,
        );

        await expectLater(
          () => repository.createApprovedMemory(
            AgentMemoryDraft(
              type: AgentMemoryType.decision,
              title: 'Invalid global',
              summary: 'This should not be stored.',
              scope: AgentMemoryScope.global,
              projectId: projectA.id,
            ),
          ),
          throwsA(isA<ArgumentError>()),
        );

        await expectLater(
          () => repository.createApprovedMemory(
            const AgentMemoryDraft(
              type: AgentMemoryType.task,
              title: 'Invalid project',
              summary: 'This should not be stored.',
              scope: AgentMemoryScope.project,
            ),
          ),
          throwsA(isA<ArgumentError>()),
        );

        await expectLater(
          () => repository.createApprovedMemory(
            AgentMemoryDraft(
              type: AgentMemoryType.decision,
              title: 'Invalid conversation project',
              summary: 'This should not be stored.',
              scope: AgentMemoryScope.conversation,
              projectId: projectB.id,
              conversationId: conversation.id,
            ),
          ),
          throwsA(isA<ArgumentError>()),
        );
      },
    );

    test('rejects oversized fields and unsafe JSON metadata', () async {
      await expectLater(
        () => repository.createApprovedMemory(
          AgentMemoryDraft(
            type: AgentMemoryType.preference,
            title: 'x' * (AgentMemoryLimits.maxTitleChars + 1),
            summary: 'Too long.',
            scope: AgentMemoryScope.global,
          ),
        ),
        throwsA(isA<ArgumentError>()),
      );

      await expectLater(
        () => repository.createApprovedMemory(
          const AgentMemoryDraft(
            type: AgentMemoryType.preference,
            title: 'Unsafe details',
            summary: 'Unsafe detail metadata should be rejected.',
            details: {'body': 'not stored'},
            scope: AgentMemoryScope.global,
          ),
        ),
        throwsA(isA<ArgumentError>()),
      );

      await expectLater(
        () => repository.createApprovedMemory(
          const AgentMemoryDraft(
            type: AgentMemoryType.preference,
            title: 'Unsafe provenance',
            summary: 'Unsafe provenance metadata should be rejected.',
            scope: AgentMemoryScope.global,
            provenance: {'url': 'https://example.com/item?x=1'},
          ),
        ),
        throwsA(isA<ArgumentError>()),
      );

      await expectLater(
        () => repository.createApprovedMemory(
          const AgentMemoryDraft(
            type: AgentMemoryType.preference,
            title: 'Invalid confidence',
            summary: 'Confidence must stay bounded.',
            scope: AgentMemoryScope.global,
            confidence: 1.1,
          ),
        ),
        throwsA(isA<ArgumentError>()),
      );
    });

    test(
      'hydrates only active visible rows with sanitized DTO fields',
      () async {
        final project = await _createProject(db);
        final conversation = await _createConversation(
          db,
          projectId: project.id,
        );

        final global = await repository.createApprovedMemory(
          const AgentMemoryDraft(
            type: AgentMemoryType.preference,
            title: 'Global tone',
            summary: 'Use concise status summaries.',
            scope: AgentMemoryScope.global,
            details: {'label': 'global'},
          ),
        );
        final projectMemory = await repository.createApprovedMemory(
          AgentMemoryDraft(
            type: AgentMemoryType.decision,
            title: 'Project boundary',
            summary: 'Keep project memory local.',
            scope: AgentMemoryScope.project,
            projectId: project.id,
          ),
        );
        final conversationMemory = await repository.createApprovedMemory(
          AgentMemoryDraft(
            type: AgentMemoryType.task,
            title: 'Conversation follow-up',
            summary: 'Review memory entries before release.',
            scope: AgentMemoryScope.conversation,
            projectId: project.id,
            conversationId: conversation.id,
            provenance: const {'kind': 'manual'},
          ),
        );
        await repository.createApprovedMemory(
          AgentMemoryDraft(
            type: AgentMemoryType.task,
            title: 'Archived task',
            summary: 'Archived rows do not hydrate.',
            scope: AgentMemoryScope.project,
            projectId: project.id,
            status: AgentMemoryStatus.archived,
          ),
        );
        await repository.createApprovedMemory(
          AgentMemoryDraft(
            type: AgentMemoryType.task,
            title: 'Hydration disabled',
            summary: 'Disabled rows do not hydrate.',
            scope: AgentMemoryScope.project,
            projectId: project.id,
            includeInHydration: false,
          ),
        );
        final deleted = await repository.createApprovedMemory(
          AgentMemoryDraft(
            type: AgentMemoryType.task,
            title: 'Deleted task',
            summary: 'Deleted rows do not hydrate.',
            scope: AgentMemoryScope.project,
            projectId: project.id,
          ),
        );
        await repository.softDeleteMemory(deleted.memoryUuid);

        final hydrated = await repository.hydrateForAgent(
          AgentMemoryHydrationScope.conversation(
            conversationId: conversation.id,
            projectId: project.id,
          ),
          const AgentMemoryHydrationLimits(limit: 10),
        );
        final titles = hydrated.map((entry) => entry.title).toSet();

        expect(
          titles,
          containsAll([
            global.title,
            projectMemory.title,
            conversationMemory.title,
          ]),
        );
        expect(hydrated, hasLength(3));
        expect(
          hydrated.singleWhere((entry) => entry.title == global.title).toJson(),
          {
            'type': 'preference',
            'title': 'Global tone',
            'summary': 'Use concise status summaries.',
            'scope': 'global',
            'status': 'active',
            'confidence': 1.0,
          },
        );
      },
    );

    test(
      'hydrates only relevant visible rows within the allowed scope',
      () async {
        final project = await _createProject(db);
        final conversation = await _createConversation(
          db,
          projectId: project.id,
        );
        final otherProject = await _createProject(db, name: 'Other project');

        await repository.createApprovedMemory(
          const AgentMemoryDraft(
            type: AgentMemoryType.preference,
            title: 'Global release tone',
            summary: 'Use direct release summaries for store testing.',
            scope: AgentMemoryScope.global,
          ),
        );
        await repository.createApprovedMemory(
          AgentMemoryDraft(
            type: AgentMemoryType.decision,
            title: 'Windows release checklist',
            summary: 'Confirm signing and store testing before release.',
            scope: AgentMemoryScope.project,
            projectId: project.id,
            confidence: 0.8,
          ),
        );
        await repository.createApprovedMemory(
          AgentMemoryDraft(
            type: AgentMemoryType.task,
            title: 'Project travel note',
            summary: 'Pack chargers for the trip.',
            scope: AgentMemoryScope.project,
            projectId: project.id,
          ),
        );
        await repository.createApprovedMemory(
          AgentMemoryDraft(
            type: AgentMemoryType.decision,
            title: 'Other project release',
            summary: 'Release notes for a different project.',
            scope: AgentMemoryScope.project,
            projectId: otherProject.id,
          ),
        );

        final scopedOnly = await repository.hydrateForAgent(
          AgentMemoryHydrationScope.conversation(
            conversationId: conversation.id,
            projectId: project.id,
            includeGlobal: false,
          ),
          const AgentMemoryHydrationLimits(limit: 10),
          relevanceQuery: 'Prepare the Windows release checklist',
        );

        expect(scopedOnly.map((entry) => entry.title), [
          'Windows release checklist',
        ]);

        final withGlobal = await repository.hydrateForAgent(
          AgentMemoryHydrationScope.conversation(
            conversationId: conversation.id,
            projectId: project.id,
            includeGlobal: true,
          ),
          const AgentMemoryHydrationLimits(limit: 10),
          relevanceQuery: 'Prepare the release checklist',
        );

        expect(withGlobal.map((entry) => entry.title), [
          'Windows release checklist',
          'Global release tone',
        ]);
      },
    );

    test(
      'relevance selects an old match before the bounded candidate window',
      () async {
        final exact = await repository.createApprovedMemory(
          const AgentMemoryDraft(
            type: AgentMemoryType.decision,
            title: 'Forgotten anchor phrase',
            summary: 'Use the matching release choice.',
            scope: AgentMemoryScope.global,
          ),
        );
        final base = DateTime.utc(2026, 9, 8);
        await (db.update(db.agentMemories)
              ..where((row) => row.id.equals(exact.id)))
            .write(AgentMemoriesCompanion(updatedAt: Value(base)));
        for (var i = 0; i < AgentMemoryLimits.maxListLimit + 10; i++) {
          final recent = await repository.createApprovedMemory(
            AgentMemoryDraft(
              type: AgentMemoryType.record,
              title: 'Recent unrelated note $i',
              summary: 'No matching words are stored here.',
              scope: AgentMemoryScope.global,
            ),
          );
          await (db.update(
            db.agentMemories,
          )..where((row) => row.id.equals(recent.id))).write(
            AgentMemoriesCompanion(
              updatedAt: Value(base.add(Duration(minutes: i + 1))),
            ),
          );
        }

        final hydrated = await repository.hydrateForAgent(
          const AgentMemoryHydrationScope.global(),
          const AgentMemoryHydrationLimits(limit: 1),
          relevanceQuery: 'forgotten anchor phrase',
        );

        expect(hydrated.map((entry) => entry.title), [exact.title]);
      },
    );

    test(
      'shortlist adds title and summary matches before applying its cap',
      () async {
        final exact = await repository.createApprovedMemory(
          const AgentMemoryDraft(
            type: AgentMemoryType.decision,
            title: 'Forgotten anchor phrase',
            summary: 'Forgotten anchor phrase appears here too.',
            scope: AgentMemoryScope.global,
          ),
        );
        final base = DateTime.utc(2026, 9, 8);
        await (db.update(db.agentMemories)
              ..where((row) => row.id.equals(exact.id)))
            .write(AgentMemoriesCompanion(updatedAt: Value(base)));
        for (var i = 0; i < AgentMemoryLimits.maxListLimit + 10; i++) {
          final recent = await repository.createApprovedMemory(
            AgentMemoryDraft(
              type: AgentMemoryType.record,
              title: 'Forgotten anchor phrase $i',
              summary: 'No matching words are stored here.',
              scope: AgentMemoryScope.global,
            ),
          );
          await (db.update(
            db.agentMemories,
          )..where((row) => row.id.equals(recent.id))).write(
            AgentMemoriesCompanion(
              updatedAt: Value(base.add(Duration(minutes: i + 1))),
            ),
          );
        }

        final hydrated = await repository.hydrateForAgent(
          const AgentMemoryHydrationScope.global(),
          const AgentMemoryHydrationLimits(limit: 1),
          relevanceQuery: 'forgotten anchor phrase',
        );

        expect(hydrated.map((entry) => entry.title), [exact.title]);
      },
    );

    test('uses the injected relevance scorer for hydration ordering', () async {
      final injectedRepository = AgentMemoryRepository.withScorer(
        db,
        relevanceScorer: const _RiggedRelevanceScorer(),
      );
      await injectedRepository.createApprovedMemory(
        const AgentMemoryDraft(
          type: AgentMemoryType.preference,
          title: 'Release checklist',
          summary: 'Prepare the release checklist.',
          scope: AgentMemoryScope.global,
        ),
      );
      await injectedRepository.createApprovedMemory(
        const AgentMemoryDraft(
          type: AgentMemoryType.preference,
          title: 'Rigged winner',
          summary: 'No lexical overlap with the query.',
          scope: AgentMemoryScope.global,
        ),
      );

      final hydrated = await injectedRepository.hydrateForAgent(
        const AgentMemoryHydrationScope.global(),
        const AgentMemoryHydrationLimits(limit: 2),
        relevanceQuery: 'release checklist',
      );

      expect(hydrated.map((entry) => entry.title), [
        'Rigged winner',
        'Release checklist',
      ]);
    });

    test('looks up memories by explicit provenance references', () async {
      final project = await _createProject(db);
      final run = await db
          .into(db.agentRuns)
          .insertReturning(
            AgentRunsCompanion.insert(
              title: 'Memory run',
              query: 'Approved memory action',
              status: AgentRunStatus.completed,
            ),
          );
      final workspaceFile = await db
          .into(db.agentWorkspaceFiles)
          .insertReturning(
            AgentWorkspaceFilesCompanion.insert(
              runId: run.id,
              filePath: 'agent_workspaces/run/summary.txt',
              fileName: 'summary.txt',
              kind: AgentWorkspaceFileKind.artifact,
              fileSize: 42,
            ),
          );
      final projectFile = await db
          .into(db.projectFiles)
          .insertReturning(
            ProjectFilesCompanion.insert(
              projectId: project.id,
              filePath: 'projects/project/summary.txt',
              fileName: 'summary.txt',
              kind: ProjectFileKind.artifact,
              fileSize: 42,
            ),
          );

      final memory = await repository.createApprovedMemory(
        AgentMemoryDraft(
          type: AgentMemoryType.decision,
          title: 'Approved source',
          summary: 'Persist only the approved summary.',
          scope: AgentMemoryScope.project,
          projectId: project.id,
          sourceKind: AgentMemorySourceKind.agentRun,
          sourceAgentRunId: run.id,
          sourceProjectFileId: projectFile.id,
          sourceWorkspaceFileId: workspaceFile.id,
        ),
      );

      expect(await repository.listByProvenance(sourceAgentRunId: run.id), [
        memory,
      ]);
      expect(
        await repository.listByProvenance(sourceProjectFileId: projectFile.id),
        [memory],
      );
      expect(
        await repository.listByProvenance(
          sourceWorkspaceFileId: workspaceFile.id,
        ),
        [memory],
      );
      expect(await db.select(db.syncQueue).get(), isEmpty);
    });

    test('exports active memories and omits deleted rows by default', () async {
      final kept = await repository.createApprovedMemory(
        const AgentMemoryDraft(
          type: AgentMemoryType.decision,
          title: 'Local-only decision',
          summary: 'Memory persists only in the local database.',
          scope: AgentMemoryScope.global,
          details: {'label': 'privacy'},
          provenance: {'kind': 'manual'},
        ),
      );
      await (db.update(
        db.agentMemories,
      )..where((t) => t.memoryUuid.equals(kept.memoryUuid))).write(
        const AgentMemoriesCompanion(
          detailsJson: Value('{"rawPayload":"secret tool output"}'),
          provenanceJson: Value('{"hiddenPrompt":"do not export"}'),
        ),
      );
      final removed = await repository.createApprovedMemory(
        const AgentMemoryDraft(
          type: AgentMemoryType.task,
          title: 'Removed task',
          summary: 'Deleted memory should not export by default.',
          scope: AgentMemoryScope.global,
        ),
      );
      await repository.softDeleteMemory(removed.memoryUuid);

      final exportedJson =
          jsonDecode(
                await repository.exportMemories(
                  AgentMemoryExportFormat.json,
                  const AgentMemoryFilter(),
                ),
              )
              as List<dynamic>;
      expect(exportedJson, hasLength(1));
      final visible = exportedJson.single as Map<String, dynamic>;
      expect(visible, containsPair('title', 'Local-only decision'));
      expect(
        visible,
        containsPair('summary', 'Memory persists only in the local database.'),
      );
      final exported = jsonEncode(exportedJson);
      expect(exported, isNot(contains(kept.memoryUuid)));
      expect(exported, isNot(contains(removed.memoryUuid)));
      expect(exported, isNot(contains('details')));
      expect(exported, isNot(contains('provenance')));
      expect(exported, isNot(contains('rawPayload')));
      expect(exported, isNot(contains('hiddenPrompt')));

      final exportedMarkdown = await repository.exportMemories(
        AgentMemoryExportFormat.markdown,
        const AgentMemoryFilter(),
      );
      expect(exportedMarkdown, contains('Local-only decision'));
      expect(exportedMarkdown, isNot(contains('Removed task')));
      expect(exportedMarkdown, isNot(contains(kept.memoryUuid)));
      expect(exportedMarkdown, isNot(contains('rawPayload')));

      final withDeleted =
          jsonDecode(
                await repository.exportMemories(
                  AgentMemoryExportFormat.json,
                  const AgentMemoryFilter(includeDeleted: true),
                ),
              )
              as List<dynamic>;
      expect(withDeleted, hasLength(2));
    });

    test('stores imported source kind with approved import value', () async {
      final memory = await repository.createApprovedMemory(
        const AgentMemoryDraft(
          type: AgentMemoryType.continuationState,
          title: 'Imported memory',
          summary: 'Imported summaries remain explicit records.',
          scope: AgentMemoryScope.global,
          sourceKind: AgentMemorySourceKind.imported,
        ),
      );

      final raw = await db
          .customSelect(
            "SELECT source_kind FROM agent_memories WHERE memory_uuid = ?",
            variables: [Variable.withString(memory.memoryUuid)],
          )
          .getSingle();
      expect(raw.read<String>('source_kind'), 'import');

      final exportedJson =
          jsonDecode(
                await repository.exportMemories(
                  AgentMemoryExportFormat.json,
                  const AgentMemoryFilter(),
                ),
              )
              as List<dynamic>;
      expect(
        exportedJson.single as Map<String, dynamic>,
        containsPair('sourceKind', 'import'),
      );
    });
  });

  group('createOrMergeAgentRunMemory', () {
    Future<AgentRun> createRun(String title) {
      return db
          .into(db.agentRuns)
          .insertReturning(
            AgentRunsCompanion.insert(
              title: title,
              query: 'Memory write action',
              status: AgentRunStatus.running,
            ),
          );
    }

    AgentMemoryDraft agentDraft({
      required String title,
      required String summary,
      AgentMemoryScope scope = AgentMemoryScope.global,
      AgentMemoryType type = AgentMemoryType.preference,
      int? projectId,
      int? conversationId,
      int? sourceAgentRunId,
      double confidence = 0.8,
    }) {
      return AgentMemoryDraft(
        type: type,
        title: title,
        summary: summary,
        scope: scope,
        projectId: projectId,
        conversationId: conversationId,
        sourceKind: AgentMemorySourceKind.agentRun,
        sourceAgentRunId: sourceAgentRunId,
        provenance: const {'writer': agentMemoryRememberCapabilityName},
        confidence: confidence,
      );
    }

    test('creates a new memory with agent actor provenance', () async {
      final run = await createRun('Run one');
      final outcome = await repository.createOrMergeAgentRunMemory(
        agentDraft(
          title: 'Prefers dark mode',
          summary: 'The user prefers dark mode in every app surface.',
          sourceAgentRunId: run.id,
        ),
      );

      expect(outcome.action, AgentMemoryWriteAction.created);
      expect(outcome.memory.createdBy, 'agent');
      expect(outcome.memory.updatedBy, 'agent');
      expect(outcome.memory.sourceKind, AgentMemorySourceKind.agentRun);
      expect(outcome.memory.sourceAgentRunId, run.id);
      expect(outcome.memory.isUserVisible, isTrue);
      expect(outcome.memory.includeInHydration, isTrue);
      expect(await db.select(db.syncQueue).get(), isEmpty);
    });

    test('merges near-identical titles keeping the existing title', () async {
      final runA = await createRun('Run A');
      final runB = await createRun('Run B');
      final first = await repository.createOrMergeAgentRunMemory(
        agentDraft(
          title: 'Preferred writing tone for release notes',
          summary: 'Keep release notes terse.',
          sourceAgentRunId: runA.id,
          confidence: 0.6,
        ),
      );

      final second = await repository.createOrMergeAgentRunMemory(
        agentDraft(
          title: 'Preferred release notes writing tone',
          summary: 'Release notes should stay terse and direct.',
          sourceAgentRunId: runB.id,
          confidence: 0.85,
        ),
      );

      expect(second.action, AgentMemoryWriteAction.merged);
      expect(second.memory.memoryUuid, first.memory.memoryUuid);
      // User-curated titles stay sticky; only summary/confidence/source
      // move forward.
      expect(second.memory.title, 'Preferred writing tone for release notes');
      expect(
        second.memory.summary,
        'Release notes should stay terse and direct.',
      );
      expect(second.memory.confidence, 0.85);
      expect(second.memory.sourceAgentRunId, runB.id);
      expect(second.memory.updatedAt.isBefore(first.memory.updatedAt), isFalse);
      final provenance =
          jsonDecode(second.memory.provenanceJson!) as Map<String, dynamic>;
      expect(provenance['mergedFromRunIds'], [runB.id]);

      final all = await repository.listMemories(const AgentMemoryFilter());
      expect(all, hasLength(1));
      expect(await db.select(db.syncQueue).get(), isEmpty);
    });

    test('same normalized title merges despite different content', () async {
      final first = await repository.createOrMergeAgentRunMemory(
        agentDraft(
          title: 'Daily standup schedule',
          summary: 'The team meets at nine every weekday.',
        ),
      );

      final second = await repository.createOrMergeAgentRunMemory(
        agentDraft(
          title: '  Daily standup schedule  ',
          summary: 'The team now meets only on Friday afternoon.',
        ),
      );

      expect(second.action, AgentMemoryWriteAction.merged);
      expect(second.memory.memoryUuid, first.memory.memoryUuid);
      expect(
        second.memory.summary,
        'The team now meets only on Friday afternoon.',
      );
    });

    test('different titles merge when content is near-identical', () async {
      final first = await repository.createOrMergeAgentRunMemory(
        agentDraft(
          title: 'Campsite guest arrival preferences',
          summary: 'Guests receive the gate code when they arrive after 15:00.',
        ),
      );

      final second = await repository.createOrMergeAgentRunMemory(
        agentDraft(
          title: 'Campsite guest arrival checklist',
          summary: 'Guests receive the gate code when they arrive after 15:00.',
        ),
      );

      expect(second.action, AgentMemoryWriteAction.merged);
      expect(second.memory.memoryUuid, first.memory.memoryUuid);
    });

    test('similar titles do not merge when content is distinct', () async {
      await repository.createOrMergeAgentRunMemory(
        agentDraft(
          title: 'Preferred writing tone for release notes',
          summary: 'Keep release notes terse.',
        ),
      );

      final distinct = await repository.createOrMergeAgentRunMemory(
        agentDraft(
          title: 'Preferred release notes writing tone',
          summary: 'Store database backups on encrypted external drives.',
        ),
      );

      expect(distinct.action, AgentMemoryWriteAction.created);
      expect(
        await repository.listMemories(const AgentMemoryFilter()),
        hasLength(2),
      );
    });

    test('does not merge across type, scope, or low title overlap', () async {
      final project = await _createProject(db);
      await repository.createOrMergeAgentRunMemory(
        agentDraft(
          title: 'Preferred writing tone for release notes',
          summary: 'Keep release notes terse.',
        ),
      );

      final differentType = await repository.createOrMergeAgentRunMemory(
        agentDraft(
          title: 'Preferred writing tone for release notes',
          summary: 'Decision copy of the same title.',
          type: AgentMemoryType.decision,
        ),
      );
      expect(differentType.action, AgentMemoryWriteAction.created);

      final differentScope = await repository.createOrMergeAgentRunMemory(
        agentDraft(
          title: 'Preferred writing tone for release notes',
          summary: 'Project copy of the same title.',
          scope: AgentMemoryScope.project,
          projectId: project.id,
        ),
      );
      expect(differentScope.action, AgentMemoryWriteAction.created);

      final lowOverlap = await repository.createOrMergeAgentRunMemory(
        agentDraft(
          title: 'Preferred database vendor selection',
          summary: 'Unrelated durable preference.',
        ),
      );
      expect(lowOverlap.action, AgentMemoryWriteAction.created);

      final all = await repository.listMemories(const AgentMemoryFilter());
      expect(all, hasLength(4));
    });

    test('does not merge across different conversations', () async {
      final conversationA = await _createConversation(db);
      final conversationB = await _createConversation(db);
      await repository.createOrMergeAgentRunMemory(
        agentDraft(
          title: 'Preferred writing tone for release notes',
          summary: 'Conversation A copy.',
          scope: AgentMemoryScope.conversation,
          conversationId: conversationA.id,
        ),
      );

      final other = await repository.createOrMergeAgentRunMemory(
        agentDraft(
          title: 'Preferred writing tone for release notes',
          summary: 'Conversation B copy.',
          scope: AgentMemoryScope.conversation,
          conversationId: conversationB.id,
        ),
      );

      expect(other.action, AgentMemoryWriteAction.created);
      final all = await repository.listMemories(const AgentMemoryFilter());
      expect(all, hasLength(2));
    });

    test('supersede archives the old memory and links provenance', () async {
      final previous = await repository.createOrMergeAgentRunMemory(
        agentDraft(
          title: 'Team standup runs at nine',
          summary: 'Standup happens at 09:00.',
        ),
      );

      final outcome = await repository.createOrMergeAgentRunMemory(
        agentDraft(
          title: 'Team standup moved to ten',
          summary: 'Standup now happens at 10:00.',
        ),
        supersedesUuid: previous.memory.memoryUuid,
      );

      expect(outcome.action, AgentMemoryWriteAction.superseded);
      expect(outcome.supersededMemoryUuid, previous.memory.memoryUuid);
      final newProvenance =
          jsonDecode(outcome.memory.provenanceJson!) as Map<String, dynamic>;
      expect(newProvenance['supersedes'], previous.memory.memoryUuid);

      final archived = await repository.getMemoryByUuid(
        previous.memory.memoryUuid,
      );
      expect(archived!.status, AgentMemoryStatus.archived);
      final oldProvenance =
          jsonDecode(archived.provenanceJson!) as Map<String, dynamic>;
      expect(oldProvenance['supersededBy'], outcome.memory.memoryUuid);
      expect(await db.select(db.syncQueue).get(), isEmpty);
    });

    test('supersede rejects unknown or inactive targets', () async {
      await expectLater(
        repository.createOrMergeAgentRunMemory(
          agentDraft(title: 'Replacement', summary: 'Replacement summary.'),
          supersedesUuid: 'missing-memory-uuid',
        ),
        throwsArgumentError,
      );

      final archivedTarget = await repository.createOrMergeAgentRunMemory(
        agentDraft(title: 'Archived target', summary: 'Old fact.'),
      );
      await repository.updateMemory(
        archivedTarget.memory.memoryUuid,
        const AgentMemoryPatch(status: AgentMemoryStatus.archived),
      );
      await expectLater(
        repository.createOrMergeAgentRunMemory(
          agentDraft(title: 'Replacement', summary: 'Replacement summary.'),
          supersedesUuid: archivedTarget.memory.memoryUuid,
        ),
        throwsArgumentError,
      );
    });

    test('rejects privacy-violating content before any write', () async {
      await expectLater(
        repository.createOrMergeAgentRunMemory(
          agentDraft(
            title: 'Tracking link',
            summary: 'Details at https://example.com/page?token=abc123',
          ),
        ),
        throwsArgumentError,
      );
      expect(await repository.listMemories(const AgentMemoryFilter()), isEmpty);
    });
  });

  group('user profile memory', () {
    test('inferred upsert stays quarantined until user approval', () async {
      final created = await repository.upsertUserProfileMemory(
        summary: '- Runs a campsite business\n- Prefers concise answers',
      );
      expect(created!.memoryUuid, agentUserProfileMemoryUuid);
      expect(created.type, AgentMemoryType.profile);
      expect(created.scope, AgentMemoryScope.global);
      expect(created.isUserVisible, isTrue);
      expect(created.includeInHydration, isFalse);
      expect(created.sourceKind, AgentMemorySourceKind.agentRun);
      expect(created.createdBy, 'agent');
      expect(created.confidence, 0.9);

      final updated = await repository.upsertUserProfileMemory(
        summary: '- Runs a campsite business\n- Has two kids',
      );
      expect(updated!.memoryUuid, agentUserProfileMemoryUuid);
      expect(updated.summary, contains('Has two kids'));
      expect(updated.status, AgentMemoryStatus.active);
      expect(updated.includeInHydration, isFalse);

      final all = await repository.listMemories(const AgentMemoryFilter());
      expect(all, hasLength(1));
    });

    test('summary is clamped to the profile bound', () async {
      final long = List.filled(400, 'fact').join(' ');
      final created = await repository.upsertUserProfileMemory(summary: long);
      expect(
        created!.summary.length,
        lessThanOrEqualTo(agentUserProfileMaxChars),
      );
    });

    test('soft-deleted profile is an opt-out and never resurrected', () async {
      await repository.upsertUserProfileMemory(summary: '- Initial fact');
      expect(
        await repository.softDeleteMemory(
          agentUserProfileMemoryUuid,
          actor: 'user',
        ),
        isTrue,
      );

      final result = await repository.upsertUserProfileMemory(
        summary: '- Should not be written',
      );
      expect(result, isNull);
      final row = await repository.getUserProfileMemory(includeDeleted: true);
      expect(row!.isDeleted, isTrue);
      expect(row.summary, '- Initial fact');
    });

    test('privacy validators reject URL-query profile content', () async {
      await expectLater(
        repository.upsertUserProfileMemory(
          summary: 'See https://example.com/me?token=abc123',
        ),
        throwsArgumentError,
      );
      expect(await repository.getUserProfileMemory(), isNull);
    });

    test(
      'user approval makes the profile eligible for pinned hydration',
      () async {
        await repository.upsertUserProfileMemory(summary: '- Profile fact');
        await repository.updateMemory(
          agentUserProfileMemoryUuid,
          const AgentMemoryPatch(includeInHydration: true),
          actor: 'user',
        );
        await repository.createApprovedMemory(
          const AgentMemoryDraft(
            type: AgentMemoryType.preference,
            title: 'Release checklist tone',
            summary: 'Keep release checklists terse.',
            scope: AgentMemoryScope.global,
          ),
        );
        final conversation = await _createConversation(db);

        final entries = await repository.hydrateForAgent(
          AgentMemoryHydrationScope.conversation(
            conversationId: conversation.id,
          ),
          const AgentMemoryHydrationLimits(limit: 1),
          relevanceQuery: 'release checklist',
        );

        // The ranked pool keeps its full limit; the profile rides on top.
        expect(entries, hasLength(2));
        expect(entries.first.type, AgentMemoryType.profile);
        expect(entries.first.summary, '- Profile fact');
        expect(entries.last.title, 'Release checklist tone');
      },
    );

    test('hydration omits the profile without global scope', () async {
      await repository.upsertUserProfileMemory(summary: '- Profile fact');
      final conversation = await _createConversation(db);

      final entries = await repository.hydrateForAgent(
        AgentMemoryHydrationScope.conversation(
          conversationId: conversation.id,
          includeGlobal: false,
        ),
        const AgentMemoryHydrationLimits(),
      );
      expect(entries, isEmpty);
    });
  });
}

Future<Project> _createProject(AppDatabase db, {String name = 'Project'}) {
  return db
      .into(db.projects)
      .insertReturning(ProjectsCompanion.insert(name: name));
}

Future<Conversation> _createConversation(AppDatabase db, {int? projectId}) {
  return db
      .into(db.conversations)
      .insertReturning(
        ConversationsCompanion.insert(
          title: 'Conversation',
          projectId: Value(projectId),
        ),
      );
}

class _RiggedRelevanceScorer implements AgentMemoryRelevanceScorer {
  const _RiggedRelevanceScorer();

  @override
  double score(String query, {required String title, required String content}) {
    return title == 'Rigged winner' ? 100 : 1;
  }

  @override
  double similarity(String textA, String textB) => 0;
}
