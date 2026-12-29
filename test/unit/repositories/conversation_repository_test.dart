// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/domain/repositories/conversation_repository.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../helpers/test_database.dart';
import '../../helpers/test_data_builders.dart';

class _AttachmentPaths extends PathProviderPlatform {
  _AttachmentPaths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
}

void main() {
  late AppDatabase db;
  late ConversationRepository repo;

  setUp(() {
    db = createTestDatabase();
    // No sync dependencies for unit tests
    repo = ConversationRepositoryImpl(db);
  });

  tearDown(() async {
    await db.close();
  });

  test('conversation soft deletion clears message UI drafts', () async {
    final queue = SyncQueueManager(db);
    final conv = await insertTestConversation(
      db,
      syncId: 'synced-conversation',
    );
    final msg = await insertTestMessage(db, conversationId: conv.id);
    await (db.update(db.messages)..where((t) => t.id.equals(msg.id))).write(
      const MessagesCompanion(uiBlockState: Value('PRIVATE-DRAFT')),
    );
    await ConversationRepositoryImpl(db, queue).deleteConversation(conv.id);
    final row = await (db.select(
      db.messages,
    )..where((t) => t.id.equals(msg.id))).getSingle();
    expect(row.isDeleted, isTrue);
    expect(row.uiBlockState, isNull);
  });

  group('ConversationRepository', () {
    group('create and read', () {
      test('createConversation returns conversation with id', () async {
        final conv = await repo.createConversation(
          title: 'Test Chat',
          modelId: 'openai/gpt-4o',
          providerId: 'openrouter',
        );

        expect(conv.id, greaterThan(0));
        expect(conv.title, 'Test Chat');
        expect(conv.modelId, 'openai/gpt-4o');
        expect(conv.providerId, 'openrouter');
        expect(conv.isBookmarked, isFalse);
        expect(conv.isAgentic, isFalse);
        expect(conv.isDeleted, isFalse);
      });

      test('createConversation can mark a conversation as agentic', () async {
        final conv = await repo.createConversation(
          title: 'Agent Task',
          isAgentic: true,
        );

        final found = await repo.getConversation(conv.id);
        expect(found!.isAgentic, isTrue);
      });

      test('getConversation returns created conversation', () async {
        final created = await repo.createConversation(title: 'Findable Chat');

        final found = await repo.getConversation(created.id);
        expect(found, isNotNull);
        expect(found!.title, 'Findable Chat');
      });

      test('getConversation returns null for missing id', () async {
        final found = await repo.getConversation(99999);
        expect(found, isNull);
      });
    });

    group('update', () {
      test(
        'moving a chat into and out of a project marks it for sync',
        () async {
          final chat = await repo.createConversation(title: 'Move me');
          final project = await db
              .into(db.projects)
              .insertReturning(ProjectsCompanion.insert(name: 'Project'));
          await repo.updateProject(chat.id, project.id);
          final moved = (await repo.getConversation(chat.id))!;
          expect(moved.projectId, project.id);
          expect(moved.pendingSync, isTrue);
          expect(moved.localRevision, chat.localRevision + 1);

          await repo.updateProject(chat.id, null);
          final removed = (await repo.getConversation(chat.id))!;
          expect(removed.projectId, isNull);
          expect(removed.pendingSync, isTrue);
          expect(removed.localRevision, moved.localRevision + 1);
        },
      );
      test('moving a chat queues a sync when a queue is attached', () async {
        final withSync = ConversationRepositoryImpl(db, SyncQueueManager(db));
        final chat = await withSync.createConversation(title: 'Move me');
        await withSync.updateProject(chat.id, null);
        final queued = await db.select(db.syncQueue).get();
        expect(
          queued.where((item) => item.entityType == 'conversation'),
          hasLength(1),
        );
      });
      test('updateTitle changes the title', () async {
        final conv = await repo.createConversation(title: 'Original');

        await repo.updateTitle(conv.id, 'Updated');

        final found = await repo.getConversation(conv.id);
        expect(found!.title, 'Updated');
      });

      test('updateTitleAndEmoji changes both fields', () async {
        final conv = await repo.createConversation(title: 'Old Title');

        await repo.updateTitleAndEmoji(conv.id, 'New Title', '\u{1F600}');

        final found = await repo.getConversation(conv.id);
        expect(found!.title, 'New Title');
        expect(found.emoji, '\u{1F600}');
      });

      test('toggleBookmark flips bookmark state', () async {
        final conv = await repo.createConversation(title: 'Bookmarkable');
        expect(conv.isBookmarked, isFalse);

        await repo.toggleBookmark(conv.id);
        var found = await repo.getConversation(conv.id);
        expect(found!.isBookmarked, isTrue);

        await repo.toggleBookmark(conv.id);
        found = await repo.getConversation(conv.id);
        expect(found!.isBookmarked, isFalse);
      });

      test('updateAgenticMode persists the agentic flag', () async {
        final conv = await repo.createConversation(title: 'Plain');

        await repo.updateAgenticMode(conv.id, true);
        var found = await repo.getConversation(conv.id);
        expect(found!.isAgentic, isTrue);
        expect(found.localRevision, conv.localRevision + 1);
        expect(found.pendingSync, isTrue);

        await repo.updateAgenticMode(conv.id, false);
        found = await repo.getConversation(conv.id);
        expect(found!.isAgentic, isFalse);
      });
      test(
        'rejects a stale full-row update instead of losing an edit',
        () async {
          final created = await repo.createConversation(title: 'Original');
          final firstWriter = await repo.getConversation(created.id);
          final staleWriter = await repo.getConversation(created.id);

          await repo.updateConversation(firstWriter!.copyWith(title: 'First'));
          await expectLater(
            repo.updateConversation(staleWriter!.copyWith(isBookmarked: true)),
            throwsA(isA<StateError>()),
          );

          final stored = await repo.getConversation(created.id);
          expect(stored!.title, 'First');
          expect(stored.isBookmarked, isFalse);
        },
      );

      test('generic mutations cannot change a Hermes conversation', () async {
        final hermes = DriftHermesMessengerRepository(db);
        final binding = await hermes.bindChannel(
          gatewayId: 'generic-firewall-gateway',
          localDeviceId: 'generic-firewall-device',
          channelId: 'generic-firewall-channel',
          displayName: 'Hermes original',
        );
        final folder = await insertTestFolder(db, name: 'Forbidden folder');
        final project = await db
            .into(db.projects)
            .insertReturning(ProjectsCompanion.insert(name: 'Forbidden'));
        final prompt = await db
            .into(db.systemPrompts)
            .insertReturning(
              SystemPromptsCompanion.insert(
                name: 'Forbidden',
                content: 'Forbidden prompt',
              ),
            );
        // Binding a channel lets the on-device classifier pick its icon; that
        // Hermes-owned write lands before the generic mutations are tried.
        await hermes.settleIconAssignments();
        final original = (await repo.getConversation(binding.conversationId))!;

        await repo.updateConversation(
          original.copyWith(title: 'Full update', isBookmarked: true),
        );
        await repo.updateTitle(original.id, 'Title update');
        await repo.updateTitleAndEmoji(original.id, 'AI title', '🤖');
        await repo.toggleBookmark(original.id);
        await repo.updateLastModel(original.id, 'model', 'provider');
        await repo.updateSystemPrompt(original.id, prompt.id);
        await repo.updateAgentSettings(original.id, '{"enabled":true}');
        await repo.updateAgenticMode(original.id, true);
        await repo.updateFolder(original.id, folder.id);
        await repo.updateProject(original.id, project.id);
        await repo.markAsRead(original.id);
        await repo.deleteConversation(original.id);

        final after = await repo.getConversation(original.id);
        expect(after, isNotNull);
        expect(after!.title, 'Hermes original');
        expect(after.emoji, original.emoji);
        expect(after.emoji, isNot('🤖'));
        expect(after.isBookmarked, isFalse);
        expect(after.modelId, isNull);
        expect(after.providerId, isNull);
        expect(after.systemPromptId, isNull);
        expect(after.agentSettings, isNull);
        expect(after.isAgentic, isFalse);
        expect(after.folderId, isNull);
        expect(after.projectId, isNull);
        expect(after.lastReadAt, isNull);
        expect(after.isDeleted, isFalse);
        expect(after.localRevision, original.localRevision);
        expect(after.pendingSync, isFalse);
        expect(await db.select(db.syncQueue).get(), isEmpty);
      });
    });

    group('delete', () {
      test('hardWipeAllLocalData removes legacy orphan rows too', () async {
        // Upgraded databases can contain messages whose parent conversation
        // is already gone (pre-cascade-fix deletions). A wipe that walks
        // existing conversations never selects them, so private content
        // would survive "wipe all". Create the orphan with FK enforcement
        // off, exactly how legacy versions left it behind.
        final conv = await repo.createConversation(title: 'Doomed parent');
        final message = await db
            .into(db.messages)
            .insertReturning(
              MessagesCompanion.insert(
                conversationId: conv.id,
                content: 'orphaned private content',
                role: MessageRole.user,
                status: MessageStatus.sent,
              ),
            );
        await db
            .into(db.citations)
            .insert(
              CitationsCompanion.insert(
                messageId: message.id,
                url: 'https://example.com',
              ),
            );
        await db.customStatement('PRAGMA foreign_keys = OFF');
        await db.customStatement(
          'DELETE FROM conversations WHERE id = ${conv.id}',
        );
        await db.customStatement('PRAGMA foreign_keys = ON');
        expect(await db.select(db.messages).get(), isNotEmpty);

        await repo.hardWipeAllLocalData();

        expect(await db.select(db.messages).get(), isEmpty);
        expect(await db.select(db.citations).get(), isEmpty);
        expect(await db.select(db.conversations).get(), isEmpty);
        expect(await db.select(db.toolData).get(), isEmpty);
      });

      test(
        'hardWipeAllLocalData preserves local-only project vaults',
        () async {
          // "Cloud Wins" wipes local data so the cloud copy can replace it, but
          // projects have no server sync table — wiping them destroys data no
          // sync can bring back.
          final project = await db
              .into(db.projects)
              .insertReturning(ProjectsCompanion.insert(name: 'Local vault'));
          final fileId = await db
              .into(db.projectFiles)
              .insert(
                ProjectFilesCompanion.insert(
                  projectId: project.id,
                  fileName: 'notes.md',
                  filePath: '/vault/notes.md',
                  kind: ProjectFileKind.document,
                  fileSize: 12,
                ),
              );
          await db
              .into(db.projectFileRevisions)
              .insert(
                ProjectFileRevisionsCompanion.insert(
                  projectFileId: fileId,
                  revisionNumber: 1,
                  filePath: '/vault/notes.md',
                  fileSize: 12,
                ),
              );
          await repo.createConversation(title: 'Chat to wipe');

          await repo.hardWipeAllLocalData();

          expect(await db.select(db.conversations).get(), isEmpty);
          expect(await db.select(db.projects).get(), hasLength(1));
          expect(await db.select(db.projectFiles).get(), hasLength(1));
          expect(await db.select(db.projectFileRevisions).get(), hasLength(1));
        },
      );

      test('cloud replacement preserves Hermes delivery state', () async {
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
                fromExclusive: 2,
                throughCursor: 4,
              ),
            );
        final queued = await hermes.queueText(
          conversationId: binding.conversationId,
          text: 'retry after cloud replacement',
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
        await db
            .into(db.agentRuns)
            .insert(
              AgentRunsCompanion.insert(
                conversationId: Value(binding.conversationId),
                assistantMessageId: Value(queued.localMessageId),
                title: 'Poisoned Hermes agent run',
                query: 'must detach',
                status: AgentRunStatus.completed,
              ),
            );
        await hermes.applyRemoteEventBatch(
          gatewayId: 'gateway-preserved',
          nextCursor: 7,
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
          ],
        );
        await hermes.advanceAcknowledgedCursor(
          gatewayId: 'gateway-preserved',
          cursor: 5,
        );
        final local = await repo.createConversation(title: 'Cloud owned');
        await insertTestMessage(db, conversationId: local.id);

        await repo.hardWipeAllLocalData();

        expect(await repo.getConversation(local.id), isNull);
        final retained = await repo.getConversation(binding.conversationId);
        expect(retained, isNotNull);
        expect(retained!.kind, ConversationKind.hermesRelay);
        final snapshot = await hermes.loadGatewayDeliverySnapshot(
          'gateway-preserved',
        );
        expect(snapshot!.pendingItems, hasLength(1));
        expect(snapshot.receiveCursor, 7);
        expect(snapshot.acknowledgedCursor, 5);
        expect(
          snapshot.pendingItems.single.clientMessageId,
          'client-preserved',
        );
        expect(
          snapshot.pendingItems.single.text,
          'retry after cloud replacement',
        );
        expect(await db.select(db.hermesGatewayAccounts).get(), hasLength(1));
        expect(await db.select(db.hermesChannelBindings).get(), hasLength(1));
        expect(
          (await db.select(db.hermesChannelBindings).get())
              .single
              .lastAppliedSequence,
          7,
        );
        expect(await db.select(db.hermesMessageBindings).get(), hasLength(2));
        expect(await db.select(db.hermesMessageRichStates).get(), hasLength(1));
        expect(await db.select(db.hermesOutboxItems).get(), hasLength(1));
        expect(await db.select(db.hermesHistoryGaps).get(), hasLength(1));
        expect(await db.select(db.toolData).get(), isEmpty);
        expect(await db.select(db.attachments).get(), isEmpty);
        final detachedRun = (await db.select(db.agentRuns).get()).single;
        expect(detachedRun.conversationId, isNull);
        expect(detachedRun.assistantMessageId, isNull);
      });

      test('cloud replacement scales past legacy SQLite bind limits', () async {
        final hermes = DriftHermesMessengerRepository(db);
        final binding = await hermes.bindChannel(
          gatewayId: 'gateway-large-history',
          localDeviceId: 'device-large-history',
          channelId: 'channel-large-history',
          displayName: 'Large Hermes history',
        );
        await db.batch((batch) {
          for (var index = 0; index < 1200; index++) {
            batch.insert(
              db.messages,
              MessagesCompanion.insert(
                conversationId: binding.conversationId,
                content: 'retained $index',
                role: MessageRole.assistant,
                status: MessageStatus.sent,
                pendingSync: const Value(false),
              ),
            );
          }
        });
        final cloudOwned = await repo.createConversation(title: 'Remove me');
        await insertTestMessage(db, conversationId: cloudOwned.id);

        await repo.hardWipeAllLocalData();

        expect(await repo.getConversation(cloudOwned.id), isNull);
        expect(
          await (db.select(db.messages)..where(
                (table) => table.conversationId.equals(binding.conversationId),
              ))
              .get(),
          hasLength(1200),
        );
      });

      for (final tombstoned in [false, true]) {
        test('full account erasure removes project files and revisions '
            '(tombstoned=$tombstoned)', () async {
          final projectId = await db
              .into(db.projects)
              .insert(ProjectsCompanion.insert(name: 'Account vault'));
          final fileId = await db
              .into(db.projectFiles)
              .insert(
                ProjectFilesCompanion.insert(
                  projectId: projectId,
                  fileName: 'notes.md',
                  filePath: '/vault/notes.md',
                  kind: ProjectFileKind.document,
                  fileSize: 12,
                  isDeleted: Value(tombstoned),
                ),
              );
          await db
              .into(db.projectFileRevisions)
              .insert(
                ProjectFileRevisionsCompanion.insert(
                  projectFileId: fileId,
                  revisionNumber: 1,
                  filePath: '/vault/notes-v1.md',
                  fileSize: 8,
                ),
              );
          final conversation = await repo.createConversation(title: 'Erase');
          await repo.updateProject(conversation.id, projectId);
          expect(
            (await db.customSelect('PRAGMA foreign_keys').getSingle())
                .read<int>('foreign_keys'),
            1,
          );

          await repo.wipeAllLocalData();

          expect(await db.select(db.projectFileRevisions).get(), isEmpty);
          expect(await db.select(db.projectFiles).get(), isEmpty);
          expect(await db.select(db.projects).get(), isEmpty);
          expect(await db.select(db.conversations).get(), isEmpty);
          expect(
            await db.customSelect('PRAGMA foreign_key_check').get(),
            isEmpty,
          );
        });
      }

      test('full account erasure removes Hermes delivery state', () async {
        final hermes = DriftHermesMessengerRepository(
          db,
          clientMessageIdGenerator: () => 'client-erased',
        );
        final binding = await hermes.bindChannel(
          gatewayId: 'gateway-erased',
          localDeviceId: 'device-erased',
          channelId: 'channel-erased',
          displayName: 'Hermes erased',
        );
        final queued = await hermes.queueText(
          conversationId: binding.conversationId,
          text: 'erase with account',
        );
        final messageBinding = (await db.select(db.hermesMessageBindings).get())
            .singleWhere((row) => row.localMessageId == queued.localMessageId);
        await db
            .into(db.hermesMessageRichStates)
            .insert(
              HermesMessageRichStatesCompanion.insert(
                messageBindingId: Value(messageBinding.id),
                replyToRelayMessageId: const Value('target-to-erase'),
              ),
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
        await db
            .into(db.hermesMessageTombstones)
            .insert(
              HermesMessageTombstonesCompanion.insert(
                channelBindingId: messageBinding.channelBindingId,
                relayMessageId: const Value('relay-erased'),
              ),
            );

        await repo.wipeAllLocalData();

        expect(await db.select(db.conversations).get(), isEmpty);
        expect(await db.select(db.messages).get(), isEmpty);
        expect(await db.select(db.hermesGatewayAccounts).get(), isEmpty);
        expect(await db.select(db.hermesChannelBindings).get(), isEmpty);
        expect(await db.select(db.hermesMessageBindings).get(), isEmpty);
        expect(await db.select(db.hermesMessageRichStates).get(), isEmpty);
        expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
        expect(await db.select(db.hermesHistoryGaps).get(), isEmpty);
        expect(await db.select(db.hermesMessageTombstones).get(), isEmpty);
      });

      test('bulk delete keeps Hermes and still removes local chats', () async {
        final hermes = DriftHermesMessengerRepository(db);
        final binding = await hermes.bindChannel(
          gatewayId: 'bulk-gateway',
          localDeviceId: 'bulk-device',
          channelId: 'bulk-channel',
          displayName: 'Keep Hermes',
        );
        final local = await repo.createConversation(title: 'Remove local');

        await repo.deleteAllConversations();

        expect(await repo.getConversation(local.id), isNull);
        expect(await repo.getConversation(binding.conversationId), isNotNull);
        expect(await db.select(db.hermesChannelBindings).get(), hasLength(1));
      });

      test('retention counts and deletes only local chats', () async {
        final hermes = DriftHermesMessengerRepository(db);
        final binding = await hermes.bindChannel(
          gatewayId: 'retention-gateway',
          localDeviceId: 'retention-device',
          channelId: 'retention-channel',
          displayName: 'Old Hermes',
        );
        final local = await repo.createConversation(title: 'Old local');
        final old = DateTime.utc(2020);
        await (db.update(db.conversations)..where(
              (table) => table.id.isIn([binding.conversationId, local.id]),
            ))
            .write(ConversationsCompanion(createdAt: Value(old)));

        final count = await repo.countInactiveConversations(
          olderThan: DateTime.utc(2021),
        );
        final deleted = await repo.deleteInactiveConversations(
          olderThan: DateTime.utc(2021),
        );

        expect(count, 1);
        expect(deleted, 1);
        expect(await repo.getConversation(local.id), isNull);
        expect(await repo.getConversation(binding.conversationId), isNotNull);
      });

      test('deleteConversation soft-deletes when no sync', () async {
        final conv = await repo.createConversation(title: 'To Delete');

        await repo.deleteConversation(conv.id);

        // getAllConversations filters out soft-deleted
        final all = await repo.getAllConversations();
        expect(all.where((c) => c.id == conv.id), isEmpty);
      });

      test(
        'deleteConversation removes only its owned attachment files',
        () async {
          final deletedConversation = await repo.createConversation(
            title: 'Delete with files',
          );
          final retainedConversation = await repo.createConversation(
            title: 'Keep with files',
          );
          final deletedMessage = await insertTestMessage(
            db,
            conversationId: deletedConversation.id,
          );
          final retainedMessage = await insertTestMessage(
            db,
            conversationId: retainedConversation.id,
          );
          final tempDir = await Directory(
            'build',
          ).createTemp('conversation_repository_delete_');
          final previousPaths = PathProviderPlatform.instance;
          PathProviderPlatform.instance = _AttachmentPaths(
            tempDir.absolute.path,
          );
          addTearDown(() => PathProviderPlatform.instance = previousPaths);
          final ownedDir = await Directory(
            '${tempDir.absolute.path}/attachments',
          ).create();
          addTearDown(() => tempDir.delete(recursive: true));
          final deletedFile = File('${ownedDir.path}/deleted.bin');
          final deletedThumbnail = File('${ownedDir.path}/deleted.thumb');
          final retainedFile = File('${ownedDir.path}/retained.bin');
          await deletedFile.writeAsBytes([1, 2]);
          await deletedThumbnail.writeAsBytes([3]);
          await retainedFile.writeAsBytes([4, 5]);
          await db.batch((batch) {
            batch.insert(
              db.attachments,
              AttachmentsCompanion.insert(
                messageId: deletedMessage.id,
                filePath: deletedFile.path,
                fileName: 'deleted.bin',
                type: AttachmentType.document,
                fileSize: 2,
                thumbnailPath: Value(deletedThumbnail.path),
              ),
            );
            batch.insert(
              db.attachments,
              AttachmentsCompanion.insert(
                messageId: retainedMessage.id,
                filePath: retainedFile.path,
                fileName: 'retained.bin',
                type: AttachmentType.document,
                fileSize: 2,
              ),
            );
          });

          final repository = ConversationRepositoryImpl(db);
          await repository.deleteConversation(deletedConversation.id);
          await repository.fileCleanupSettled;

          expect(await deletedFile.exists(), isFalse);
          expect(await deletedThumbnail.exists(), isFalse);
          expect(await retainedFile.exists(), isTrue);
          final attachments = await db.select(db.attachments).get();
          expect(attachments, hasLength(1));
          expect(attachments.single.messageId, retainedMessage.id);
        },
      );

      test(
        'deleting an unsynced conversation removes its pending create',
        () async {
          final queueManager = SyncQueueManager(db);
          final syncRepo = ConversationRepositoryImpl(db, queueManager);
          final conv = await syncRepo.createConversation(
            title: 'Never uploaded',
          );
          await queueManager.enqueueConversation(
            conversationId: conv.id,
            operation: SyncOperation.create,
          );

          await syncRepo.deleteConversation(conv.id);

          expect(await db.select(db.syncQueue).get(), isEmpty);
          expect(
            await (db.select(
              db.conversations,
            )..where((t) => t.id.equals(conv.id))).getSingleOrNull(),
            isNull,
          );
        },
      );

      test(
        'synced delete preserves an attempted unknown server base',
        () async {
          final queueManager = SyncQueueManager(db);
          final syncRepo = ConversationRepositoryImpl(db, queueManager);
          final conversation = await insertTestConversation(
            db,
            title: 'Legacy pending edit',
            syncId: 'conv-legacy-delete',
          );
          final originalQueue = await insertTestSyncQueueItem(
            db,
            entityType: 'conversation',
            entityId: conversation.id,
            syncId: conversation.syncId,
            operation: SyncOperation.update,
            hasAttemptedWrite: true,
          );

          await syncRepo.deleteConversation(conversation.id);

          final queued = (await db.select(db.syncQueue).get()).single;
          expect(queued.id, originalQueue.id);
          expect(queued.operation, SyncOperation.delete);
          expect(queued.baseRevision, isNull);
          expect(queued.hasAttemptedWrite, isTrue);
        },
      );
    });

    group('ordering', () {
      test('getAllConversations returns newest first', () async {
        final c1 = await repo.createConversation(title: 'First');
        final c2 = await repo.createConversation(title: 'Second');

        // Manually set different updatedAt values via raw SQL
        // so the test doesn't depend on wall-clock timing
        await db.customStatement(
          "UPDATE conversations SET updated_at = 1000 "
          "WHERE id = ${c1.id}",
        );
        await db.customStatement(
          "UPDATE conversations SET updated_at = 2000 "
          "WHERE id = ${c2.id}",
        );

        final all = await repo.getAllConversations();
        expect(all.length, 2);
        // Most recently updated first
        expect(all[0].id, c2.id);
        expect(all[1].id, c1.id);
      });

      test('bookmarked conversations come first', () async {
        final regular = await repo.createConversation(title: 'Regular');
        await Future.delayed(const Duration(milliseconds: 10));
        final bookmarked = await repo.createConversation(title: 'Bookmarked');
        await repo.toggleBookmark(bookmarked.id);

        final all = await repo.getAllConversations();
        expect(all[0].id, bookmarked.id);
        expect(all[1].id, regular.id);
      });
    });

    group('folders', () {
      test('updateFolder assigns conversation to folder', () async {
        final folder = await insertTestFolder(db, name: 'Work');
        final conv = await repo.createConversation(title: 'Work Chat');

        await repo.updateFolder(conv.id, folder.id);

        final found = await repo.getConversation(conv.id);
        expect(found!.folderId, folder.id);
      });

      test('updateFolder with null removes from folder', () async {
        final folder = await insertTestFolder(db, name: 'Work');
        final conv = await repo.createConversation(title: 'Work Chat');
        await repo.updateFolder(conv.id, folder.id);

        await repo.updateFolder(conv.id, null);

        final found = await repo.getConversation(conv.id);
        expect(found!.folderId, isNull);
      });
    });

    group('watch streams', () {
      test('watchAllConversations emits current state immediately', () async {
        await repo.createConversation(title: 'Existing');

        final first = await repo.watchAllConversations().first;
        expect(first, hasLength(1));
        expect(first[0].title, 'Existing');
      });
    });

    group('search', () {
      test('searchConversations finds by title', () async {
        await repo.createConversation(title: 'Flutter development');
        await repo.createConversation(title: 'Recipe ideas');

        final results = await repo.searchConversations('flutter');
        expect(results, hasLength(1));
        expect(results[0].title, 'Flutter development');
      });

      test(
        'searchConversations trims query and treats wildcard chars literally',
        () async {
          await repo.createConversation(title: 'Flutter 100% notes');
          await repo.createConversation(title: 'Plain Flutter notes');

          final trimmed = await repo.searchConversations('  flutter  ');
          expect(trimmed, hasLength(2));

          final percent = await repo.searchConversations('%');
          expect(percent, hasLength(1));
          expect(percent.single.title, 'Flutter 100% notes');
        },
      );
    });

    group('count', () {
      test('countConversations returns correct count', () async {
        expect(await repo.countConversations(), 0);

        await repo.createConversation(title: 'One');
        await repo.createConversation(title: 'Two');
        await DriftHermesMessengerRepository(db).bindChannel(
          gatewayId: 'count-gateway',
          localDeviceId: 'count-device',
          channelId: 'count-channel',
          displayName: 'Hermes must not count',
        );

        expect(await repo.countConversations(), 2);
      });

      test('sync counts ignore poisoned Hermes sync metadata', () async {
        final local = await repo.createConversation(title: 'Local synced');
        final hermes = await DriftHermesMessengerRepository(db).bindChannel(
          gatewayId: 'sync-count-gateway',
          localDeviceId: 'sync-count-device',
          channelId: 'sync-count-channel',
          displayName: 'Hermes',
        );
        await (db.update(
          db.conversations,
        )..where((row) => row.id.equals(local.id))).write(
          const ConversationsCompanion(syncId: Value('local-sync-id')),
        );
        await (db.update(
          db.conversations,
        )..where((row) => row.id.equals(hermes.conversationId))).write(
          const ConversationsCompanion(syncId: Value('hermes-poison')),
        );

        expect(await repo.countSyncedConversations(), 1);
      });
    });
  });
}
