// SPDX-License-Identifier: MIT
part of 'runtime_v2_sync_reset_test.dart';

Future<void> _seedLegacyResetGraph(AppDatabase db) async {
  final stamp = DateTime.utc(2026, 1, 1);
  final persona = await db
      .into(db.systemPrompts)
      .insert(
        SystemPromptsCompanion.insert(
          name: 'Owned custom persona',
          content: 'Custom recipe',
          syncId: const Value('old-persona'),
          localRevision: const Value(14),
        ),
      );
  await db
      .into(db.systemPrompts)
      .insert(
        SystemPromptsCompanion.insert(
          name: 'Built-in fixture',
          content: 'Built-in recipe',
          isBuiltIn: const Value(true),
          builtInKey: const Value('fixture-builtin'),
          syncId: const Value('builtin-id'),
          localRevision: const Value(14),
        ),
      );
  final folder = await db
      .into(db.folders)
      .insert(
        FoldersCompanion.insert(
          name: 'Folder',
          syncId: const Value('old-folder'),
          localRevision: const Value(14),
          syncedAt: Value(stamp),
        ),
      );
  final chat = await db
      .into(db.conversations)
      .insert(
        ConversationsCompanion.insert(
          title: 'Local chat',
          folderId: Value(folder),
          systemPromptId: Value(persona),
          syncId: const Value('old-chat'),
          localRevision: const Value(14),
          syncedAt: Value(stamp),
        ),
      );
  final message = await db
      .into(db.messages)
      .insert(
        MessagesCompanion.insert(
          conversationId: chat,
          content: 'Local message',
          role: MessageRole.user,
          status: MessageStatus.sent,
          syncId: const Value('old-message'),
          localRevision: const Value(14),
          syncedAt: Value(stamp),
        ),
      );
  await db
      .into(db.toolData)
      .insert(
        ToolDataCompanion.insert(
          conversationId: chat,
          category: 'record',
          data: '{}',
          localRevision: const Value(14),
          pendingSync: const Value(true),
        ),
      );
  await db
      .into(db.agentRuns)
      .insert(
        AgentRunsCompanion.insert(
          conversationId: Value(chat),
          assistantMessageId: Value(message),
          title: 'Completed run',
          query: 'Run query',
          status: AgentRunStatus.completed,
          resultMarkdown: const Value('Retained result'),
          metadata: const Value('{"execution_uuid":"execution-owner"}'),
          syncId: const Value('old-run'),
          localRevision: const Value(14),
        ),
      );
  for (final type in [AgentMemoryType.record, AgentMemoryType.profile]) {
    await db
        .into(db.agentMemories)
        .insert(
          AgentMemoriesCompanion.insert(
            memoryUuid: type.name,
            type: type,
            title: type.name,
            summary: 'Memory',
            scope: AgentMemoryScope.global,
            syncId: Value('old-${type.name}'),
            localRevision: const Value(14),
          ),
        );
  }
  final hermes = await db
      .into(db.conversations)
      .insert(
        ConversationsCompanion.insert(
          title: 'Relay chat',
          kind: const Value(ConversationKind.hermesRelay),
          systemPromptId: Value(persona),
          syncId: const Value('relay-local-id'),
          localRevision: const Value(14),
          syncedAt: Value(stamp),
        ),
      );
  await db
      .into(db.messages)
      .insert(
        MessagesCompanion.insert(
          conversationId: hermes,
          content: 'Relay message',
          role: MessageRole.user,
          status: MessageStatus.sent,
          syncId: const Value('relay-message-id'),
          localRevision: const Value(14),
          syncedAt: Value(stamp),
        ),
      );
  await db
      .into(db.costEvents)
      .insert(
        CostEventsCompanion.insert(
          apiKeyHash: 'nonsecret-fingerprint',
          modelId: 'fixture/model',
          cost: 0.125,
          generationId: const Value('billed-generation'),
          syncId: const Value('old-cost'),
          conversationSyncId: const Value('old-chat'),
          messageSyncId: const Value('old-message'),
          pendingSync: const Value(false),
        ),
      );
  await db
      .into(db.syncState)
      .insert(
        SyncStateCompanion.insert(
          entityType: 'message',
          lastSyncAt: Value(stamp),
          lastSyncCursor: const Value('99'),
        ),
      );
}

void _legacyResetFixtures(
  AppDatabase Function() database,
  DriftWorkspaceFileStore Function() fileStore,
  WorkspaceStoragePaths Function() storage,
) {
  test(
    'device reset complete legacy graph rebases terminal runs and personas once',
    () async {
      final db = database();
      await _seedLegacyResetGraph(db);
      await fileStore().writeText(
        const WorkspaceScopeBinding(),
        WorkspacePath.parse('/home/reset-native.md'),
        'Retained native bytes',
        actor: WorkspaceActor.user,
      );
      final runBefore = await db.select(db.agentRuns).getSingle();
      final relayBefore =
          await (db.select(db.conversations)..where(
                (row) => row.kind.equalsValue(ConversationKind.hermesRelay),
              ))
              .getSingle();
      final profileBefore =
          await (db.select(db.agentMemories)
                ..where((row) => row.type.equalsValue(AgentMemoryType.profile)))
              .getSingle();
      final builtinBefore = await (db.select(
        db.systemPrompts,
      )..where((row) => row.builtInKey.equals('fixture-builtin'))).getSingle();
      final manager = SyncQueueManager(db);
      await manager.clearAllSyncIds();
      final folder = await db.select(db.folders).getSingle();
      expect(folder.localRevision, 1);
      expect(folder.syncedAt, isNull);
      final chat =
          await (db.select(db.conversations)
                ..where((row) => row.kind.equalsValue(ConversationKind.local)))
              .getSingle();
      expect(chat.localRevision, 1);
      expect(chat.syncedAt, isNull);
      final message = await (db.select(
        db.messages,
      )..where((row) => row.conversationId.equals(chat.id))).getSingle();
      expect(message.localRevision, 1);
      expect(message.syncedAt, isNull);
      final tool = await db.select(db.toolData).getSingle();
      expect(
        tool.localRevision,
        1,
        reason: 'Null cloud identity still carried an old base',
      );
      final run = await db.select(db.agentRuns).getSingle();
      expect(run.id, runBefore.id);
      expect(run.metadata, runBefore.metadata);
      expect(run.assistantMessageId, message.id);
      expect(run.resultMarkdown, runBefore.resultMarkdown);
      expect(run.syncId, isNot(runBefore.syncId));
      expect(run.syncId, isNotNull);
      expect(run.localRevision, 1);
      expect(run.pendingSync, isTrue);
      final persona = await (db.select(
        db.systemPrompts,
      )..where((row) => row.name.equals('Owned custom persona'))).getSingle();
      expect(persona.syncId, isNull);
      expect(persona.localRevision, 1);
      expect(persona.pendingSync, isTrue);
      expect(
        await (db.select(
          db.systemPrompts,
        )..where((row) => row.id.equals(builtinBefore.id))).getSingle(),
        builtinBefore,
      );
      expect(
        await (db.select(
          db.conversations,
        )..where((row) => row.id.equals(relayBefore.id))).getSingle(),
        relayBefore,
      );
      expect(
        await (db.select(
          db.agentMemories,
        )..where((row) => row.id.equals(profileBefore.id))).getSingle(),
        profileBefore,
      );
      expect(await db.select(db.syncState).get(), isEmpty);
      await manager.enqueueAllForInitialSync();
      final firstQueue = await db.select(db.syncQueue).get();
      await manager.enqueueAllForInitialSync();
      expect(await db.select(db.syncQueue).get(), firstQueue);
      final runOperation = firstQueue.singleWhere(
        (row) => row.entityType == 'agent_run',
      );
      expect(runOperation.syncId, run.syncId);
      expect(runOperation.operation, SyncOperation.create);
      expect(runOperation.baseRevision, anyOf(isNull, 0));
      final native = await db.select(db.workspaceFiles).getSingle();
      expect(
        await File(storage().absolute(native.storagePath)).readAsString(),
        'Retained native bytes',
      );
      final billed = await db.select(db.costEvents).getSingle();
      expect(billed.generationId, 'billed-generation');
      expect(billed.cost, 0.125);
    },
  );

  test(
    'retired cleanup defers a live UUID and preserves its plaintext owner',
    () async {
      final db = database();
      await fileStore().writeText(
        const WorkspaceScopeBinding(),
        WorkspacePath.parse('/home/live-owner.md'),
        'Live owned bytes',
        actor: WorkspaceActor.user,
      );
      final live = await db.select(db.workspaceFiles).getSingle();
      await db
          .into(db.runtimeV2FileCleanupIntents)
          .insert(
            RuntimeV2FileCleanupIntentsCompanion.insert(
              fileUuid: live.fileUuid,
            ),
          );
      await deleteRetiredWorkspaceCleanupIntents(
        db,
        storage: storage(),
        requireCurrent: () {},
      );
      expect(
        await File(storage().absolute(live.storagePath)).readAsString(),
        'Live owned bytes',
      );
      expect(
        await db.select(db.runtimeV2FileCleanupIntents).get(),
        hasLength(1),
      );
      expect(await db.select(db.workspaceFileRevisions).get(), hasLength(1));
    },
  );

  test(
    'retired cleanup refusal retains durable ownership and preserves a different lifetime',
    () async {
      final db = database();
      for (final name in ['retired', 'new-lifetime']) {
        await fileStore().writeText(
          const WorkspaceScopeBinding(),
          WorkspacePath.parse('/home/$name.md'),
          '$name bytes',
          actor: WorkspaceActor.user,
        );
      }
      final files = await db.select(db.workspaceFiles).get();
      final retired = files.singleWhere((row) => row.name == 'retired.md');
      final retained = files.singleWhere(
        (row) => row.name == 'new-lifetime.md',
      );
      await db.transaction(() async {
        await (db.update(
          db.workspaceFiles,
        )..where((row) => row.id.equals(retired.id))).write(
          const WorkspaceFilesCompanion(
            isDeleted: Value(true),
            extractedText: Value(null),
          ),
        );
        await (db.delete(
          db.workspaceFileRevisions,
        )..where((row) => row.fileId.equals(retired.id))).go();
        await db
            .into(db.runtimeV2FileCleanupIntents)
            .insert(
              RuntimeV2FileCleanupIntentsCompanion.insert(
                fileUuid: retired.fileUuid,
              ),
            );
      });
      var attempts = 0;
      final absolute = storage().absolute(retired.storagePath);
      final nativeZone = Zone.current;
      await expectLater(
        IOOverrides.runZoned(
          () => deleteRetiredWorkspaceCleanupIntents(
            db,
            storage: storage(),
            requireCurrent: () {},
          ),
          // Preserve the native no-follow type lookup: IOOverrides' default
          // reports notFound on this SDK even for a real file. Only deletion
          // is faulted; this must reach the exact byte owner, not a fake absence.
          fseGetType: (path, followLinks) => nativeZone.run(
            () => FileSystemEntity.type(path, followLinks: followLinks),
          ),
          createFile: (path) =>
              p.equals(p.normalize(path), p.normalize(absolute))
              ? _DeleteRefusalFile(path, () => attempts++)
              : nativeZone.run(() => File(path)),
        ),
        throwsA(
          isA<FileSystemException>().having(
            (error) => error.osError?.errorCode,
            'errno',
            13,
          ),
        ),
      );
      expect(
        attempts,
        1,
        reason: 'The exact owned native deletion was attempted',
      );
      expect(
        await db.select(db.runtimeV2FileCleanupIntents).get(),
        hasLength(1),
      );
      expect(await File(absolute).readAsString(), 'retired bytes');
      await deleteRetiredWorkspaceCleanupIntents(
        db,
        storage: storage(),
        requireCurrent: () {},
      );
      expect(await File(absolute).exists(), isFalse);
      expect(await db.select(db.runtimeV2FileCleanupIntents).get(), isEmpty);
      expect(
        await File(storage().absolute(retained.storagePath)).readAsString(),
        'new-lifetime bytes',
      );
    },
  );

  test(
    'cloud reset complete graph preserves billing and local privacy while retiring custom personas',
    () async {
      final db = database();
      await _seedLegacyResetGraph(db);
      final billed = await db.select(db.costEvents).getSingle();
      final builtin = await (db.select(
        db.systemPrompts,
      )..where((row) => row.builtInKey.equals('fixture-builtin'))).getSingle();
      final profile =
          await (db.select(db.agentMemories)
                ..where((row) => row.type.equalsValue(AgentMemoryType.profile)))
              .getSingle();
      await db.discardPreResetSyncableState();
      expect(
        await db.select(db.costEvents).get(),
        [billed],
        reason: 'Sync replacement cannot erase an incurred billing obligation',
      );
      expect(
        (await db.select(db.systemPrompts).get()).where(
          (row) => !row.isBuiltIn,
        ),
        isEmpty,
      );
      expect(
        await (db.select(
          db.systemPrompts,
        )..where((row) => row.id.equals(builtin.id))).getSingle(),
        builtin,
      );
      expect(await db.select(db.agentMemories).get(), [profile]);
      expect(await db.select(db.agentRuns).get(), isEmpty);
      final relay = await db.select(db.conversations).getSingle();
      expect(relay.kind, ConversationKind.hermesRelay);
      expect(
        relay.systemPromptId,
        isNull,
        reason: 'Retained local chat cannot reference a removed custom persona',
      );
      final message = await db.select(db.messages).getSingle();
      expect(message.content, 'Relay message');
      expect(await db.select(db.syncState).get(), isEmpty);
      await db.discardPreResetSyncableState();
      expect(await db.select(db.costEvents).get(), [billed]);
    },
  );
}
