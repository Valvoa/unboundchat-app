// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_pipeline/push_pipeline.dart';
import 'package:unboundchat/services/sync/sync_pipeline/sync_state_machine.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../../helpers/fake_supabase_adapter.dart';
import '../../../helpers/fake_sync_server.dart';
import '../../../helpers/mock_services.dart';
import '../../../helpers/sync_fixtures.dart';
import '../../../helpers/test_data_builders.dart';
import '../../../helpers/test_database.dart';

void main() {
  const userId = 'device-wins-user';

  late AppDatabase db;
  late FakeSyncServer server;
  late FakeSupabaseAdapter adapter;
  late MockSyncAuthService auth;
  late SyncEncryptionService encryption;
  late SyncQueueManager queueManager;
  late SyncStateMachine state;

  setUp(() async {
    db = createTestDatabase();
    server = FakeSyncServer.entitled();
    adapter = FakeSupabaseAdapter(
      server.newClient(userId: userId),
      userEmail: '$userId@test.com',
    );
    auth = MockSyncAuthService();
    when(() => auth.userId).thenReturn(userId);
    encryption = await initTestEncryption();
    queueManager = SyncQueueManager(db);
    state = SyncStateMachine(SentryService(analytics: AnalyticsService()));
  });

  tearDown(() async {
    state.dispose();
    await (adapter.auth as dynamic).dispose();
    await db.close();
  });

  for (final hasPersona in [true, false]) {
    test('conversation push carries persona identity: $hasPersona', () async {
      final conversation = await insertTestConversation(
        db,
        title: 'Persona chat',
      );
      await (db.update(db.conversations)
            ..where((row) => row.id.equals(conversation.id)))
          .write(const ConversationsCompanion(pendingSync: Value(true)));
      if (hasPersona) {
        final personaId = await db
            .into(db.systemPrompts)
            .insert(
              SystemPromptsCompanion.insert(
                name: 'Researcher',
                content: 'Test persona',
                syncId: const Value('persona-stable-id'),
              ),
            );
        await (db.update(db.conversations)
              ..where((row) => row.id.equals(conversation.id)))
            .write(ConversationsCompanion(systemPromptId: Value(personaId)));
      }
      await queueManager.enqueueConversation(
        conversationId: conversation.id,
        operation: SyncOperation.create,
      );
      final result = await PushPipeline(
        db: db,
        encryption: encryption,
        auth: auth,
        queueManager: queueManager,
        supabase: adapter,
        state: state,
      ).drain();
      expect(result.success, isTrue, reason: result.error);
      final local = (await db.select(db.conversations).get()).single;
      final remote = server.findRow(
        userId: userId,
        type: SyncEntityType.conversation,
        syncId: local.syncId!,
      )!;
      final payload = await encryption.decryptConversation(
        EncryptedSyncData(
          encryptedContent: remote.encryptedContent,
          nonce: remote.nonce,
        ),
        context: SyncCiphertextContext(
          ownerUserId: userId,
          recordType: 'sync_conversations',
          recordId: local.syncId!,
          revision: remote.revision,
        ),
      );
      if (hasPersona) {
        expect(payload['system_prompt_sync_id'], 'persona-stable-id');
        expect(payload['system_prompt_name'], 'Researcher');
      } else {
        // An explicit null is how a cleared persona reaches other devices.
        expect(payload.containsKey('system_prompt_sync_id'), isTrue);
        expect(payload['system_prompt_sync_id'], isNull);
        expect(payload.containsKey('system_prompt_name'), isFalse);
      }
    });
  }

  test('device-wins reset re-uploads previously synced core rows', () async {
    final folder = await insertTestFolder(
      db,
      name: 'Previously synced folder',
      syncId: 'old-folder-sync-id',
    );
    final conversation = await insertTestConversation(
      db,
      title: 'Previously synced conversation',
      folderId: folder.id,
      syncId: 'old-conversation-sync-id',
    );
    final message = await insertTestMessage(
      db,
      conversationId: conversation.id,
      content: 'Previously synced message',
      syncId: 'old-message-sync-id',
    );

    expect(folder.pendingSync, isFalse);
    expect(conversation.pendingSync, isFalse);
    expect(message.pendingSync, isFalse);

    await queueManager.clearAllSyncIds();

    final resetFolder = await (db.select(
      db.folders,
    )..where((t) => t.id.equals(folder.id))).getSingle();
    final resetConversation = await (db.select(
      db.conversations,
    )..where((t) => t.id.equals(conversation.id))).getSingle();
    final resetMessage = await (db.select(
      db.messages,
    )..where((t) => t.id.equals(message.id))).getSingle();

    expect(resetFolder.syncId, isNull);
    expect(resetFolder.pendingSync, isTrue);
    expect(resetConversation.syncId, isNull);
    expect(resetConversation.pendingSync, isTrue);
    expect(resetMessage.syncId, isNull);
    expect(resetMessage.pendingSync, isTrue);

    expect(await queueManager.enqueueAllForInitialSync(), 3);

    final result = await PushPipeline(
      db: db,
      encryption: encryption,
      auth: auth,
      queueManager: queueManager,
      supabase: adapter,
      state: state,
    ).drain();

    expect(result.success, isTrue, reason: result.error);
    expect(result.pushedCount, 3);

    final pushedFolder = await (db.select(
      db.folders,
    )..where((t) => t.id.equals(folder.id))).getSingle();
    final pushedConversation = await (db.select(
      db.conversations,
    )..where((t) => t.id.equals(conversation.id))).getSingle();
    final pushedMessage = await (db.select(
      db.messages,
    )..where((t) => t.id.equals(message.id))).getSingle();

    expect(
      server.findRow(
        userId: userId,
        type: SyncEntityType.folder,
        syncId: pushedFolder.syncId!,
      ),
      isNotNull,
    );
    expect(
      server.findRow(
        userId: userId,
        type: SyncEntityType.conversation,
        syncId: pushedConversation.syncId!,
      ),
      isNotNull,
    );
    expect(
      server.findRow(
        userId: userId,
        type: SyncEntityType.message,
        syncId: pushedMessage.syncId!,
      ),
      isNotNull,
    );
    expect(await db.select(db.syncQueue).get(), isEmpty);
  });

  test(
    'revision conflict result identifies the affected entity type',
    () async {
      final client = server.newClient(userId: userId);
      final original = await buildEncryptedConversationRow(
        encryption,
        ownerUserId: userId,
        syncId: 'conversation-conflict-type',
        title: 'Original',
      );
      await client.push(type: SyncEntityType.conversation, batch: [original]);
      final local = await insertTestConversation(
        db,
        title: 'Local edit',
        syncId: original.syncId,
      );
      await (db.update(
        db.conversations,
      )..where((row) => row.id.equals(local.id))).write(
        const ConversationsCompanion(
          localRevision: Value(2),
          pendingSync: Value(true),
        ),
      );
      await queueManager.enqueueConversation(
        conversationId: local.id,
        syncId: original.syncId,
        operation: SyncOperation.update,
      );
      final remote = await buildEncryptedConversationRow(
        encryption,
        ownerUserId: userId,
        syncId: original.syncId,
        title: 'Remote edit',
        revision: 2,
      );
      await client.push(
        type: SyncEntityType.conversation,
        batch: [
          EncryptedRow(
            syncId: remote.syncId,
            encryptedContent: remote.encryptedContent,
            nonce: remote.nonce,
            revision: 2,
            baseRevision: 1,
          ),
        ],
      );

      final result = await PushPipeline(
        db: db,
        encryption: encryption,
        auth: auth,
        queueManager: queueManager,
        supabase: adapter,
        state: state,
      ).drain();

      expect(result.success, isFalse);
      expect(result.error, 'REVISION_CONFLICT');
      expect(result.conflictedEntityTypes, {'conversation'});
    },
  );

  test(
    'pre-reset update base is rejected when its remote row no longer exists',
    () async {
      final local = await insertTestConversation(
        db,
        title: 'Offline edit from the old workspace',
        syncId: 'pre-reset-conversation',
      );
      await (db.update(
        db.conversations,
      )..where((row) => row.id.equals(local.id))).write(
        const ConversationsCompanion(
          localRevision: Value(2),
          pendingSync: Value(true),
        ),
      );
      await queueManager.enqueueConversation(
        conversationId: local.id,
        syncId: local.syncId,
        operation: SyncOperation.update,
      );
      adapter.beforeUpsert = (table) async {
        if (table != 'sync_conversations') return;
        final queued = (await db.select(db.syncQueue).get()).single;
        expect(queued.operation, SyncOperation.update);
        expect(queued.baseRevision, 1);
        expect(
          server.findRow(
            userId: userId,
            type: SyncEntityType.conversation,
            syncId: local.syncId!,
          ),
          isNull,
          reason: 'the reset workspace no longer has the old sync identity',
        );
        throw const PostgrestException(
          message: 'SYNC_REVISION_CONFLICT',
          code: 'PT409',
          details: 'table=sync_conversations create_base_revision=1',
        );
      };

      final result = await PushPipeline(
        db: db,
        encryption: encryption,
        auth: auth,
        queueManager: queueManager,
        supabase: adapter,
        state: state,
      ).drain();

      expect(result.success, isFalse);
      expect(result.error, 'REVISION_CONFLICT');
      expect(result.conflictedEntityTypes, {'conversation'});
      final retained = (await db.select(db.syncQueue).get()).single;
      expect(retained.operation, SyncOperation.update);
      expect(retained.baseRevision, 1);
    },
  );

  test(
    'non-local create and delete poison rows are consumed without side effects',
    () async {
      final createConversation = await insertTestConversation(
        db,
        title: 'Hermes create poison',
      );
      await (db.update(
        db.conversations,
      )..where((table) => table.id.equals(createConversation.id))).write(
        const ConversationsCompanion(
          kind: Value(ConversationKind.hermesRelay),
          pendingSync: Value(true),
        ),
      );
      final createMessage = await insertTestMessage(
        db,
        conversationId: createConversation.id,
      );
      await (db.update(db.messages)
            ..where((table) => table.id.equals(createMessage.id)))
          .write(const MessagesCompanion(pendingSync: Value(true)));

      final deleteConversation = await insertTestConversation(
        db,
        title: 'Hermes delete poison',
      );
      await (db.update(
        db.conversations,
      )..where((table) => table.id.equals(deleteConversation.id))).write(
        const ConversationsCompanion(
          kind: Value(ConversationKind.hermesRelay),
          pendingSync: Value(true),
          isDeleted: Value(true),
        ),
      );
      final deleteMessage = await insertTestMessage(
        db,
        conversationId: deleteConversation.id,
      );
      await (db.update(
        db.messages,
      )..where((table) => table.id.equals(deleteMessage.id))).write(
        const MessagesCompanion(
          pendingSync: Value(true),
          isDeleted: Value(true),
        ),
      );

      final gatewayAccountId = await db
          .into(db.hermesGatewayAccounts)
          .insert(
            HermesGatewayAccountsCompanion.insert(
              gatewayId: 'gateway-delete-poison',
              localDeviceId: 'device-delete-poison',
            ),
          );
      final channelBindingId = await db
          .into(db.hermesChannelBindings)
          .insert(
            HermesChannelBindingsCompanion.insert(
              gatewayAccountId: gatewayAccountId,
              conversationId: deleteConversation.id,
              channelId: 'channel-delete-poison',
              displayName: 'Delete poison',
            ),
          );
      final messageBindingId = await db
          .into(db.hermesMessageBindings)
          .insert(
            HermesMessageBindingsCompanion.insert(
              channelBindingId: channelBindingId,
              localMessageId: deleteMessage.id,
              author: HermesMessageAuthor.user,
              direction: HermesMessageDirection.outbound,
              clientMessageId: const Value('client-delete-poison'),
            ),
          );
      await db
          .into(db.hermesOutboxItems)
          .insert(
            HermesOutboxItemsCompanion.insert(
              messageBindingId: messageBindingId,
            ),
          );

      await db.batch((batch) {
        batch.insert(
          db.syncQueue,
          SyncQueueCompanion.insert(
            entityType: 'conversation',
            entityId: createConversation.id,
            operation: SyncOperation.create,
          ),
        );
        batch.insert(
          db.syncQueue,
          SyncQueueCompanion.insert(
            entityType: 'message',
            entityId: createMessage.id,
            operation: SyncOperation.create,
          ),
        );
        batch.insert(
          db.syncQueue,
          SyncQueueCompanion.insert(
            entityType: 'conversation',
            entityId: deleteConversation.id,
            operation: SyncOperation.delete,
          ),
        );
        batch.insert(
          db.syncQueue,
          SyncQueueCompanion.insert(
            entityType: 'message',
            entityId: deleteMessage.id,
            operation: SyncOperation.delete,
          ),
        );
      });
      adapter.beforeUpsert = (table) async {
        throw StateError('Hermes must not reach $table');
      };
      final poisonEncryption = MockSyncEncryptionService();

      final result = await PushPipeline(
        db: db,
        encryption: poisonEncryption,
        auth: auth,
        queueManager: queueManager,
        supabase: adapter,
        state: state,
      ).drain();

      expect(result.success, isTrue, reason: result.error);
      expect(await db.select(db.syncQueue).get(), isEmpty);
      verifyZeroInteractions(poisonEncryption);
      expect(
        server.rowCount(userId: userId, type: SyncEntityType.conversation),
        0,
      );
      expect(server.rowCount(userId: userId, type: SyncEntityType.message), 0);

      final conversations = await db.select(db.conversations).get();
      final messages = await db.select(db.messages).get();
      expect(conversations, hasLength(2));
      expect(messages, hasLength(2));
      expect(conversations.every((row) => !row.pendingSync), isTrue);
      expect(messages.every((row) => !row.pendingSync), isTrue);
      expect(
        conversations.singleWhere((row) => row.id == deleteConversation.id),
        isA<Conversation>().having((row) => row.isDeleted, 'isDeleted', isTrue),
      );
      expect(
        messages.singleWhere((row) => row.id == deleteMessage.id),
        isA<Message>().having((row) => row.isDeleted, 'isDeleted', isTrue),
      );
      expect(await db.select(db.hermesChannelBindings).get(), hasLength(1));
      expect(await db.select(db.hermesMessageBindings).get(), hasLength(1));
      expect(await db.select(db.hermesOutboxItems).get(), hasLength(1));
    },
  );
}
