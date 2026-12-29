// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show QueryExecutor, QueryInterceptor, Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/services/sync/sync_conflict_handler.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../../helpers/test_database.dart';
import '../../../helpers/service_failure_logs.dart';
import '../../../helpers/test_data_builders.dart';

void main() {
  late AppDatabase db;
  late SyncConflictHandler handler;

  setUp(() {
    db = createTestDatabase();
    handler = SyncConflictHandler(db);
  });

  tearDown(() async {
    await db.close();
  });

  /// Helper to insert a conversation with the conflict prefix.
  Future<Conversation> insertConflictConversation(
    AppDatabase db, {
    required String originalTitle,
    int sourceLocalId = -1,
    String? sourceSyncId,
  }) async {
    final id = await db
        .into(db.conversations)
        .insert(
          ConversationsCompanion.insert(
            title: '${SyncConflictHandler.conflictPrefix} $originalTitle',
            agentSettings: Value(
              SyncConflictHandler.markConflictMetadata(
                null,
                sourceLocalId: sourceLocalId,
                sourceSyncId: sourceSyncId,
              ),
            ),
            pendingSync: const Value(true),
            localRevision: const Value(1),
          ),
        );
    return (db.select(
      db.conversations,
    )..where((row) => row.id.equals(id))).getSingle();
  }

  /// Helper to insert a message with the conflict prefix.
  Future<Message> insertConflictMessage(
    AppDatabase db, {
    required int conversationId,
    required String originalContent,
    int sourceLocalId = -1,
    String? sourceSyncId,
  }) async {
    final id = await db
        .into(db.messages)
        .insert(
          MessagesCompanion.insert(
            conversationId: conversationId,
            content: '${SyncConflictHandler.conflictPrefix} $originalContent',
            role: MessageRole.user,
            status: MessageStatus.sent,
            requestMetadata: Value(
              SyncConflictHandler.markConflictMetadata(
                null,
                sourceLocalId: sourceLocalId,
                sourceSyncId: sourceSyncId,
              ),
            ),
            pendingSync: const Value(true),
            localRevision: const Value(1),
          ),
        );
    return (db.select(
      db.messages,
    )..where((row) => row.id.equals(id))).getSingle();
  }

  for (final conversationConflict in [true, false]) {
    test(
      'discard synced conflict clears UI draft conversation=$conversationConflict',
      () async {
        final queued = SyncConflictHandler(db, SyncQueueManager(db));
        final conv = await insertConflictConversation(
          db,
          originalTitle: 'Draft owner',
        );
        final msg = await insertConflictMessage(
          db,
          conversationId: conv.id,
          originalContent: 'Answer',
        );
        await (db.update(
          db.conversations,
        )..where((t) => t.id.equals(conv.id))).write(
          const ConversationsCompanion(syncId: Value('synced-conversation')),
        );
        await (db.update(db.messages)..where((t) => t.id.equals(msg.id))).write(
          const MessagesCompanion(
            syncId: Value('synced-message'),
            uiBlockState: Value('PRIVATE-DRAFT'),
          ),
        );
        if (conversationConflict) {
          await queued.resolveConversationConflict(
            conv.id,
            ConflictResolution.keepRemote,
          );
        } else {
          await queued.resolveMessageConflict(
            msg.id,
            ConflictResolution.keepRemote,
          );
        }
        final row = await (db.select(
          db.messages,
        )..where((t) => t.id.equals(msg.id))).getSingle();
        expect(row.isDeleted, isTrue);
        expect(row.uiBlockState, isNull);
      },
    );
  }

  Future<void> insertMessageChildren(int id) async {
    await db
        .into(db.citations)
        .insert(
          CitationsCompanion.insert(
            messageId: id,
            url: 'https://example.invalid',
          ),
        );
    await db
        .into(db.attachments)
        .insert(
          AttachmentsCompanion.insert(
            messageId: id,
            filePath: 'remote-placeholder',
            fileName: 'file',
            type: AttachmentType.document,
            fileSize: 1,
          ),
        );
    await db
        .into(db.agentRuns)
        .insert(
          AgentRunsCompanion.insert(
            title: 'Run',
            query: 'Query',
            status: AgentRunStatus.completed,
            assistantMessageId: Value(id),
          ),
        );
  }

  for (final refuseDelete in [false, true]) {
    test(
      'sweep hard discard keeps children atomic refuse=$refuseDelete',
      () async {
        final parent = await insertTestConversation(db);
        final conflict = await insertConflictMessage(
          db,
          conversationId: parent.id,
          originalContent: 'Local',
        );
        await insertMessageChildren(conflict.id);
        final queue = SyncQueueManager(db);
        await queue.enqueueMessage(
          messageId: conflict.id,
          operation: SyncOperation.create,
        );
        final beforeQueue = await db.select(db.syncQueue).get();
        final logs = captureServiceFailureLogs();
        Future<void> resolve() => SyncConflictHandler(
          db,
          queue,
        ).resolveMessageConflict(conflict.id, ConflictResolution.keepRemote);
        if (refuseDelete) {
          await expectLater(
            db.runWithInterceptor(resolve, interceptor: _RefuseMessageDelete()),
            throwsA(isA<SyncConflictChangedException>()),
          );
          expect(await db.select(db.syncQueue).get(), beforeQueue);
          expect(
            logs,
            contains(
              allOf(
                contains('event=sync.conflict_resolve.failed'),
                contains('errorCode='),
                contains('errorRuntimeType='),
              ),
            ),
          );
        } else {
          await resolve();
          expect(await db.select(db.syncQueue).get(), isEmpty);
        }
        expect(
          await db.select(db.messages).get(),
          hasLength(refuseDelete ? 1 : 0),
        );
        expect(
          await db.select(db.citations).get(),
          hasLength(refuseDelete ? 1 : 0),
        );
        expect(
          await db.select(db.attachments).get(),
          hasLength(refuseDelete ? 1 : 0),
        );
        expect(
          (await db.select(db.agentRuns).getSingle()).assistantMessageId,
          refuseDelete ? conflict.id : isNull,
        );
      },
    );
  }

  test(
    'sweep unsynced message discard rejects a concurrent revision',
    () async {
      final conversation = await insertTestConversation(db);
      final conflict = await insertConflictMessage(
        db,
        conversationId: conversation.id,
        originalContent: 'Local',
      );
      await insertMessageChildren(conflict.id);
      final beforeChildren = await db.select(db.attachments).get();
      final queue = SyncQueueManager(db);
      await queue.enqueueMessage(
        messageId: conflict.id,
        operation: SyncOperation.create,
      );
      final beforeQueue = await db.select(db.syncQueue).get();
      final logs = captureServiceFailureLogs();
      await expectLater(
        db.runWithInterceptor(
          () => SyncConflictHandler(
            db,
            queue,
          ).resolveMessageConflict(conflict.id, ConflictResolution.keepRemote),
          interceptor: _EditAfterMessageRead(conflict.id),
        ),
        throwsA(isA<SyncConflictChangedException>()),
      );
      final row = await (db.select(
        db.messages,
      )..where((t) => t.id.equals(conflict.id))).getSingle();
      expect(row.localRevision, conflict.localRevision + 1);
      expect(await db.select(db.attachments).get(), beforeChildren);
      expect(await db.select(db.syncQueue).get(), beforeQueue);
      expect(logs, contains(contains('event=sync.conflict_resolve.failed')));
    },
  );

  for (final conversation in [false, true]) {
    for (final synced in [false, true]) {
      for (final failQueue in [false, true]) {
        test('sweep keepLocal rolls back source conversation=$conversation '
            'synced=$synced queue=$failQueue', () async {
          final parent = await insertTestConversation(db);
          final sourceConversation = await insertTestConversation(db);
          final sourceMessage = await insertTestMessage(
            db,
            conversationId: parent.id,
          );
          final sourceId = conversation
              ? sourceConversation.id
              : sourceMessage.id;
          if (synced) {
            if (conversation) {
              await (db.update(
                db.conversations,
              )..where((t) => t.id.equals(sourceId))).write(
                const ConversationsCompanion(syncId: Value('source-sync')),
              );
            } else {
              await (db.update(db.messages)
                    ..where((t) => t.id.equals(sourceId)))
                  .write(const MessagesCompanion(syncId: Value('source-sync')));
            }
          }
          if (conversation) {
            final child = await insertTestMessage(db, conversationId: sourceId);
            await insertMessageChildren(child.id);
          } else {
            await insertMessageChildren(sourceId);
          }
          final beforeAttachments = await db.select(db.attachments).get();
          final beforeCitations = await db.select(db.citations).get();
          final beforeRuns = await db.select(db.agentRuns).get();
          final conflictId = conversation
              ? (await insertConflictConversation(
                  db,
                  originalTitle: 'Local',
                  sourceLocalId: sourceId,
                  sourceSyncId: synced ? 'source-sync' : null,
                )).id
              : (await insertConflictMessage(
                  db,
                  conversationId: parent.id,
                  originalContent: 'Local',
                  sourceLocalId: sourceId,
                  sourceSyncId: synced ? 'source-sync' : null,
                )).id;
          final queue = _FailPromotionQueue(db, conflictId, failQueue);
          await queue.enqueue(
            entityType: conversation ? 'conversation' : 'message',
            entityId: sourceId,
            operation: SyncOperation.update,
          );
          final beforeConversations = await db.select(db.conversations).get();
          final beforeMessages = await db.select(db.messages).get();
          final beforeQueue = await db.select(db.syncQueue).get();
          final logs = captureServiceFailureLogs();
          Future<void> resolve() => conversation
              ? SyncConflictHandler(db, queue).resolveConversationConflict(
                  conflictId,
                  ConflictResolution.keepLocal,
                )
              : SyncConflictHandler(db, queue).resolveMessageConflict(
                  conflictId,
                  ConflictResolution.keepLocal,
                );
          await expectLater(
            failQueue
                ? resolve()
                : db.runWithInterceptor(
                    resolve,
                    interceptor: _FailingConflictPromotionInterceptor(
                      tableName: conversation ? 'conversations' : 'messages',
                      entityId: conflictId,
                    ),
                  ),
            throwsA(
              failQueue
                  ? isA<StateError>()
                  : isA<SyncConflictChangedException>(),
            ),
          );
          expect(await db.select(db.conversations).get(), beforeConversations);
          expect(await db.select(db.messages).get(), beforeMessages);
          expect(await db.select(db.syncQueue).get(), beforeQueue);
          expect(await db.select(db.attachments).get(), beforeAttachments);
          expect(await db.select(db.citations).get(), beforeCitations);
          expect(await db.select(db.agentRuns).get(), beforeRuns);
          expect(
            logs,
            contains(contains('event=sync.conflict_resolve.failed')),
          );
        });
      }
    }
  }

  group('SyncConflictHandler', () {
    group('getConversationConflicts', () {
      test('finds conversations with conflict prefix', () async {
        await insertConflictConversation(db, originalTitle: 'My Chat');
        await insertConflictConversation(db, originalTitle: 'Another Chat');
        // Normal conversation (no prefix)
        await insertTestConversation(db, title: 'Normal Chat');

        final conflicts = await handler.getConversationConflicts();
        expect(conflicts, hasLength(2));
        expect(conflicts.every((c) => c.entityType == 'conversation'), isTrue);
        expect(conflicts.every((c) => c.hasConflictCopy), isTrue);
      });

      test('returns empty when no conflicts', () async {
        await insertTestConversation(db, title: 'Normal Chat 1');
        await insertTestConversation(db, title: 'Normal Chat 2');

        final conflicts = await handler.getConversationConflicts();
        expect(conflicts, isEmpty);
      });

      test('excludes soft-deleted conflict conversations', () async {
        await db
            .into(db.conversations)
            .insert(
              ConversationsCompanion.insert(
                title: '${SyncConflictHandler.conflictPrefix} Deleted Chat',
                agentSettings: Value(
                  SyncConflictHandler.markConflictMetadata(
                    null,
                    sourceLocalId: -1,
                    sourceSyncId: null,
                  ),
                ),
                pendingSync: const Value(true),
                isDeleted: const Value(true),
              ),
            );
        await insertConflictConversation(db, originalTitle: 'Active Chat');

        final conflicts = await handler.getConversationConflicts();
        expect(conflicts, hasLength(1));
      });

      test('new user title with the legacy prefix is not a conflict', () async {
        await db
            .into(db.conversations)
            .insert(
              ConversationsCompanion.insert(
                title:
                    '${SyncConflictHandler.conflictPrefix} User-authored title',
                createdAt: Value(
                  SyncConflictHandler.legacyConflictCreatedBefore.add(
                    const Duration(days: 1),
                  ),
                ),
                pendingSync: const Value(true),
                localRevision: const Value(1),
              ),
            );

        expect(await handler.getConversationConflicts(), isEmpty);
      });

      test('legacy pre-marker conflict retains the bounded fallback', () async {
        await db
            .into(db.conversations)
            .insert(
              ConversationsCompanion.insert(
                title: '${SyncConflictHandler.conflictPrefix} Legacy copy',
                createdAt: Value(
                  SyncConflictHandler.legacyConflictCreatedBefore.subtract(
                    const Duration(days: 1),
                  ),
                ),
                pendingSync: const Value(true),
                localRevision: const Value(1),
              ),
            );

        expect(await handler.getConversationConflicts(), hasLength(1));
      });
    });

    group('getMessageConflicts', () {
      test('finds messages with conflict prefix', () async {
        final conv = await insertTestConversation(db);

        await insertConflictMessage(
          db,
          conversationId: conv.id,
          originalContent: 'Hello world',
        );
        // Normal message
        await insertTestMessage(
          db,
          conversationId: conv.id,
          content: 'Normal message',
        );

        final conflicts = await handler.getMessageConflicts();
        expect(conflicts, hasLength(1));
        expect(conflicts.first.entityType, 'message');
      });

      test('returns empty when no message conflicts', () async {
        final conv = await insertTestConversation(db);
        await insertTestMessage(
          db,
          conversationId: conv.id,
          content: 'Normal message',
        );

        final conflicts = await handler.getMessageConflicts();
        expect(conflicts, isEmpty);
      });

      test(
        'new user message with the legacy prefix is not a conflict',
        () async {
          final conv = await insertTestConversation(db);
          await db
              .into(db.messages)
              .insert(
                MessagesCompanion.insert(
                  conversationId: conv.id,
                  content:
                      '${SyncConflictHandler.conflictPrefix} genuine content',
                  role: MessageRole.user,
                  status: MessageStatus.sent,
                  createdAt: Value(
                    SyncConflictHandler.legacyConflictCreatedBefore.add(
                      const Duration(days: 1),
                    ),
                  ),
                  pendingSync: const Value(true),
                  localRevision: const Value(1),
                ),
              );

          expect(await handler.getMessageConflicts(), isEmpty);
        },
      );
    });

    group('getConflictCount', () {
      test('propagates a conversations query failure', () async {
        await insertTestConversation(db);
        final databaseError = StateError('conversations query failed');

        await expectLater(
          db.runWithInterceptor(
            handler.getConflictCount,
            interceptor: _FailingTableSelectInterceptor(
              'conversations',
              databaseError,
            ),
          ),
          throwsA(same(databaseError)),
        );
      });

      test('propagates a messages query failure', () async {
        await insertTestConversation(db);
        final databaseError = StateError('messages query failed');

        await expectLater(
          db.runWithInterceptor(
            handler.getConflictCount,
            interceptor: _FailingTableSelectInterceptor(
              'messages',
              databaseError,
            ),
          ),
          throwsA(same(databaseError)),
        );
      });

      test('counts a mix of conflicting and non-conflicting rows', () async {
        final normalConversation = await insertTestConversation(
          db,
          title: 'Normal conversation',
        );
        await insertTestMessage(
          db,
          conversationId: normalConversation.id,
          content: 'Normal message',
        );
        await insertConflictConversation(db, originalTitle: 'Chat 1');
        await insertConflictConversation(db, originalTitle: 'Chat 2');
        await insertConflictMessage(
          db,
          conversationId: normalConversation.id,
          originalContent: 'Message 1',
        );

        expect(await handler.getConflictCount(), 3);
      });

      test('SQL-narrowed count agrees with the full conflict lists', () async {
        final conversation = await insertTestConversation(
          db,
          title: 'Normal conversation',
        );
        await insertConflictConversation(db, originalTitle: 'Marked chat');
        await insertConflictMessage(
          db,
          conversationId: conversation.id,
          originalContent: 'Marked message',
        );
        await db
            .into(db.conversations)
            .insert(
              ConversationsCompanion.insert(
                title: '${SyncConflictHandler.conflictPrefix} Legacy chat',
                createdAt: Value(
                  SyncConflictHandler.legacyConflictCreatedBefore.subtract(
                    const Duration(days: 1),
                  ),
                ),
                pendingSync: const Value(true),
              ),
            );
        await db
            .into(db.messages)
            .insert(
              MessagesCompanion.insert(
                conversationId: conversation.id,
                content: '${SyncConflictHandler.conflictPrefix} Legacy message',
                role: MessageRole.user,
                status: MessageStatus.sent,
                createdAt: Value(
                  SyncConflictHandler.legacyConflictCreatedBefore.subtract(
                    const Duration(days: 1),
                  ),
                ),
                pendingSync: const Value(true),
              ),
            );
        await db
            .into(db.conversations)
            .insert(
              ConversationsCompanion.insert(
                title: '${SyncConflictHandler.conflictPrefix} Recent decoy',
                createdAt: Value(
                  SyncConflictHandler.legacyConflictCreatedBefore.add(
                    const Duration(days: 1),
                  ),
                ),
                pendingSync: const Value(true),
              ),
            );
        await insertTestConversation(
          db,
          title: SyncConflictHandler.conflictPrefix,
        );
        await insertTestMessage(
          db,
          conversationId: conversation.id,
          content: SyncConflictHandler.conflictPrefix,
        );

        final conversationConflicts = await handler.getConversationConflicts();
        final messageConflicts = await handler.getMessageConflicts();
        final narrowedCount = await db.runWithInterceptor(
          handler.getConflictCount,
          interceptor: _RequireNarrowedConflictQueryInterceptor(),
        );

        expect(conversationConflicts, hasLength(2));
        expect(messageConflicts, hasLength(2));
        expect(
          narrowedCount,
          conversationConflicts.length + messageConflicts.length,
        );
      });

      test('returns total count', () async {
        final conv = await insertTestConversation(db);

        await insertConflictConversation(db, originalTitle: 'Chat 1');
        await insertConflictConversation(db, originalTitle: 'Chat 2');
        await insertConflictMessage(
          db,
          conversationId: conv.id,
          originalContent: 'Message 1',
        );

        final count = await handler.getConflictCount();
        expect(count, 3);
      });

      test('returns 0 when no conflicts', () async {
        await insertTestConversation(db, title: 'Normal');

        final count = await handler.getConflictCount();
        expect(count, 0);
      });
    });

    group('resolve conflicts', () {
      test(
        'missing conversation conflicts fail instead of reporting success',
        () {
          return expectLater(
            handler.resolveConversationConflict(
              999999,
              ConflictResolution.keepLocal,
            ),
            throwsA(isA<StateError>()),
          );
        },
      );

      test(
        'keepLocal tombstones the source and promotes only the local copy',
        () async {
          final queueManager = SyncQueueManager(db);
          final queuedHandler = SyncConflictHandler(db, queueManager);
          final sourceId = await db
              .into(db.conversations)
              .insert(
                ConversationsCompanion.insert(
                  title: 'Remote title',
                  syncId: const Value('remote-conversation-sync-id'),
                  localRevision: const Value(4),
                ),
              );
          final source = await (db.select(
            db.conversations,
          )..where((row) => row.id.equals(sourceId))).getSingle();
          final conflict = await insertConflictConversation(
            db,
            originalTitle: 'My Chat',
            sourceLocalId: source.id,
            sourceSyncId: source.syncId,
          );

          await queuedHandler.resolveConversationConflict(
            conflict.id,
            ConflictResolution.keepLocal,
          );

          final updated = await (db.select(
            db.conversations,
          )..where((t) => t.id.equals(conflict.id))).getSingle();
          expect(updated.title, 'My Chat');
          expect(updated.pendingSync, isTrue);
          expect(updated.localRevision, conflict.localRevision + 1);
          expect(
            SyncConflictHandler.conflictOriginFromMetadata(
              updated.agentSettings,
            ),
            isNull,
          );
          final tombstonedSource = await (db.select(
            db.conversations,
          )..where((t) => t.id.equals(source.id))).getSingle();
          expect(tombstonedSource.isDeleted, isTrue);
          final visible = await (db.select(
            db.conversations,
          )..where((t) => t.isDeleted.equals(false))).get();
          expect(visible.map((row) => row.id), [conflict.id]);
          final queue = await db.select(db.syncQueue).get();
          expect(queue, hasLength(2));
          expect(queue.map((row) => row.operation).toSet(), {
            SyncOperation.delete,
            SyncOperation.create,
          });
        },
      );

      test(
        'keepLocal finds a conversation source by sync id when the row id is stale',
        () async {
          final queueManager = SyncQueueManager(db);
          final queuedHandler = SyncConflictHandler(db, queueManager);
          final unrelated = await insertTestConversation(
            db,
            title: 'Unrelated rebuilt row',
            syncId: '00000000-0000-4000-8000-000000000001',
          );
          final source = await insertTestConversation(
            db,
            title: 'Remote-backed source',
            syncId: '00000000-0000-4000-8000-000000000002',
          );
          final conflict = await insertConflictConversation(
            db,
            originalTitle: 'Local version',
            sourceLocalId: unrelated.id,
            sourceSyncId: source.syncId,
          );

          await queuedHandler.resolveConversationConflict(
            conflict.id,
            ConflictResolution.keepLocal,
          );

          final promoted = await (db.select(
            db.conversations,
          )..where((row) => row.id.equals(conflict.id))).getSingle();
          expect(promoted.title, 'Local version');
          expect(promoted.pendingSync, isTrue);
          expect(
            SyncConflictHandler.conflictOriginFromMetadata(
              promoted.agentSettings,
            ),
            isNull,
          );
          final tombstonedSource = await (db.select(
            db.conversations,
          )..where((row) => row.id.equals(source.id))).getSingle();
          expect(tombstonedSource.isDeleted, isTrue);
          final preserved = await (db.select(
            db.conversations,
          )..where((row) => row.id.equals(unrelated.id))).getSingle();
          expect(preserved.title, 'Unrelated rebuilt row');
          expect(preserved.isDeleted, isFalse);
          expect(
            await (db.select(
              db.syncQueue,
            )..where((row) => row.entityId.equals(conflict.id))).get(),
            hasLength(1),
          );
        },
      );

      test(
        'keepLocal promotes a conversation when its source marker is stale',
        () async {
          final queueManager = SyncQueueManager(db);
          final queuedHandler = SyncConflictHandler(db, queueManager);
          final unrelated = await insertTestConversation(
            db,
            title: 'Unrelated rebuilt row',
            syncId: '00000000-0000-4000-8000-000000000003',
          );
          final conflict = await insertConflictConversation(
            db,
            originalTitle: 'Preserved local version',
            sourceLocalId: unrelated.id,
            sourceSyncId: '00000000-0000-4000-8000-000000000004',
          );

          await queuedHandler.resolveConversationConflict(
            conflict.id,
            ConflictResolution.keepLocal,
          );

          final promoted = await (db.select(
            db.conversations,
          )..where((row) => row.id.equals(conflict.id))).getSingle();
          expect(promoted.title, 'Preserved local version');
          expect(promoted.pendingSync, isTrue);
          expect(
            SyncConflictHandler.conflictOriginFromMetadata(
              promoted.agentSettings,
            ),
            isNull,
          );
          final preserved = await (db.select(
            db.conversations,
          )..where((row) => row.id.equals(unrelated.id))).getSingle();
          expect(preserved.title, 'Unrelated rebuilt row');
          expect(preserved.isDeleted, isFalse);
          expect(await db.select(db.syncQueue).get(), hasLength(1));
        },
      );

      test(
        'keepLocal promotes a legacy conversation without a marker',
        () async {
          final conflictId = await db
              .into(db.conversations)
              .insert(
                ConversationsCompanion.insert(
                  title: '${SyncConflictHandler.conflictPrefix} Legacy local',
                  createdAt: Value(
                    SyncConflictHandler.legacyConflictCreatedBefore.subtract(
                      const Duration(days: 1),
                    ),
                  ),
                  pendingSync: const Value(true),
                  localRevision: const Value(2),
                ),
              );

          await handler.resolveConversationConflict(
            conflictId,
            ConflictResolution.keepLocal,
          );

          final promoted = await (db.select(
            db.conversations,
          )..where((row) => row.id.equals(conflictId))).getSingle();
          expect(promoted.title, 'Legacy local');
          expect(promoted.pendingSync, isTrue);
          expect(promoted.localRevision, 3);
        },
      );

      test('conversation promotion exposes a typed revision race', () async {
        final conflict = await insertConflictConversation(
          db,
          originalTitle: 'Concurrent edit',
        );

        await expectLater(
          db.runWithInterceptor(
            () => handler.resolveConversationConflict(
              conflict.id,
              ConflictResolution.keepBoth,
            ),
            interceptor: _FailingConflictPromotionInterceptor(
              tableName: 'conversations',
            ),
          ),
          throwsA(
            isA<SyncConflictChangedException>()
                .having(
                  (error) => error.guard,
                  'guard',
                  SyncConflictRevisionGuard.promote,
                )
                .having(
                  (error) => error.expectedRevision,
                  'expectedRevision',
                  conflict.localRevision,
                )
                .having(
                  (error) => error.observedRevision,
                  'observedRevision',
                  conflict.localRevision,
                ),
          ),
        );
      });

      test('keepRemote discards the local conversation copy', () async {
        final conflict = await insertConflictConversation(
          db,
          originalTitle: 'My Chat',
        );

        await handler.resolveConversationConflict(
          conflict.id,
          ConflictResolution.keepRemote,
        );

        final allConversations = await db.select(db.conversations).get();
        expect(allConversations.any((row) => row.id == conflict.id), isFalse);
      });

      test(
        'keepRemote aborts if the conversation revision changes before its transaction',
        () async {
          late Conversation conflict;
          final guardedHandler = SyncConflictHandler(db, null, () async {
            await (db.update(
              db.conversations,
            )..where((row) => row.id.equals(conflict.id))).write(
              ConversationsCompanion(
                title: const Value('Renamed while resolving'),
                localRevision: Value(conflict.localRevision + 1),
              ),
            );
            await insertTestMessage(
              db,
              conversationId: conflict.id,
              content: 'Inserted while resolving',
            );
          });
          conflict = await insertConflictConversation(
            db,
            originalTitle: 'Race',
          );

          await expectLater(
            guardedHandler.resolveConversationConflict(
              conflict.id,
              ConflictResolution.keepRemote,
            ),
            throwsA(
              isA<SyncConflictChangedException>()
                  .having(
                    (error) => error.guard,
                    'guard',
                    SyncConflictRevisionGuard.discardPrecondition,
                  )
                  .having(
                    (error) => error.expectedRevision,
                    'expectedRevision',
                    conflict.localRevision,
                  )
                  .having(
                    (error) => error.observedRevision,
                    'observedRevision',
                    conflict.localRevision + 1,
                  ),
            ),
          );

          final preserved = await (db.select(
            db.conversations,
          )..where((row) => row.id.equals(conflict.id))).getSingle();
          expect(preserved.title, 'Renamed while resolving');
          expect(preserved.localRevision, conflict.localRevision + 1);
          expect(
            await (db.select(
              db.messages,
            )..where((row) => row.conversationId.equals(conflict.id))).get(),
            hasLength(1),
          );
        },
      );

      test(
        'keepRemote removes memories and queues owned by an unsynced conversation copy',
        () async {
          final queueManager = SyncQueueManager(db);
          final queuedHandler = SyncConflictHandler(db, queueManager);
          final conflict = await insertConflictConversation(
            db,
            originalTitle: 'Memory-bearing copy',
          );
          final memoryId = await db
              .into(db.agentMemories)
              .insert(
                AgentMemoriesCompanion.insert(
                  memoryUuid: 'conflict-memory',
                  type: AgentMemoryType.preference,
                  title: 'Conflict memory',
                  summary: 'Must not outlive the discarded conversation.',
                  scope: AgentMemoryScope.conversation,
                  conversationId: Value(conflict.id),
                  localRevision: const Value(1),
                  pendingSync: const Value(true),
                ),
              );
          await queueManager.enqueueAgentMemory(
            agentMemoryId: memoryId,
            operation: SyncOperation.create,
          );

          await queuedHandler.resolveConversationConflict(
            conflict.id,
            ConflictResolution.keepRemote,
          );

          expect(
            await (db.select(
              db.agentMemories,
            )..where((t) => t.id.equals(memoryId))).getSingleOrNull(),
            isNull,
          );
          expect(await db.select(db.syncQueue).get(), isEmpty);
        },
      );

      test('keepBoth labels the promoted local conversation copy', () async {
        final conflict = await insertConflictConversation(
          db,
          originalTitle: 'My Chat',
        );

        await handler.resolveConversationConflict(
          conflict.id,
          ConflictResolution.keepBoth,
        );

        final updated = await (db.select(
          db.conversations,
        )..where((t) => t.id.equals(conflict.id))).getSingle();
        expect(updated.title, 'My Chat (Local Copy)');
        expect(
          SyncConflictHandler.conflictOriginFromMetadata(updated.agentSettings),
          isNull,
        );
      });

      test('merge delegates to keepBoth', () async {
        final conflict = await insertConflictConversation(
          db,
          originalTitle: 'Merged Chat',
        );

        await handler.resolveConversationConflict(
          conflict.id,
          ConflictResolution.merge,
        );

        final updated = await (db.select(
          db.conversations,
        )..where((t) => t.id.equals(conflict.id))).getSingle();
        expect(updated.title, 'Merged Chat (Local Copy)');
      });

      test('keepLocal promotes and queues the local message copy', () async {
        final queueManager = SyncQueueManager(db);
        final queuedHandler = SyncConflictHandler(db, queueManager);
        final conversation = await insertTestConversation(db);
        final sourceId = await db
            .into(db.messages)
            .insert(
              MessagesCompanion.insert(
                conversationId: conversation.id,
                content: 'Remote edit',
                role: MessageRole.user,
                status: MessageStatus.sent,
                syncId: const Value('remote-message-sync-id'),
                localRevision: const Value(3),
              ),
            );
        final source = await (db.select(
          db.messages,
        )..where((row) => row.id.equals(sourceId))).getSingle();
        final conflict = await insertConflictMessage(
          db,
          conversationId: conversation.id,
          originalContent: 'Local edit',
          sourceLocalId: source.id,
          sourceSyncId: source.syncId,
        );

        await queuedHandler.resolveMessageConflict(
          conflict.id,
          ConflictResolution.keepLocal,
        );

        final updated = await (db.select(
          db.messages,
        )..where((t) => t.id.equals(conflict.id))).getSingle();
        expect(updated.content, 'Local edit');
        expect(updated.pendingSync, isTrue);
        expect(updated.localRevision, conflict.localRevision + 1);
        expect(
          SyncConflictHandler.conflictOriginFromMetadata(
            updated.requestMetadata,
          ),
          isNull,
        );
        final tombstonedSource = await (db.select(
          db.messages,
        )..where((t) => t.id.equals(source.id))).getSingle();
        expect(tombstonedSource.isDeleted, isTrue);
        final queue = await db.select(db.syncQueue).get();
        expect(queue, hasLength(2));
        expect(queue.map((row) => row.operation).toSet(), {
          SyncOperation.delete,
          SyncOperation.create,
        });
      });

      test(
        'keepLocal finds a message source by sync id when the row id is stale',
        () async {
          final queueManager = SyncQueueManager(db);
          final queuedHandler = SyncConflictHandler(db, queueManager);
          final conversation = await insertTestConversation(db);
          final unrelated = await insertTestMessage(
            db,
            conversationId: conversation.id,
            content: 'Unrelated rebuilt row',
            syncId: '00000000-0000-4000-8000-000000000011',
          );
          final source = await insertTestMessage(
            db,
            conversationId: conversation.id,
            content: 'Remote-backed source',
            syncId: '00000000-0000-4000-8000-000000000012',
          );
          final conflict = await insertConflictMessage(
            db,
            conversationId: conversation.id,
            originalContent: 'Local message',
            sourceLocalId: unrelated.id,
            sourceSyncId: source.syncId,
          );

          await queuedHandler.resolveMessageConflict(
            conflict.id,
            ConflictResolution.keepLocal,
          );

          final promoted = await (db.select(
            db.messages,
          )..where((row) => row.id.equals(conflict.id))).getSingle();
          expect(promoted.content, 'Local message');
          expect(promoted.pendingSync, isTrue);
          expect(
            SyncConflictHandler.conflictOriginFromMetadata(
              promoted.requestMetadata,
            ),
            isNull,
          );
          final tombstonedSource = await (db.select(
            db.messages,
          )..where((row) => row.id.equals(source.id))).getSingle();
          expect(tombstonedSource.isDeleted, isTrue);
          final preserved = await (db.select(
            db.messages,
          )..where((row) => row.id.equals(unrelated.id))).getSingle();
          expect(preserved.content, 'Unrelated rebuilt row');
          expect(preserved.isDeleted, isFalse);
        },
      );

      test(
        'keepLocal promotes a message when its source marker is stale',
        () async {
          final queueManager = SyncQueueManager(db);
          final queuedHandler = SyncConflictHandler(db, queueManager);
          final conversation = await insertTestConversation(db);
          final unrelated = await insertTestMessage(
            db,
            conversationId: conversation.id,
            content: 'Unrelated rebuilt row',
            syncId: '00000000-0000-4000-8000-000000000013',
          );
          final conflict = await insertConflictMessage(
            db,
            conversationId: conversation.id,
            originalContent: 'Preserved local message',
            sourceLocalId: unrelated.id,
            sourceSyncId: '00000000-0000-4000-8000-000000000014',
          );

          await queuedHandler.resolveMessageConflict(
            conflict.id,
            ConflictResolution.keepLocal,
          );

          final promoted = await (db.select(
            db.messages,
          )..where((row) => row.id.equals(conflict.id))).getSingle();
          expect(promoted.content, 'Preserved local message');
          expect(promoted.pendingSync, isTrue);
          expect(
            SyncConflictHandler.conflictOriginFromMetadata(
              promoted.requestMetadata,
            ),
            isNull,
          );
          final preserved = await (db.select(
            db.messages,
          )..where((row) => row.id.equals(unrelated.id))).getSingle();
          expect(preserved.content, 'Unrelated rebuilt row');
          expect(preserved.isDeleted, isFalse);
          expect(await db.select(db.syncQueue).get(), hasLength(1));
        },
      );

      test('keepLocal promotes a legacy message without a marker', () async {
        final conversation = await insertTestConversation(db);
        final conflictId = await db
            .into(db.messages)
            .insert(
              MessagesCompanion.insert(
                conversationId: conversation.id,
                content: '${SyncConflictHandler.conflictPrefix} Legacy local',
                role: MessageRole.user,
                status: MessageStatus.sent,
                createdAt: Value(
                  SyncConflictHandler.legacyConflictCreatedBefore.subtract(
                    const Duration(days: 1),
                  ),
                ),
                pendingSync: const Value(true),
                localRevision: const Value(2),
              ),
            );

        await handler.resolveMessageConflict(
          conflictId,
          ConflictResolution.keepLocal,
        );

        final promoted = await (db.select(
          db.messages,
        )..where((row) => row.id.equals(conflictId))).getSingle();
        expect(promoted.content, 'Legacy local');
        expect(promoted.pendingSync, isTrue);
        expect(promoted.localRevision, 3);
      });

      test('message promotion exposes a typed revision race', () async {
        final conversation = await insertTestConversation(db);
        final conflict = await insertConflictMessage(
          db,
          conversationId: conversation.id,
          originalContent: 'Concurrent edit',
        );

        await expectLater(
          db.runWithInterceptor(
            () => handler.resolveMessageConflict(
              conflict.id,
              ConflictResolution.keepBoth,
            ),
            interceptor: _FailingConflictPromotionInterceptor(
              tableName: 'messages',
            ),
          ),
          throwsA(
            isA<SyncConflictChangedException>()
                .having(
                  (error) => error.guard,
                  'guard',
                  SyncConflictRevisionGuard.promote,
                )
                .having(
                  (error) => error.expectedRevision,
                  'expectedRevision',
                  conflict.localRevision,
                )
                .having(
                  (error) => error.observedRevision,
                  'observedRevision',
                  conflict.localRevision,
                ),
          ),
        );
      });

      test('keepRemote discards the local message copy', () async {
        final conversation = await insertTestConversation(db);
        final conflict = await insertConflictMessage(
          db,
          conversationId: conversation.id,
          originalContent: 'Local edit',
        );

        await handler.resolveMessageConflict(
          conflict.id,
          ConflictResolution.keepRemote,
        );

        final remaining = await (db.select(
          db.messages,
        )..where((t) => t.id.equals(conflict.id))).getSingleOrNull();
        expect(remaining, isNull);
      });
    });

    group('resolveAllConflicts', () {
      test('resolves all conversation and message conflicts', () async {
        final conv = await insertTestConversation(db);

        await insertConflictConversation(db, originalTitle: 'Chat 1');
        await insertConflictConversation(db, originalTitle: 'Chat 2');
        await insertConflictMessage(
          db,
          conversationId: conv.id,
          originalContent: 'Msg 1',
        );

        final resolved = await handler.resolveAllConflicts(
          ConflictResolution.keepLocal,
        );
        expect(resolved.resolved, 3);
        expect(resolved.failed, 0);

        final remainingCount = await handler.getConflictCount();
        expect(remainingCount, 0);
      });

      test('isolates a failed conflict and resolves the rest', () async {
        await insertConflictConversation(db, originalTitle: 'Fails');
        await insertConflictConversation(db, originalTitle: 'Succeeds 1');
        await insertConflictConversation(db, originalTitle: 'Succeeds 2');

        final result = await db.runWithInterceptor(
          () => handler.resolveAllConflicts(ConflictResolution.keepBoth),
          interceptor: _FailingConflictPromotionInterceptor(
            tableName: 'conversations',
          ),
        );

        expect(result.resolved, 2);
        expect(result.failed, 1);
        expect(result.total, 3);
        expect(await handler.getConflictCount(), 1);
      });

      test(
        'keep all local counts a source conflict consumed by another copy',
        () async {
          final first = await insertConflictConversation(
            db,
            originalTitle: 'First copy',
          );
          final source = await insertConflictConversation(
            db,
            originalTitle: 'Second copy and source',
          );
          await (db.update(
            db.conversations,
          )..where((row) => row.id.equals(first.id))).write(
            ConversationsCompanion(
              agentSettings: Value(
                SyncConflictHandler.markConflictMetadata(
                  null,
                  sourceLocalId: source.id,
                  sourceSyncId: null,
                ),
              ),
            ),
          );

          final result = await handler.resolveAllConflicts(
            ConflictResolution.keepLocal,
          );

          expect(result.resolved, 2);
          expect(result.failed, 0);
          expect(await handler.getConflictCount(), 0);
          final promoted = await (db.select(
            db.conversations,
          )..where((row) => row.id.equals(first.id))).getSingle();
          expect(promoted.title, 'First copy');
          expect(
            await (db.select(
              db.conversations,
            )..where((row) => row.id.equals(source.id))).getSingleOrNull(),
            isNull,
          );
        },
      );

      test(
        'keep all local counts a source message consumed by another copy',
        () async {
          final conversation = await insertTestConversation(db);
          final first = await insertConflictMessage(
            db,
            conversationId: conversation.id,
            originalContent: 'First copy',
          );
          final source = await insertConflictMessage(
            db,
            conversationId: conversation.id,
            originalContent: 'Second copy and source',
          );
          await (db.update(
            db.messages,
          )..where((row) => row.id.equals(first.id))).write(
            MessagesCompanion(
              requestMetadata: Value(
                SyncConflictHandler.markConflictMetadata(
                  null,
                  sourceLocalId: source.id,
                  sourceSyncId: null,
                ),
              ),
            ),
          );

          final result = await handler.resolveAllConflicts(
            ConflictResolution.keepLocal,
          );

          expect(result.resolved, 2);
          expect(result.failed, 0);
          expect(await handler.getConflictCount(), 0);
          final promoted = await (db.select(
            db.messages,
          )..where((row) => row.id.equals(first.id))).getSingle();
          expect(promoted.content, 'First copy');
          expect(
            await (db.select(
              db.messages,
            )..where((row) => row.id.equals(source.id))).getSingleOrNull(),
            isNull,
          );
        },
      );
    });

    group('discardAllConflicts', () {
      test('removes all conflict copies', () async {
        final conv = await insertTestConversation(db);

        final c1 = await insertConflictConversation(
          db,
          originalTitle: 'Chat A',
        );
        final c2 = await insertConflictConversation(
          db,
          originalTitle: 'Chat B',
        );
        await insertConflictMessage(
          db,
          conversationId: conv.id,
          originalContent: 'Msg A',
        );

        final discarded = await handler.discardAllConflicts();
        expect(discarded.resolved, 3);
        expect(discarded.failed, 0);

        // Conflict conversations should be deleted
        final allConvs = await db.select(db.conversations).get();
        expect(allConvs.any((c) => c.id == c1.id), isFalse);
        expect(allConvs.any((c) => c.id == c2.id), isFalse);

        // Original normal conversation should still exist
        expect(allConvs.any((c) => c.id == conv.id), isTrue);

        final count = await handler.getConflictCount();
        expect(count, 0);
      });
    });
  });
}

class _FailingTableSelectInterceptor extends QueryInterceptor {
  _FailingTableSelectInterceptor(this.tableName, this.error);

  final String tableName;
  final Object error;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    if (statement.contains('FROM "$tableName"')) {
      throw error;
    }
    return executor.runSelect(statement, args);
  }
}

class _FailingConflictPromotionInterceptor extends QueryInterceptor {
  _FailingConflictPromotionInterceptor({
    required this.tableName,
    this.entityId,
  });

  final int? entityId;

  final String tableName;
  bool _failed = false;

  @override
  Future<int> runUpdate(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    if (!_failed &&
        statement.contains('UPDATE "$tableName"') &&
        (entityId == null || args[args.length - 2] == entityId) &&
        statement.contains('"local_revision" = ?')) {
      _failed = true;
      return Future.value(0);
    }
    return executor.runUpdate(statement, args);
  }
}

class _RequireNarrowedConflictQueryInterceptor extends QueryInterceptor {
  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    if (statement.contains('FROM "conversations"') &&
        (!statement.contains('"agent_settings" LIKE ?') ||
            !statement.contains('"title" LIKE ?'))) {
      throw StateError('conversation count query was not SQL-narrowed');
    }
    if (statement.contains('FROM "messages"') &&
        (!statement.contains('"request_metadata" LIKE ?') ||
            !statement.contains('"content" LIKE ?'))) {
      throw StateError('message count query was not SQL-narrowed');
    }
    return executor.runSelect(statement, args);
  }
}

class _EditAfterMessageRead extends QueryInterceptor {
  _EditAfterMessageRead(this.id);
  final int id;
  bool edited = false;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final rows = await executor.runSelect(statement, args);
    if (!edited && statement.contains('FROM "messages"') && args.contains(id)) {
      edited = true;
      await executor.runUpdate(
        'UPDATE messages SET local_revision = local_revision + 1 WHERE id = ?',
        [id],
      );
    }
    return rows;
  }
}

class _FailPromotionQueue extends SyncQueueManager {
  _FailPromotionQueue(super.db, this.conflictId, this.fail);
  final int conflictId;
  final bool fail;

  @override
  Future<int> enqueue({
    required String entityType,
    required int entityId,
    String? syncId,
    required SyncOperation operation,
    bool skipIfExists = false,
    bool holdUnidentifiedDelete = false,
    void Function()? requireAuthority,
  }) async {
    final result = await super.enqueue(
      entityType: entityType,
      entityId: entityId,
      syncId: syncId,
      operation: operation,
      skipIfExists: skipIfExists,
      holdUnidentifiedDelete: holdUnidentifiedDelete,
      requireAuthority: requireAuthority,
    );
    if (fail && entityId == conflictId && operation != SyncOperation.delete) {
      throw StateError('forced promotion queue failure');
    }
    return result;
  }
}

class _RefuseMessageDelete extends QueryInterceptor {
  @override
  Future<int> runDelete(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    if (statement.contains('DELETE FROM "messages"')) return Future.value(0);
    return executor.runDelete(statement, args);
  }
}
