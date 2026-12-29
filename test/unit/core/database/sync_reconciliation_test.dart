// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' hide isNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/cascade_delete.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_prompt.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';

import '../../../helpers/test_database.dart';

void main() {
  late AppDatabase db;

  setUp(() {
    db = createTestDatabase();
  });

  tearDown(() => db.close());

  test(
    'cloud-wins discard is FK-safe, complete, and preserves local-only state',
    () async {
      final projectId = await db
          .into(db.projects)
          .insert(ProjectsCompanion.insert(name: 'Local project'));
      final projectFileId = await db
          .into(db.projectFiles)
          .insert(
            ProjectFilesCompanion.insert(
              projectId: projectId,
              fileName: 'local.txt',
              filePath: '/local.txt',
              kind: ProjectFileKind.document,
              fileSize: 5,
            ),
          );
      final folderId = await db
          .into(db.folders)
          .insert(FoldersCompanion.insert(name: 'Synced folder'));
      final conversationId = await db
          .into(db.conversations)
          .insert(
            ConversationsCompanion.insert(
              title: 'Synced conversation',
              folderId: Value(folderId),
            ),
          );
      final messageId = await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: conversationId,
              content: 'Synced message',
              role: MessageRole.user,
              status: MessageStatus.sent,
            ),
          );
      await db
          .into(db.attachments)
          .insert(
            AttachmentsCompanion.insert(
              messageId: messageId,
              filePath: '/attachment',
              fileName: 'attachment.txt',
              type: AttachmentType.document,
              fileSize: 3,
            ),
          );
      await db
          .into(db.citations)
          .insert(
            CitationsCompanion.insert(
              messageId: messageId,
              url: 'https://example.test',
            ),
          );
      await db
          .into(db.searchImages)
          .insert(
            SearchImagesCompanion.insert(
              messageId: messageId,
              url: 'https://example.test/image',
            ),
          );
      await db
          .into(db.toolData)
          .insert(
            ToolDataCompanion.insert(
              conversationId: conversationId,
              category: 'record',
              data: '{}',
            ),
          );
      await db
          .into(db.costEvents)
          .insert(
            CostEventsCompanion.insert(
              apiKeyHash: 'hash',
              modelId: 'model',
              cost: 0.01,
              generationId: const Value('incurred-generation'),
            ),
          );
      final runId = await db
          .into(db.agentRuns)
          .insert(
            AgentRunsCompanion.insert(
              conversationId: Value(conversationId),
              assistantMessageId: Value(messageId),
              title: 'Synced run',
              query: 'query',
              status: AgentRunStatus.completed,
            ),
          );
      await db
          .into(db.agentRunSteps)
          .insert(
            AgentRunStepsCompanion.insert(
              runId: runId,
              stepIndex: 0,
              title: 'Step',
              status: AgentRunStepStatus.completed,
            ),
          );
      final workspaceFileId = await db
          .into(db.agentWorkspaceFiles)
          .insert(
            AgentWorkspaceFilesCompanion.insert(
              runId: runId,
              filePath: '/workspace',
              fileName: 'workspace.txt',
              kind: AgentWorkspaceFileKind.document,
              fileSize: 4,
            ),
          );
      await db
          .into(db.agentArtifactRevisions)
          .insert(
            AgentArtifactRevisionsCompanion.insert(
              workspaceFileId: workspaceFileId,
              runId: runId,
              revisionNumber: 1,
              filePath: '/artifact',
              fileSize: 4,
            ),
          );
      await db
          .into(db.agentRunSources)
          .insert(
            AgentRunSourcesCompanion.insert(
              runId: runId,
              sourceKind: AgentRunSourceKind.web,
            ),
          );
      await db
          .into(db.projectFileRevisions)
          .insert(
            ProjectFileRevisionsCompanion.insert(
              projectFileId: projectFileId,
              revisionNumber: 1,
              filePath: '/local.txt',
              fileSize: 5,
              agentRunId: Value(runId),
            ),
          );
      await db
          .into(db.agentMemories)
          .insert(
            AgentMemoriesCompanion.insert(
              memoryUuid: 'syncable-memory',
              type: AgentMemoryType.task,
              title: 'Syncable',
              summary: 'Syncable memory',
              scope: AgentMemoryScope.global,
            ),
          );
      await db
          .into(db.agentMemories)
          .insert(
            AgentMemoriesCompanion.insert(
              memoryUuid: 'device-profile',
              type: AgentMemoryType.profile,
              title: 'Device profile',
              summary: 'Local-only memory',
              scope: AgentMemoryScope.global,
              sourceAgentRunId: Value(runId),
            ),
          );
      await db
          .into(db.syncQueue)
          .insert(
            SyncQueueCompanion.insert(
              entityType: 'conversation',
              entityId: conversationId,
              operation: SyncOperation.update,
              baseRevision: const Value(4),
            ),
          );
      await db
          .into(db.syncQueue)
          .insert(
            SyncQueueCompanion.insert(
              entityType: 'future_entity',
              entityId: 9,
              operation: SyncOperation.delete,
            ),
          );
      await db
          .into(db.syncState)
          .insert(SyncStateCompanion.insert(entityType: 'conversation'));

      final billingBefore = await db.select(db.costEvents).get();
      final counts = await db.readSyncReconciliationQueueCounts();
      expect(counts.total, 2);
      expect(counts.countFor('conversation'), 1);
      expect(counts.otherCount, 1);

      await db.discardPreResetSyncableState();

      expect(await db.select(db.syncQueue).get(), isEmpty);
      expect(await db.select(db.syncState).get(), isEmpty);
      expect(await db.select(db.folders).get(), isEmpty);
      expect(await db.select(db.conversations).get(), isEmpty);
      expect(await db.select(db.messages).get(), isEmpty);
      expect(await db.select(db.attachments).get(), isEmpty);
      expect(await db.select(db.citations).get(), isEmpty);
      expect(await db.select(db.searchImages).get(), isEmpty);
      expect(await db.select(db.toolData).get(), isEmpty);
      expect(
        await db.select(db.costEvents).get(),
        billingBefore,
        reason: 'Cloud workspace replacement preserves incurred billing facts',
      );
      expect(await db.select(db.agentRuns).get(), isEmpty);
      expect(await db.select(db.agentRunSteps).get(), isEmpty);
      expect(await db.select(db.agentWorkspaceFiles).get(), isEmpty);
      expect(await db.select(db.agentArtifactRevisions).get(), isEmpty);
      expect(await db.select(db.agentRunSources).get(), isEmpty);
      expect(await db.select(db.projects).get(), hasLength(1));
      expect(await db.select(db.projectFiles).get(), hasLength(1));
      expect(
        (await db.select(db.projectFileRevisions).get()).single.agentRunId,
        isNull,
      );
      final retainedMemories = await db.select(db.agentMemories).get();
      expect(retainedMemories, hasLength(1));
      expect(retainedMemories.single.type, AgentMemoryType.profile);
      expect(retainedMemories.single.sourceAgentRunId, isNull);
    },
  );

  test(
    'cloud-wins discard rolls back every table when one delete fails',
    () async {
      await db
          .into(db.folders)
          .insert(FoldersCompanion.insert(name: 'Retained on rollback'));
      await db
          .into(db.syncQueue)
          .insert(
            SyncQueueCompanion.insert(
              entityType: 'folder',
              entityId: 1,
              operation: SyncOperation.create,
            ),
          );
      await db
          .into(db.syncState)
          .insert(SyncStateCompanion.insert(entityType: 'folder'));
      await db.customStatement('''
      CREATE TRIGGER fail_reconciliation
      BEFORE DELETE ON folders
      BEGIN
        SELECT RAISE(ABORT, 'injected reconciliation failure');
      END
    ''');

      await expectLater(db.discardPreResetSyncableState(), throwsA(anything));

      expect(await db.select(db.folders).get(), hasLength(1));
      expect(await db.select(db.syncQueue).get(), hasLength(1));
      expect(await db.select(db.syncState).get(), hasLength(1));
    },
  );

  test(
    'cloud-wins discard keeps Hermes state and clears a deleted folder link',
    () async {
      final folderId = await db
          .into(db.folders)
          .insert(FoldersCompanion.insert(name: 'Cloud folder'));
      final hermes = DriftHermesMessengerRepository(
        db,
        clientMessageIdGenerator: () => 'client-preserved',
      );
      final binding = await hermes.bindChannel(
        gatewayId: 'gateway-preserved',
        localDeviceId: 'device-preserved',
        channelId: 'channel-preserved',
        displayName: 'Hermes preserved',
      );
      final gateway = await db.select(db.hermesGatewayAccounts).getSingle();
      await db
          .into(db.hermesHistoryGaps)
          .insert(
            HermesHistoryGapsCompanion.insert(
              gatewayAccountId: gateway.id,
              recipientId: '11111111-1111-4111-8111-111111111111',
              deviceGeneration: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
              fromExclusive: 1,
              throughCursor: 2,
            ),
          );
      final channel = await db.select(db.hermesChannelBindings).getSingle();
      await db
          .into(db.hermesMessageTombstones)
          .insert(
            HermesMessageTombstonesCompanion.insert(
              channelBindingId: channel.id,
              relayMessageId: const Value('relay-deleted-before-reset'),
            ),
          );
      await (db.update(db.conversations)
            ..where((table) => table.id.equals(binding.conversationId)))
          .write(ConversationsCompanion(folderId: Value(folderId)));
      final queued = await hermes.queueText(
        conversationId: binding.conversationId,
        text: 'retry after reset',
      );
      await db
          .into(db.toolData)
          .insert(
            ToolDataCompanion.insert(
              conversationId: binding.conversationId,
              category: 'poisoned-agent-state',
              data: '{}',
            ),
          );
      await db
          .into(db.attachments)
          .insert(
            AttachmentsCompanion.insert(
              messageId: queued.localMessageId,
              filePath: '/unsupported-hermes-attachment',
              fileName: 'unsupported.txt',
              type: AttachmentType.document,
              fileSize: 1,
            ),
          );
      await hermes.applyRemoteEventBatch(
        gatewayId: 'gateway-preserved',
        nextCursor: 8,
        events: [
          HermesRemoteEvent(
            kind: HermesRemoteEventKind.message,
            channelId: 'channel-preserved',
            eventId: 'event-preserved',
            relayMessageId: 'relay-message-preserved',
            sequence: 7,
            direction: HermesMessageDirection.inbound,
            text: 'remote preserved',
            createdAt: DateTime.utc(2026, 9, 1),
            metadata: const HermesRichEventMetadata(
              version: 2,
              textFormat: HermesTextFormat.markdown,
              reactions: HermesMetadataField<List<HermesReaction>>.present([
                HermesReaction(actor: HermesReactionActor.hermes, emoji: '✅'),
              ]),
            ),
          ),
          HermesRemoteEvent(
            kind: HermesRemoteEventKind.message,
            channelId: 'channel-preserved',
            eventId: 'prompt-event-preserved',
            relayMessageId: 'prompt-message-preserved',
            sequence: 8,
            direction: HermesMessageDirection.inbound,
            text: 'Allow this action?',
            createdAt: DateTime.utc(2026, 9, 1, 0, 0, 1),
            prompt: HermesPrompt(
              body: 'Allow this action?',
              promptId: 'abcdef.12345678',
              kind: HermesPromptKind.approval,
              options: const [
                HermesPromptOption(
                  id: 'once',
                  label: 'Allow Once',
                  style: HermesPromptOptionStyle.primary,
                ),
                HermesPromptOption(
                  id: 'deny',
                  label: 'Deny',
                  style: HermesPromptOptionStyle.danger,
                ),
              ],
              state: HermesPromptState.open,
              ownerEvidence: HermesPromptOwnerEvidence.matching,
              selectedOptionId: null,
            ),
          ),
        ],
      );
      await hermes.advanceAcknowledgedCursor(
        gatewayId: 'gateway-preserved',
        cursor: 5,
      );
      final localConversationId = await db
          .into(db.conversations)
          .insert(ConversationsCompanion.insert(title: 'Cloud owned'));
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: localConversationId,
              content: 'replace me',
              role: MessageRole.user,
              status: MessageStatus.sent,
            ),
          );

      await db.discardPreResetSyncableState();

      expect(await db.select(db.folders).get(), isEmpty);
      expect(
        await (db.select(db.conversations)
              ..where((table) => table.id.equals(localConversationId)))
            .getSingleOrNull(),
        isNull,
      );
      final retainedConversation = await (db.select(
        db.conversations,
      )..where((table) => table.id.equals(binding.conversationId))).getSingle();
      expect(retainedConversation.kind, ConversationKind.hermesRelay);
      expect(retainedConversation.folderId, isNull);
      final snapshot = await hermes.loadGatewayDeliverySnapshot(
        'gateway-preserved',
      );
      expect(snapshot!.pendingItems.single.clientMessageId, 'client-preserved');
      expect(snapshot.pendingItems.single.text, 'retry after reset');
      expect(snapshot.receiveCursor, 8);
      expect(snapshot.acknowledgedCursor, 5);
      expect(await db.select(db.hermesGatewayAccounts).get(), hasLength(1));
      expect(await db.select(db.hermesChannelBindings).get(), hasLength(1));
      expect(
        (await db.select(db.hermesChannelBindings).get())
            .single
            .lastAppliedSequence,
        8,
      );
      expect(await db.select(db.hermesMessageBindings).get(), hasLength(3));
      expect(await db.select(db.hermesMessageRichStates).get(), hasLength(1));
      final prompt = await db.select(db.hermesMessagePromptStates).getSingle();
      expect(prompt.promptId, 'abcdef.12345678');
      expect(prompt.restoreQuarantined, isFalse);
      expect(await db.select(db.hermesOutboxItems).get(), hasLength(1));
      expect(await db.select(db.hermesHistoryGaps).get(), hasLength(1));
      // A cloud reset keeps device-local delete tombstones with their channel.
      expect(
        (await db.select(db.hermesMessageTombstones).getSingle())
            .relayMessageId,
        'relay-deleted-before-reset',
      );
      expect(await db.select(db.toolData).get(), isEmpty);
      expect(await db.select(db.attachments).get(), isEmpty);
    },
  );
}
