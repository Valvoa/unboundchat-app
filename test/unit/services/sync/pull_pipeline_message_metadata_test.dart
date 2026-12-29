// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/settings/data/stats_repository.dart';

import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/services/sync/crypto_isolate.dart'
    as crypto_isolate;
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_settings_provider.dart';
import 'package:unboundchat/services/sync/sync_pipeline/cursor_manager.dart';
import 'package:unboundchat/services/sync/sync_pipeline/pull_pipeline.dart';
import 'package:unboundchat/services/sync/sync_pipeline/sync_state_machine.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../../helpers/fake_supabase_adapter.dart';
import '../../../helpers/fake_sync_server.dart';
import '../../../helpers/mock_services.dart';
import '../../../helpers/test_data_builders.dart';
import '../../../helpers/test_database.dart';

void main() {
  const userId = 'message-metadata-pull-user';
  const conversationSyncId = 'conversation-metadata';
  const messageSyncId = 'message-metadata';
  late LogSettings previousLogSettings;
  final logLines = <String>[];
  final conversationPayload = <String, dynamic>{};
  final payloads = <String, Map<String, dynamic>>{};

  setUpAll(() {
    registerFallbackValue(
      EncryptedSyncData(encryptedContent: 'fallback', nonce: 'fallback'),
    );
    registerFallbackValue(
      SyncCiphertextContext(
        ownerUserId: userId,
        recordType: 'sync_messages',
        recordId: 'fallback',
        revision: 1,
      ),
    );
  });

  late AppDatabase db;
  late FakeSyncServer server;
  late FakeSyncServerClient serverClient;
  late FakeSupabaseAdapter adapter;
  late MockSyncAuthService auth;
  late MockSyncEncryptionService encryption;
  late SyncQueueManager queueManager;
  late SyncStateMachine state;
  late CursorManager cursors;

  PullPipeline buildPipeline({SyncEncryptionService? actualEncryption}) =>
      PullPipeline(
        db: db,
        encryption: actualEncryption ?? encryption,
        auth: auth,
        queueManager: queueManager,
        supabase: adapter,
        cursors: cursors,
        state: state,
      );

  Map<String, dynamic> messagePayload({
    required String content,
    String? requestMetadata,
    bool includeRequestMetadata = true,
  }) {
    return {
      'content': content,
      'thinking_content': null,
      'role': 'assistant',
      'status': 'sent',
      'created_at': DateTime.utc(2026, 7, 27, 12).toIso8601String(),
      if (includeRequestMetadata) 'request_metadata': requestMetadata,
    };
  }

  Future<void> pushMessage(
    String ciphertext,
    Map<String, dynamic> payload, {
    int? baseRevision,
  }) async {
    payloads[ciphertext] = payload;
    final result = await serverClient.push(
      type: SyncEntityType.message,
      batch: [
        EncryptedRow(
          syncId: messageSyncId,
          encryptedContent: ciphertext,
          nonce: 'nonce-$ciphertext',
          parentSyncId: conversationSyncId,
          baseRevision: baseRevision,
        ),
      ],
    );
    expect(result.rejected, isEmpty);
  }

  test(
    'reset keeps remote deletion queued and a full pull cannot restore chats',
    () async {
      await pushMessage(
        'reset-source',
        messagePayload(content: 'private-canary'),
      );
      expect((await buildPipeline().apply()).success, isTrue);
      final chat = (await db.select(db.conversations).get()).single;
      await StatsRepository(db).clearAllData();
      final deletes =
          await (db.select(db.syncQueue)..where(
                (row) =>
                    row.entityType.equals('conversation') &
                    row.entityId.equals(chat.id),
              ))
              .get();
      expect(deletes, hasLength(1));
      expect(deletes.single.operation, SyncOperation.delete);
      expect(deletes.single.syncId, conversationSyncId);
      await db.delete(db.syncState).go();
      expect((await buildPipeline().apply()).success, isTrue);
      final retained = (await db.select(db.conversations).get()).single;
      expect(retained.isDeleted, isTrue);
      expect(retained.pendingSync, isTrue);
      expect(retained.title, isNot(contains('Remote conversation')));
      expect(await db.select(db.messages).get(), isEmpty);
      expect(await db.select(db.syncQueue).get(), isNotEmpty);
      expect(logLines.join('\n'), contains('reason=parent_deleted'));
    },
  );

  test('pull ignores remote UI state and preserves the local draft', () async {
    await pushMessage('initial', {
      ...messagePayload(content: 'Original'),
      'ui_block_state': 'REMOTE-DRAFT',
    });
    expect((await buildPipeline().apply()).success, isTrue);
    final local = (await db.select(db.messages).get()).single;
    expect(local.uiBlockState, isNull);
    await (db.update(db.messages)..where((t) => t.id.equals(local.id))).write(
      const MessagesCompanion(uiBlockState: Value('LOCAL-DRAFT')),
    );
    await pushMessage('updated', {
      ...messagePayload(content: 'Updated'),
      'ui_block_state': 'REMOTE-DRAFT',
    }, baseRevision: 1);
    expect((await buildPipeline().apply()).success, isTrue);
    final updated = (await db.select(db.messages).get()).single;
    expect(updated.content, 'Updated');
    expect(updated.uiBlockState, 'LOCAL-DRAFT');
    payloads['deleted'] = messagePayload(content: '');
    final deleted = await serverClient.push(
      type: SyncEntityType.message,
      batch: [
        EncryptedRow(
          syncId: messageSyncId,
          encryptedContent: 'deleted',
          nonce: 'deleted',
          parentSyncId: conversationSyncId,
          baseRevision: 2,
          isDeleted: true,
        ),
      ],
    );
    expect(deleted.rejected, isEmpty);
    expect((await buildPipeline().apply()).success, isTrue);
    final tombstone = (await db.select(db.messages).get()).single;
    expect(tombstone.isDeleted, isTrue);
    expect(tombstone.uiBlockState, isNull);
  });

  setUp(() async {
    payloads.clear();
    logLines.clear();
    previousLogSettings = AppLogger.instance.settings;
    AppLogger.instance.updateSettings(
      const LogSettings(troubleshootingEnabled: true),
    );
    AppLogger.instance.installSessionSink(logLines.add);
    conversationPayload.clear();
    db = createTestDatabase();
    server = FakeSyncServer.entitled();
    serverClient = server.newClient(userId: userId);
    adapter = FakeSupabaseAdapter(serverClient, userEmail: '$userId@test.com');
    adapter.beforeSyncChangeHorizon = () async {
      throw FakeRpcUnavailableException('get_sync_change_horizon missing');
    };
    auth = MockSyncAuthService();
    when(() => auth.userId).thenReturn(userId);
    encryption = MockSyncEncryptionService();
    when(
      () =>
          encryption.decryptConversation(any(), context: any(named: 'context')),
    ).thenAnswer(
      (_) async => {
        ...conversationPayload,
        'title': 'Remote conversation',
        'is_agentic': true,
        'is_bookmarked': false,
      },
    );
    when(
      () => encryption.decryptMessage(any(), context: any(named: 'context')),
    ).thenAnswer((invocation) async {
      final encrypted =
          invocation.positionalArguments.first as EncryptedSyncData;
      return payloads[encrypted.encryptedContent] ??
          fail('Unexpected ciphertext ${encrypted.encryptedContent}');
    });
    queueManager = SyncQueueManager(db);
    state = SyncStateMachine(SentryService(analytics: AnalyticsService()));
    cursors = CursorManager(db);

    final conversationResult = await serverClient.push(
      type: SyncEntityType.conversation,
      batch: [
        EncryptedRow(
          syncId: conversationSyncId,
          encryptedContent: 'cipher-conversation',
          nonce: 'nonce-conversation',
        ),
      ],
    );
    expect(conversationResult.rejected, isEmpty);
  });

  tearDown(() async {
    AppLogger.instance.clearSessionSink();
    AppLogger.instance.updateSettings(previousLogSettings);
    state.dispose();
    await (adapter.auth as dynamic).dispose();
    await db.close();
  });

  test(
    'authenticated old cloud binding is stripped by the real pull serializer',
    () async {
      final storage = MockSecureStorageService();
      when(() => storage.write(any(), any())).thenAnswer((_) async {});
      when(() => storage.delete(any())).thenAnswer((_) async {});
      when(() => storage.read(any())).thenAnswer((_) async => null);
      final cryptoProvider =
          NotifierProvider<SyncEncryptionService, SyncEncryptionState>(
            () => SyncEncryptionService(
              secureStorage: storage,
              argon2idParameters: const crypto_isolate.Argon2idParameters(
                memoryKiB: 64,
                iterations: 1,
                parallelism: 1,
              ),
            ),
          );
      final cryptoContainer = ProviderContainer();
      addTearDown(cryptoContainer.dispose);
      final realEncryption = cryptoContainer.read(cryptoProvider.notifier);
      await realEncryption.initializeWithPassphrase(
        'portable-pull-fixture',
        realEncryption.generateSalt(),
      );
      realEncryption.setArgon2idWritesEnabled(true);
      realEncryption.setAadWritesEnabled(true);
      final conversationContext = SyncCiphertextContext(
        ownerUserId: userId,
        recordType: 'sync_conversations',
        recordId: conversationSyncId,
        revision: 2,
      );
      final conversation = await realEncryption.encryptConversation(
        buildTestConversation(title: 'Authenticated portable history'),
        context: conversationContext,
      );
      final conversationPush = await serverClient.push(
        type: SyncEntityType.conversation,
        batch: [
          EncryptedRow(
            syncId: conversationSyncId,
            encryptedContent: conversation.encryptedContent,
            nonce: conversation.nonce,
            baseRevision: 1,
          ),
        ],
      );
      expect(conversationPush.rejected, isEmpty);
      const original =
          '{"hermesTransferBinding":{"grant":"other-device"},"ordinary":null,"nested":{"hermesTransferBinding":3}}';
      final messageContext = SyncCiphertextContext(
        ownerUserId: userId,
        recordType: 'sync_messages',
        recordId: messageSyncId,
        revision: 1,
      );
      // Simulate already-published older ciphertext, not the sanitized new encoder.
      final message = await realEncryption.encryptJson(
        messagePayload(
          content: 'preserved authenticated history',
          requestMetadata: original,
        ),
        context: messageContext,
      );
      expect(
        (await realEncryption.decryptJson(
          message,
          context: messageContext,
        ))['request_metadata'],
        original,
      );
      final messagePush = await serverClient.push(
        type: SyncEntityType.message,
        batch: [
          EncryptedRow(
            syncId: messageSyncId,
            encryptedContent: message.encryptedContent,
            nonce: message.nonce,
            parentSyncId: conversationSyncId,
          ),
        ],
      );
      expect(messagePush.rejected, isEmpty);
      final result = await buildPipeline(
        actualEncryption: realEncryption,
      ).apply();
      expect(result.success, isTrue, reason: result.error);
      final local = (await db.select(db.messages).get()).single;
      expect(local.syncId, messageSyncId);
      expect(local.content, 'preserved authenticated history');
      expect(
        local.requestMetadata,
        '{"ordinary":null,"nested":{"hermesTransferBinding":3}}',
      );
      final parent = (await db.select(db.conversations).get()).single;
      expect(parent.syncId, conversationSyncId);
      expect(parent.title, 'Authenticated portable history');
      expect(local.conversationId, parent.id);
    },
  );

  Future<void> pushConversationUpdate(String ciphertext, int base) async {
    final pushed = await serverClient.push(
      type: SyncEntityType.conversation,
      batch: [
        EncryptedRow(
          syncId: conversationSyncId,
          encryptedContent: ciphertext,
          nonce: 'nonce-$ciphertext',
          baseRevision: base,
        ),
      ],
    );
    expect(pushed.rejected, isEmpty);
  }

  Future<int> insertPersona({
    String name = 'Renamed test persona',
    String? syncId = 'persona-stable-id',
    bool isDeleted = false,
  }) => db
      .into(db.systemPrompts)
      .insert(
        SystemPromptsCompanion.insert(
          name: name,
          content: 'Test persona',
          syncId: Value(syncId),
          isDeleted: Value(isDeleted),
        ),
      );

  for (final update in [false, true]) {
    for (final scenario in [
      'renamed',
      'deleted',
      'deleted_name',
      'shadowed',
      'legacy',
      'ambiguous',
      'fallback',
      'absent',
    ]) {
      test(
        'persona $scenario resolves safely on ${update ? 'update' : 'create'}',
        () async {
          final personaId = await insertPersona(
            isDeleted: scenario.startsWith('deleted') || scenario == 'shadowed',
          );
          // A live persona that shares the name but not the identity.
          if (scenario == 'shadowed' || scenario == 'ambiguous') {
            await insertPersona(syncId: 'persona-other-id');
          }
          if (update) {
            final first = await buildPipeline().apply();
            expect(first.success, isTrue, reason: first.error);
            await pushConversationUpdate('cipher-update', 1);
          }
          final byName = scenario == 'legacy' || scenario == 'ambiguous';
          conversationPayload.addAll({
            if (!byName && scenario != 'absent')
              'system_prompt_sync_id': scenario == 'fallback'
                  ? 'unknown-persona-id'
                  : 'persona-stable-id',
            if (scenario == 'renamed') 'system_prompt_name': 'Researcher',
            if (scenario != 'renamed' && scenario != 'absent')
              'system_prompt_name': 'Renamed test persona',
          });
          logLines.clear();
          final result = await buildPipeline().apply();
          expect(result.success, isTrue, reason: result.error);
          final locals = await db.select(db.conversations).get();
          final linked = scenario == 'renamed' || scenario == 'legacy';
          if (scenario == 'fallback') {
            expect(result.isDegraded, isTrue);
            expect(result.quarantined.single.step, 'deferred_parent');
            if (update) {
              expect(locals.single.localRevision, 1);
              expect(locals.single.systemPromptId, isNull);
            } else {
              expect(locals, isEmpty);
              expect(await cursors.getLastSync('conversation'), isNull);
            }
          } else {
            expect(result.isDegraded, isFalse);
            expect(locals.single.systemPromptId, linked ? personaId : isNull);
          }
          final resolutionLogs = logLines
              .where((line) => line.contains('relation=system_prompt'))
              .toList();
          if (scenario == 'absent' || (scenario == 'legacy' && update)) {
            expect(resolutionLogs, isEmpty);
          } else {
            expect(resolutionLogs, hasLength(1));
            expect(
              resolutionLogs.single,
              contains(
                linked
                    ? LogEvents.syncParentResolutionTrace.id
                    : LogEvents.syncParentResolutionDegraded.id,
              ),
            );
            expect(
              resolutionLogs.single,
              contains('matchedBy=${byName ? 'name' : 'sync_id'}'),
            );
            if (!linked) {
              expect(
                resolutionLogs.single,
                contains(
                  'reason=${scenario == 'ambiguous'
                      ? 'parent_ambiguous'
                      : scenario == 'fallback'
                      ? 'parent_missing'
                      : 'parent_deleted'}',
                ),
              );
            }
          }
          if (scenario == 'fallback') {
            final imported = await insertPersona(syncId: 'unknown-persona-id');
            final retried = await buildPipeline().apply();
            expect(retried.isDegraded, isFalse);
            expect(
              (await db.select(db.conversations).get()).single.systemPromptId,
              imported,
            );
          }
        },
      );
    }
  }

  test('an explicit null persona clears the link on another device', () async {
    final personaId = await insertPersona();
    conversationPayload['system_prompt_sync_id'] = 'persona-stable-id';
    final first = await buildPipeline().apply();
    expect(first.success, isTrue, reason: first.error);
    expect(
      (await db.select(db.conversations).get()).single.systemPromptId,
      personaId,
    );

    await pushConversationUpdate('cipher-cleared', 1);
    conversationPayload
      ..clear()
      ..['system_prompt_sync_id'] = null;
    final cleared = await buildPipeline().apply();

    expect(cleared.success, isTrue, reason: cleared.error);
    expect(
      (await db.select(db.conversations).get()).single.systemPromptId,
      isNull,
    );
  });

  for (final legacyNullName in [false, true]) {
    test('an old-client update ${legacyNullName ? 'with a null name ' : ''}'
        'leaves the persona link unchanged', () async {
      final personaId = await insertPersona();
      conversationPayload['system_prompt_sync_id'] = 'persona-stable-id';
      final first = await buildPipeline().apply();
      expect(first.success, isTrue, reason: first.error);

      await pushConversationUpdate('cipher-legacy', 1);
      conversationPayload.clear();
      // Clients before persona sync ids always sent the name key.
      if (legacyNullName) conversationPayload['system_prompt_name'] = null;
      final updated = await buildPipeline().apply();

      expect(updated.success, isTrue, reason: updated.error);
      expect(
        (await db.select(db.conversations).get()).single.systemPromptId,
        personaId,
      );
    });
  }

  test(
    'an attempted-create echo matches after a local persona rename',
    () async {
      final createdAt = DateTime.utc(2026, 7, 27, 9);
      conversationPayload.addAll({
        'created_at': createdAt.toIso8601String(),
        'updated_at': createdAt.toIso8601String(),
        'system_prompt_sync_id': 'persona-stable-id',
        'system_prompt_name': 'Renamed test persona',
      });
      final personaId = await insertPersona();
      final first = await buildPipeline().apply();
      expect(first.success, isTrue, reason: first.error);
      final local = (await db.select(db.conversations).get()).single;
      expect(local.systemPromptId, personaId);

      // The persona was renamed here after the create was sent; the echo
      // still carries the old name under the same identity.
      await (db.update(db.systemPrompts)..where((p) => p.id.equals(personaId)))
          .write(const SystemPromptsCompanion(name: Value('Researcher')));
      await (db.update(db.conversations)..where((c) => c.id.equals(local.id)))
          .write(const ConversationsCompanion(pendingSync: Value(true)));
      await insertTestSyncQueueItem(
        db,
        entityType: 'conversation',
        entityId: local.id,
        syncId: local.syncId,
        operation: SyncOperation.create,
        lastAttempt: DateTime.utc(2026, 7, 27, 8),
        hasAttemptedWrite: true,
      );
      await pushConversationUpdate('cipher-echo', 1);

      final result = await buildPipeline().apply();

      expect(result.success, isTrue, reason: result.error);
      final reconciled = (await db.select(db.conversations).get()).single;
      expect(reconciled.localRevision, 2);
      expect(reconciled.pendingSync, isFalse);
      expect(reconciled.systemPromptId, personaId);
    },
  );

  test(
    'create sets metadata, absent update preserves it, and present update overwrites',
    () async {
      await pushMessage(
        'cipher-create',
        messagePayload(
          content: 'Created',
          requestMetadata: '{"agentRunSyncId":"run-created"}',
        ),
      );

      final createResult = await buildPipeline().apply();
      expect(createResult.success, isTrue, reason: createResult.error);
      var local = (await db.select(db.messages).get()).single;
      expect(local.requestMetadata, '{"agentRunSyncId":"run-created"}');

      await (db.update(
        db.messages,
      )..where((row) => row.id.equals(local.id))).write(
        const MessagesCompanion(
          requestMetadata: Value('{"localOnly":"preserve"}'),
        ),
      );
      await pushMessage(
        'cipher-update-absent',
        messagePayload(
          content: 'Updated without metadata',
          includeRequestMetadata: false,
        ),
        baseRevision: 1,
      );

      final absentResult = await buildPipeline().apply();
      expect(absentResult.success, isTrue, reason: absentResult.error);
      local = (await db.select(db.messages).get()).single;
      expect(local.content, 'Updated without metadata');
      expect(local.requestMetadata, '{"localOnly":"preserve"}');

      await pushMessage(
        'cipher-update-present',
        messagePayload(
          content: 'Updated with metadata',
          requestMetadata: '{"agentRunSyncId":"run-overwritten"}',
        ),
        baseRevision: 2,
      );

      final presentResult = await buildPipeline().apply();
      expect(presentResult.success, isTrue, reason: presentResult.error);
      local = (await db.select(db.messages).get()).single;
      expect(local.content, 'Updated with metadata');
      expect(local.requestMetadata, '{"agentRunSyncId":"run-overwritten"}');
    },
  );
}
