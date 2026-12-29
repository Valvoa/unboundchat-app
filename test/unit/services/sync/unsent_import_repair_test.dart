// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/migrations/migration_v58.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/data/repositories/tool_data_repository.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/battery/battery_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/sync/runtime_v2_sync_service.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_health_monitor.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_pipeline/cursor_manager.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';
import 'package:unboundchat/services/sync/sync_service.dart';

import '../../../helpers/fake_supabase_adapter.dart';
import '../../../helpers/fake_sync_server.dart';
import '../../../helpers/mock_services.dart';
import '../../../helpers/sync_fixtures.dart';
import '../../../helpers/test_data_builders.dart';

const _userId = 'imported-account';
final _identity = LocalDataIdentity.authenticated(_userId);

/// One installation of the account: its database, sync and what it uploaded.
class _Device {
  _Device(this.db, this.adapter, this.queue, this.service, this.server) {
    adapter.onUpsertPayload = (table, rows) {
      if (!table.startsWith('sync_')) return;
      final type = SyncEntityType.values
          .where((type) => type.tableName == table)
          .single;
      for (final row in rows) {
        // sync_enforce_create_base_revision: a first write has base -1.
        if (type != SyncEntityType.costEvent &&
            row['base_revision'] != -1 &&
            server.findRow(
                  userId: _userId,
                  type: type,
                  syncId: row['sync_id'] as String,
                ) ==
                null) {
          refused.add(table);
          throw const PostgrestException(
            message: 'SYNC_REVISION_CONFLICT',
            code: 'PT409',
          );
        }
        sent.add((table: table, row: row));
      }
    };
  }

  final AppDatabase db;
  final FakeSupabaseAdapter adapter;
  final SyncQueueManager queue;
  final SyncService service;
  final FakeSyncServer server;
  final sent = <({String table, Map<String, dynamic> row})>[];
  final refused = <String>[];

  late final chats = ConversationRepositoryImpl(db, queue);

  Iterable<Map<String, dynamic>> sentTo(String table) => [
    for (final upload in sent)
      if (upload.table == table) upload.row,
  ];

  Future<Conversation> chat(int id) => (db.select(
    db.conversations,
  )..where((row) => row.id.equals(id))).getSingle();

  Future<Conversation> chatBySyncId(String syncId) => (db.select(
    db.conversations,
  )..where((row) => row.syncId.equals(syncId))).getSingle();

  Future<void> cycle({
    SyncStatusReason reason = SyncStatusReason.complete,
  }) async {
    final result = await service.sync();
    expect(service.currentStatus.reason, reason, reason: result.error);
    expect(result.success, reason != SyncStatusReason.pendingRetry);
  }
}

/// Rows a Guest import of 1.5.249 reported as synced without sending them:
/// neither a sync id nor a pending flag.
void main() {
  late FakeSyncServer server;
  late Directory root;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    server = FakeSyncServer.entitled();
    root = await Directory.systemTemp.createTemp('unsent_import_repair_');
    addTearDown(() => root.delete(recursive: true));
  });

  Future<_Device> openDevice({File? file, bool confirmed = true}) async {
    final db = AppDatabase.forTesting(
      file == null ? NativeDatabase.memory() : NativeDatabase(file),
      localDataIdentity: _identity,
    );
    final adapter = FakeSupabaseAdapter(
      server.newClient(userId: _userId),
      userEmail: '$_userId@test.com',
    );
    final auth = MockSyncAuthService();
    when(() => auth.userId).thenReturn(_userId);
    when(() => auth.userEmail).thenReturn('$_userId@test.com');
    when(() => auth.isAuthenticated).thenReturn(true);
    when(() => auth.authStateStream).thenAnswer((_) => const Stream.empty());
    when(
      auth.getCloudAccountState,
    ).thenAnswer((_) async => SyncCloudAccountState.current);
    when(auth.resetFailedDecryptionAttempts).thenAnswer((_) async {});
    when(auth.ensureValidToken).thenAnswer((_) async => true);
    when(auth.ensureCurrentResetGeneration).thenAnswer((_) async => true);
    when(auth.getStoredResetGeneration).thenAnswer((_) async => 0);
    when(auth.bootstrapCiphertextSession).thenAnswer((_) async => true);
    when(auth.isArgon2idSyncWriteEnabled).thenAnswer((_) async => false);
    when(auth.getVerifier).thenAnswer((_) async => null);
    for (final begin in [
      auth.beginArgon2idSyncCiphertextMigration,
      auth.beginAadSyncCiphertextMigration,
    ]) {
      when(
        begin,
      ).thenAnswer((_) async => SyncCiphertextMigrationDisposition.disabled);
    }
    final guard = SyncIdentityGuard(
      identity: _identity,
      currentSupabaseUserId: () => _userId,
      syncConfirmationRequired: !confirmed,
    );
    final consent = MockSecureStorageService();
    when(() => consent.read('sync_enabled')).thenAnswer((_) async => 'true');
    final encryption = await initTestEncryption();
    final queue = SyncQueueManager(db);
    final service = SyncService(
      db: db,
      consentStorage: consent,
      encryption: encryption,
      auth: auth,
      queueManager: queue,
      batteryService: BatteryService(),
      healthMonitor: SyncHealthMonitor(),
      sentry: SentryService(analytics: AnalyticsService()),
      supabase: adapter,
      ownershipGuard: guard,
      runtimeV2Sync: RuntimeV2SyncService(
        db: db,
        encryption: encryption,
        supabase: adapter,
        ownershipGuard: guard,
        cursors: CursorManager(db),
        storedResetGeneration: () async => 0,
        blobStore: adapter.createPresignedS3BlobStore(),
      ),
    );
    addTearDown(() async {
      await service.unsubscribeFromRealtime();
      await (adapter.auth as dynamic).dispose();
      await db.close();
    });
    return _Device(db, adapter, queue, service, server);
  }

  String key(String name) => localDataPreferenceKey(_identity, name);

  Future<void> saveChoice([String choice = 'import_completed']) async =>
      (await SharedPreferences.getInstance()).setString(
        key('legacy_guest_workspace_choice_v1'),
        choice,
      );

  Future<Object?> doneMarker() async => (await SharedPreferences.getInstance())
      .get(key('unsent_import_repair_v1'));

  int cloudRows(SyncEntityType type) =>
      server.rowCount(userId: _userId, type: type);

  /// Creation times are compared in seconds, so every chat gets its own [day].
  Future<void> setCreated(_Device device, String table, int id, int day) =>
      device.db.customStatement(
        'UPDATE $table SET created_at = ? WHERE id = ?',
        [DateTime.utc(2026, 5, day).millisecondsSinceEpoch ~/ 1000, id],
      );

  Future<Conversation> addChat(
    _Device device,
    int day, {
    int? folderId,
    int? projectId,
    bool withMessage = true,
  }) async {
    final chat = await insertTestConversation(
      device.db,
      title: 'Chat $day',
      folderId: folderId,
    );
    await setCreated(device, 'conversations', chat.id, day);
    if (projectId != null) {
      await (device.db.update(device.db.conversations)
            ..where((row) => row.id.equals(chat.id)))
          .write(ConversationsCompanion(projectId: Value(projectId)));
    }
    if (withMessage) {
      await insertTestMessage(device.db, conversationId: chat.id);
    }
    return device.chat(chat.id);
  }

  Future<Folder> addFolder(_Device device, int day) async {
    final folder = await insertTestFolder(device.db, name: 'Folder $day');
    await setCreated(device, 'folders', folder.id, day);
    return folder;
  }

  Future<int> addMemory(
    _Device device, {
    int? chatId,
    int? projectId,
    String summary = 'Summary',
  }) => device.db
      .into(device.db.agentMemories)
      .insert(
        AgentMemoriesCompanion.insert(
          memoryUuid: 'memory-$chatId-$projectId-$summary',
          type: AgentMemoryType.memory,
          title: 'Memory',
          summary: summary,
          scope: chatId != null
              ? AgentMemoryScope.conversation
              : projectId != null
              ? AgentMemoryScope.project
              : AgentMemoryScope.global,
          conversationId: Value(chatId),
          projectId: Value(projectId),
        ),
      );

  /// Marks a row as an edit by the person does and queues it.
  Future<void> edit(
    _Device device,
    String entityType,
    int id, {
    SyncOperation operation = SyncOperation.create,
  }) async {
    final table = switch (entityType) {
      'agent_memory' => 'agent_memories',
      'tool_data' => entityType,
      _ => '${entityType}s',
    };
    await device.db.customStatement(
      'UPDATE $table SET pending_sync = 1, '
      'local_revision = local_revision + 1 WHERE id = ?',
      [id],
    );
    await device.queue.enqueue(
      entityType: entityType,
      entityId: id,
      operation: operation,
    );
  }

  /// Sends a chat the way a new message in it does.
  Future<Conversation> sendChat(_Device device, Conversation chat) async {
    final message = await insertTestMessage(
      device.db,
      conversationId: chat.id,
      content: 'Later message',
    );
    await edit(device, 'conversation', chat.id);
    await edit(device, 'message', message.id);
    await device.cycle();
    final sent = await device.chat(chat.id);
    expect(sent.syncId, isNotNull);
    return sent;
  }

  Future<void> expectNothingWaits(_Device device) async {
    expect(await device.db.select(device.db.syncQueue).get(), isEmpty);
    expect(await device.queue.getPendingCount(), 0);
  }

  Future<void> ageAttempts(_Device device) => device.db
      .update(device.db.syncQueue)
      .write(
        SyncQueueCompanion(
          lastAttempt: Value(DateTime.now().subtract(const Duration(hours: 1))),
        ),
      );

  for (final state in ['', ' after a later message', ' with old entries']) {
    test('everything 1.5.249 left behind$state arrives once', () async {
      final phone = await openDevice();
      final folder = await addFolder(phone, 1);
      final chat = await addChat(phone, 2, folderId: folder.id);
      final tool = await insertTestToolData(phone.db, conversationId: chat.id);
      final memory = await addMemory(phone, chatId: chat.id);
      final later = state == ' after a later message';
      if (later) {
        await sendChat(phone, chat);
        expect(cloudRows(SyncEntityType.message), 1);
      }
      if (state == ' with old entries') {
        final message = (await phone.db.select(phone.db.messages).get()).single;
        for (final (type, id) in [
          ('folder', folder.id),
          ('conversation', chat.id),
          ('message', message.id),
          ('tool_data', tool.id),
          ('agent_memory', memory),
        ]) {
          await insertTestSyncQueueItem(
            phone.db,
            entityType: type,
            entityId: id,
          );
        }
      }
      expect(cloudRows(SyncEntityType.folder), 0);
      await saveChoice(
        later ? 'automatic_import_completed' : 'import_completed',
      );
      final log = <String>[];
      AppLogger.instance.installSessionSink(log.add);
      addTearDown(AppLogger.instance.clearSessionSink);

      await phone.cycle();

      expect(cloudRows(SyncEntityType.folder), 1);
      expect(cloudRows(SyncEntityType.conversation), 1);
      expect(cloudRows(SyncEntityType.message), later ? 2 : 1);
      expect(cloudRows(SyncEntityType.toolData), 1);
      expect(cloudRows(SyncEntityType.agentMemory), 1);
      await expectNothingWaits(phone);
      expect(await doneMarker(), isTrue);
      expect(
        log.where((line) => line.contains('action=repair_unsent_import')),
        [allOf(contains('count=5'), contains('skipped=0'))],
      );

      phone.sent.clear();
      await phone.cycle();
      expect(phone.sent, isEmpty);
    });
  }

  test('a chat deleted on another device goes and stays gone', () async {
    final phone = await openDevice();
    final tablet = await openDevice();
    final chat = await sendChat(phone, await addChat(phone, 1));
    await insertTestToolData(phone.db, conversationId: chat.id);
    await addMemory(phone, chatId: chat.id);
    await tablet.cycle();
    await tablet.chats.deleteConversation(
      (await tablet.chatBySyncId(chat.syncId!)).id,
    );
    await tablet.cycle();
    final messagesInCloud = cloudRows(SyncEntityType.message);
    await saveChoice();
    phone.sent.clear();

    await phone.cycle();

    expect(phone.sent, isEmpty);
    expect(
      (await phone.db.select(phone.db.conversations).get()).where(
        (row) => !row.isDeleted,
      ),
      isEmpty,
    );
    expect(cloudRows(SyncEntityType.conversation), 1);
    expect(cloudRows(SyncEntityType.message), messagesInCloud);
    expect(cloudRows(SyncEntityType.toolData), 0);
    expect(cloudRows(SyncEntityType.agentMemory), 0);
    await expectNothingWaits(phone);
    expect(await doneMarker(), isTrue);
  });

  test('restored copies of cloud chats stay local, an unknown chat goes '
      'up', () async {
    final tablet = await openDevice();
    await sendChat(tablet, await addChat(tablet, 1));
    final deleted = await sendChat(tablet, await addChat(tablet, 2));
    await tablet.chats.deleteConversation(deleted.id);
    await tablet.cycle();

    final phone = await openDevice();
    final copies = [await addChat(phone, 1), await addChat(phone, 2)];
    for (final copy in copies) {
      await insertTestToolData(phone.db, conversationId: copy.id);
      await addMemory(phone, chatId: copy.id);
    }
    final unknown = await addChat(phone, 3);
    // An answer that is still being written waits for its own end.
    await insertTestMessage(
      phone.db,
      conversationId: unknown.id,
      role: MessageRole.assistant,
      status: MessageStatus.streaming,
    );
    final hermes = await addChat(phone, 4);
    await (phone.db.update(
      phone.db.conversations,
    )..where((row) => row.id.equals(hermes.id))).write(
      const ConversationsCompanion(kind: Value(ConversationKind.hermesRelay)),
    );
    await saveChoice();

    await phone.cycle();

    expect(phone.sentTo('sync_conversations'), hasLength(1));
    expect(phone.sentTo('sync_messages'), hasLength(1));
    expect(phone.sentTo('sync_tool_data'), isEmpty);
    expect(phone.sentTo('sync_agent_memories'), isEmpty);
    expect((await phone.chat(unknown.id)).syncId, isNotNull);
    for (final kept in [...copies, hermes]) {
      final chat = await phone.chat(kept.id);
      expect(chat.syncId, isNull);
      expect(chat.pendingSync, isFalse);
      expect(chat.isDeleted, isFalse);
    }
    await expectNothingWaits(phone);
    expect(await doneMarker(), isTrue);
  });

  for (final (answer, choice, confirmed) in [
    ('Keep separate', 'keep_guest_only', true),
    ('Keep Local', 'import_completed', false),
    ('no saved choice', null, true),
  ]) {
    test('"$answer" sends nothing', () async {
      final phone = await openDevice(confirmed: confirmed);
      await addChat(phone, 1);
      if (choice != null) await saveChoice(choice);

      if (confirmed) {
        await phone.cycle();
      } else {
        expect(
          (await phone.service.sync()).error,
          'LOCAL_DATA_OWNERSHIP_REJECTED:explicitConfirmationRequired',
        );
      }

      expect(phone.sent, isEmpty);
      expect(cloudRows(SyncEntityType.conversation), 0);
      expect(await doneMarker(), isNull);
    });
  }

  for (final urgentRelease in [true, false]) {
    test('the repair runs once on the way to the next version '
        '(urgent release in between: $urgentRelease)', () async {
      final file = File(p.join(root.path, 'account.db'));
      final old = await openDevice(file: file);
      final chat = await addChat(old, 1);
      await old.db.close();
      await saveChoice();

      if (urgentRelease) {
        final urgent = await openDevice(file: file);
        await urgent.cycle();
        expect(cloudRows(SyncEntityType.conversation), 1);
        // Restored from a backup before the next update.
        await addChat(urgent, 2);
        await urgent.db.close();
      }
      final next = await openDevice(file: file);
      await next.cycle();

      expect(cloudRows(SyncEntityType.conversation), 1);
      expect(cloudRows(SyncEntityType.message), 1);
      expect(
        next.sentTo('sync_conversations'),
        hasLength(urgentRelease ? 0 : 1),
      );
      expect((await next.chat(chat.id)).syncId, isNotNull);
      expect(await doneMarker(), isTrue);
      await expectNothingWaits(next);
    });
  }

  test('an unreadable deleted cloud chat stops the repair until it can be '
      'read', () async {
    final phone = await openDevice();
    final deleted = await sendChat(phone, await addChat(phone, 1));
    await phone.chats.deleteConversation(deleted.id);
    await phone.cycle();
    // Only the repair reads the deleted chat again after this one.
    await phone.cycle();
    final unsent = await addChat(phone, 2);
    await saveChoice();
    final stored = server.findRow(
      userId: _userId,
      type: SyncEntityType.conversation,
      syncId: deleted.syncId!,
    )!;
    void rewrite(String content) => server
        .newClient(userId: _userId)
        .rewriteCiphertext(
          type: SyncEntityType.conversation,
          syncId: stored.syncId,
          expectedRevision: stored.revision,
          encryptedContent: content,
          nonce: stored.nonce,
        );
    rewrite('AAAA${stored.encryptedContent.substring(4)}');
    phone.sent.clear();
    final log = <String>[];
    AppLogger.instance.installSessionSink(log.add);
    addTearDown(AppLogger.instance.clearSessionSink);

    await phone.cycle(reason: SyncStatusReason.quarantinedItems);

    expect(phone.sent, isEmpty);
    expect((await phone.chat(unsent.id)).pendingSync, isFalse);
    await expectNothingWaits(phone);
    expect(await doneMarker(), isNull);
    expect(log.where((line) => line.contains('action=repair_unsent_import')), [
      contains('sync.queue_maintenance.failed'),
    ]);

    rewrite(stored.encryptedContent);
    await phone.cycle();
    expect((await phone.chat(unsent.id)).syncId, isNotNull);
    expect(await doneMarker(), isTrue);
  });

  test('a cloud chat that waits for its persona stops the repair', () async {
    Future<int> addPersona(_Device device) => device.db
        .into(device.db.systemPrompts)
        .insert(
          SystemPromptsCompanion.insert(
            name: 'Persona',
            content: 'Body',
            syncId: const Value('persona-id'),
          ),
        );
    final tablet = await openDevice();
    final chat = await addChat(tablet, 1);
    await tablet.db.customStatement(
      'UPDATE conversations SET system_prompt_id = ?',
      [await addPersona(tablet)],
    );
    await sendChat(tablet, chat);

    final phone = await openDevice();
    final copy = await addChat(phone, 1);
    await saveChoice();
    expect((await phone.service.sync()).success, isTrue);

    expect(phone.sent, isEmpty);
    await expectNothingWaits(phone);
    expect(await doneMarker(), isNull);

    await addPersona(phone);
    await phone.cycle();

    expect(phone.sent, isEmpty);
    expect((await phone.chat(copy.id)).syncId, isNull);
    expect(await phone.db.select(phone.db.conversations).get(), hasLength(2));
    expect(cloudRows(SyncEntityType.conversation), 1);
    expect(await doneMarker(), isTrue);
  });

  test('a tool record and a memory edited while unsent are sent once as a '
      'create', () async {
    final phone = await openDevice();
    final chat = await addChat(phone, 1);
    final tool = await insertTestToolData(phone.db, conversationId: chat.id);
    final memory = await addMemory(phone, chatId: chat.id);
    await ToolDataRepository(
      phone.db,
      phone.queue,
    ).updateRecord(tool.id, {'key': 'edited'});
    await edit(phone, 'agent_memory', memory, operation: SyncOperation.update);
    for (final entry in await phone.db.select(phone.db.syncQueue).get()) {
      expect(entry.operation, SyncOperation.update);
      expect(entry.baseRevision, 0);
    }
    await saveChoice();

    await phone.cycle();

    for (final table in ['sync_tool_data', 'sync_agent_memories']) {
      final row = phone.sentTo(table).single;
      expect(row['base_revision'], -1, reason: table);
      expect(row['revision'], 1, reason: table);
    }
    await expectNothingWaits(phone);
    phone.sent.clear();
    await phone.cycle();
    expect(phone.sent, isEmpty);
  });

  Future<AgentMemory> memoryOf(_Device device, int id) => (device.db.select(
    device.db.agentMemories,
  )..where((row) => row.id.equals(id))).getSingle();

  Future<SyncQueueData> entryOf(_Device device, String type) =>
      (device.db.select(
        device.db.syncQueue,
      )..where((row) => row.entityType.equals(type))).getSingle();

  for (final held in [false, true]) {
    test('edits of unsent rows arrive although the first push is refused '
        '(${held ? 'held since 1.5.249' : 'not tried yet'})', () async {
      final phone = await openDevice();
      final chat = await sendChat(phone, await addChat(phone, 1));
      final tool = await insertTestToolData(phone.db, conversationId: chat.id);
      final edited = await addMemory(phone);
      final untouched = await addMemory(phone, summary: 'Not edited');
      await ToolDataRepository(
        phone.db,
        phone.queue,
      ).updateRecord(tool.id, {'key': 'edited'});
      await edit(
        phone,
        'agent_memory',
        edited,
        operation: SyncOperation.update,
      );
      final reserved = <String?>{};
      if (held) {
        // Without the saved choice nothing is repaired, as on 1.5.249.
        await phone.cycle(reason: SyncStatusReason.pendingRetry);
        for (final type in ['tool_data', 'agent_memory']) {
          final entry = await entryOf(phone, type);
          expect(entry.baseRevision, 0);
          expect(entry.errorMessage, contains('local_base=0'));
          reserved.add(entry.syncId);
        }
        expect((await memoryOf(phone, untouched)).syncId, isNull);
        expect(await doneMarker(), isNull);
      }
      await saveChoice();
      phone.sent.clear();

      await phone.cycle();

      expect(
        phone.refused,
        unorderedEquals(['sync_tool_data', 'sync_agent_memories']),
      );
      for (final (table, count) in [
        ('sync_tool_data', 1),
        ('sync_agent_memories', 2),
      ]) {
        final rows = phone.sentTo(table);
        expect(rows, hasLength(count));
        expect(rows.map((row) => row['base_revision']), everyElement(-1));
        expect(rows.map((row) => row['revision']), everyElement(1));
      }
      expect(
        phone.sent.map((upload) => upload.row['sync_id']),
        containsAll(reserved),
      );
      expect(cloudRows(SyncEntityType.toolData), 1);
      expect(cloudRows(SyncEntityType.agentMemory), 2);
      await expectNothingWaits(phone);
      expect(await doneMarker(), isTrue);

      phone.sent.clear();
      await phone.cycle();
      expect(phone.sent, isEmpty);
    });
  }

  test('a real revision conflict and refused edits of Hermes or deleted rows '
      'stay as they are', () async {
    final phone = await openDevice();
    final memory = await addMemory(phone);
    await edit(phone, 'agent_memory', memory);
    await phone.cycle();
    await edit(phone, 'agent_memory', memory, operation: SyncOperation.update);
    final claimed = await entryOf(phone, 'agent_memory');
    await phone.queue.claimForProcessing(claimed);
    await phone.queue.markRevisionConflictFailed(claimed.id);
    final hermes = await addChat(phone, 1, withMessage: false);
    await phone.db.customStatement(
      "UPDATE conversations SET kind = 'hermesRelay'",
    );
    final tool = await insertTestToolData(phone.db, conversationId: hermes.id);
    final deleted = await addMemory(phone, summary: 'Deleted');
    for (final (type, table, id) in [
      ('tool_data', 'tool_data', tool.id),
      ('agent_memory', 'agent_memories', deleted),
    ]) {
      await phone.db.customStatement(
        "UPDATE $table SET sync_id = 'reserved-$type', is_deleted = ? "
        'WHERE id = ?',
        [type == 'agent_memory' ? 1 : 0, id],
      );
      await edit(phone, type, id, operation: SyncOperation.update);
    }
    Future<List<SyncQueueData>> entries() =>
        phone.db.select(phone.db.syncQueue).get();
    for (final entry in (await entries()).skip(1)) {
      await phone.queue.markRevisionConflictFailed(entry.id);
    }
    final before = await entries();
    expect(before.map((entry) => entry.baseRevision), [1, 0, 0]);
    await saveChoice();
    phone.sent.clear();

    await phone.cycle(reason: SyncStatusReason.pendingRetry);

    expect(phone.sent, isEmpty);
    expect(await entries(), before);
    expect(await doneMarker(), isTrue);
  });

  test('an edited copy of a memory the cloud knows is not sent as a second '
      'one', () async {
    final tablet = await openDevice();
    await edit(tablet, 'agent_memory', await addMemory(tablet));
    await tablet.cycle();
    final original = tablet.sentTo('sync_agent_memories').single;

    final phone = await openDevice();
    final copy = await addMemory(phone);
    await phone.db.customStatement(
      "UPDATE agent_memories SET summary = 'Edited here'",
    );
    await edit(phone, 'agent_memory', copy, operation: SyncOperation.update);
    await saveChoice();
    await phone.cycle(reason: SyncStatusReason.quarantinedItems);

    expect(phone.sent, isEmpty);
    expect(cloudRows(SyncEntityType.agentMemory), 1);
    expect(await doneMarker(), isTrue);

    // The next pull settles it: the cloud version stays, the edit is a copy.
    await phone.service.sync();
    await phone.cycle();
    await expectNothingWaits(phone);
    expect((await memoryOf(phone, copy)).summary, 'Summary');
    expect((await memoryOf(phone, copy)).syncId, original['sync_id']);
    expect(
      server
          .findRow(
            userId: _userId,
            type: SyncEntityType.agentMemory,
            syncId: original['sync_id'] as String,
          )!
          .revision,
      1,
    );
    expect(cloudRows(SyncEntityType.agentMemory), 2);
    final memories = await phone.db.select(phone.db.agentMemories).get();
    expect(memories.map((row) => row.summary), ['Summary', 'Edited here']);
    expect(memories.map((row) => row.memoryUuid).toSet(), hasLength(2));
  });

  test('a memory of a deleted project stays on the device', () async {
    final phone = await openDevice();
    final gone = await insertTestProject(phone.db, isDeleted: true);
    final live = await insertTestProject(phone.db, syncId: 'live-project');
    final kept = await addMemory(phone, projectId: gone.id);
    final arriving = await addMemory(phone, projectId: live.id);
    await saveChoice();
    final log = <String>[];
    AppLogger.instance.installSessionSink(log.add);
    addTearDown(AppLogger.instance.clearSessionSink);

    await phone.cycle();

    expect((await memoryOf(phone, arriving)).syncId, isNotNull);
    expect((await memoryOf(phone, kept)).syncId, isNull);
    expect((await memoryOf(phone, kept)).isDeleted, isFalse);
    expect(cloudRows(SyncEntityType.agentMemory), 1);
    expect(
      log.singleWhere((line) => line.contains('action=repair_unsent_import')),
      contains('count=1'),
    );
    await expectNothingWaits(phone);
  });

  for (final refused in [false, true]) {
    test('a memory of a project deleted after it was sent stays on the device '
        '(refused edit: $refused)', () async {
      final phone = await openDevice();
      final project = await insertTestProject(phone.db);
      await phone.db.customStatement('UPDATE projects SET pending_sync = 1');
      final memory = await addMemory(phone, projectId: project.id);
      if (refused) {
        await edit(
          phone,
          'agent_memory',
          memory,
          operation: SyncOperation.update,
        );
      }
      final before = refused
          ? SyncStatusReason.pendingRetry
          : SyncStatusReason.complete;
      await phone.cycle(reason: before);
      await phone.db.customStatement(
        'UPDATE projects SET is_deleted = 1, pending_sync = 1, '
        'local_revision = local_revision + 1',
      );
      final chat = await addChat(phone, 1);
      final waiting = await phone.db.select(phone.db.syncQueue).get();
      expect(waiting, hasLength(refused ? 1 : 0));
      await saveChoice();

      // A refused edit waits exactly as it did without the repair.
      await phone.cycle(reason: before);

      expect(phone.sentTo('sync_agent_memories'), isEmpty);
      expect(cloudRows(SyncEntityType.agentMemory), 0);
      expect((await memoryOf(phone, memory)).isDeleted, isFalse);
      expect((await phone.chat(chat.id)).syncId, isNotNull);
      expect(cloudRows(SyncEntityType.conversation), 1);
      expect(await phone.db.select(phone.db.syncQueue).get(), waiting);
      expect(await doneMarker(), isTrue);
    });
  }

  test('a restored chat with work waiting in it is not uploaded a second '
      'time', () async {
    final phone = await openDevice();
    final chat = await sendChat(phone, await addChat(phone, 1));
    await phone.db.customStatement(
      'UPDATE conversations SET sync_id = NULL, synced_at = NULL, '
      'local_revision = 0, pending_sync = 0',
    );
    await CursorManager(phone.db).clearAll();
    await insertTestSyncQueueItem(
      phone.db,
      entityType: 'conversation',
      entityId: chat.id,
    );
    final message = await insertTestMessage(phone.db, conversationId: chat.id);
    await edit(phone, 'message', message.id);
    final run = await phone.db
        .into(phone.db.agentRuns)
        .insert(
          AgentRunsCompanion.insert(
            conversationId: Value(chat.id),
            title: 'Run',
            query: 'Query',
            status: AgentRunStatus.completed,
          ),
        );
    await edit(phone, 'agent_run', run);
    await saveChoice();

    for (var cycle = 0; cycle < 3; cycle++) {
      await phone.service.sync();
      await ageAttempts(phone);
    }

    expect(cloudRows(SyncEntityType.conversation), 1);
    expect((await phone.chat(chat.id)).syncId, isNull);
    expect(await doneMarker(), isTrue);
  });

  for (final withFolder in [true, false]) {
    for (final oldImport in [false, true]) {
      for (final sent in [false, true]) {
        test('a chat arrives in its one project (old folder: $withFolder, '
            'imported before project sync: $oldImport, sent: $sent)', () async {
          final phone = await openDevice();
          final folder = withFolder ? await addFolder(phone, 1) : null;
          final project = withFolder
              ? null
              : (await insertTestProject(phone.db, name: 'Folder 1')).id;
          final chat = await addChat(phone, 2, folderId: folder?.id);
          Future<void> link() async {
            await reconcileLegacyFolderProjects(phone.db);
            if (!withFolder) {
              await phone.db.customStatement(
                'UPDATE conversations SET project_id = $project',
              );
            }
          }

          if (!oldImport) {
            await link();
            // "Sync Now" marks projects since 1.5.144, folders never.
            await phone.db.customStatement(
              'UPDATE projects SET pending_sync = 1',
            );
          }
          if (sent) await sendChat(phone, await phone.chat(chat.id));
          if (oldImport) await link();
          await saveChoice();

          await phone.cycle();

          expect(await doneMarker(), isTrue);
          await expectNothingWaits(phone);
          expect(cloudRows(SyncEntityType.folder), 1);
          expect(cloudRows(SyncEntityType.conversation), 1);
          final tablet = await openDevice();
          for (var cycle = 0; cycle < 2; cycle++) {
            await tablet.cycle();
            await reconcileLegacyFolderProjects(tablet.db);
          }
          final arrived =
              (await tablet.db.select(tablet.db.projects).get()).single;
          expect(arrived.name, 'Folder 1');
          expect(
            (await tablet.db.select(tablet.db.conversations).get())
                .single
                .projectId,
            arrived.id,
          );
          phone.sent.clear();
          await phone.cycle();
          expect(phone.sent, isEmpty);
        });
      }
    }
  }

  for (final path in ['new import', 'reset of the cloud ids']) {
    for (final refused in [false, true]) {
      test('a folder and its project are one row after a $path '
          '(first write refused: $refused)', () async {
        final file = File(p.join(root.path, 'phone.db'));
        var phone = await openDevice(file: file);
        Future<List<String?>> ids() async => [
          (await phone.db.select(phone.db.projects).get()).single.syncId,
          (await phone.db.select(phone.db.folders).get()).single.syncId,
        ];
        final folder = await addFolder(phone, 1);
        final chat = await addChat(phone, 2, folderId: folder.id);
        if (path != 'new import') {
          await edit(phone, 'folder', folder.id);
          await sendChat(phone, chat);
        }
        await reconcileLegacyFolderProjects(phone.db);
        if (path == 'new import') {
          // What "Sync Now" does before its sweep.
          await phone.db.customStatement(
            'UPDATE projects SET pending_sync = 1',
          );
        } else {
          await phone.cycle();
          expect(await ids(), everyElement(isNotNull));
          await phone.queue.clearAllSyncIds();
          expect(await ids(), [null, null]);
          await phone.db.close();
          server = FakeSyncServer.entitled();
          phone = await openDevice(file: file);
        }
        await phone.queue.enqueueAllForInitialSync();
        var reserved = <String?>[];
        if (refused) {
          phone.adapter.beforeUpsert = (table) {
            if (table != 'sync_folders') return;
            phone.adapter.beforeUpsert = null;
            throw const PostgrestException(message: 'refused', code: '500');
          };
          await phone.service.sync();
          expect(cloudRows(SyncEntityType.folder), 0);
          reserved = await ids();
          expect(reserved, everyElement(isNotNull));
          await ageAttempts(phone);
        }

        await phone.cycle();

        await expectNothingWaits(phone);
        expect(cloudRows(SyncEntityType.folder), 1);
        final sent = phone.sentTo('sync_folders').map((row) => row['sync_id']);
        expect(await ids(), everyElement(sent.last));
        if (refused) expect(await ids(), reserved);
        final tablet = await openDevice();
        for (final device in [tablet, tablet, phone]) {
          await device.cycle();
          await reconcileLegacyFolderProjects(device.db);
        }
        for (final device in [phone, tablet]) {
          final project =
              (await device.db.select(device.db.projects).get()).single;
          final chat =
              (await device.db.select(device.db.conversations).get()).single;
          expect(chat.projectId, project.id);
          expect(
            (await device.db.select(device.db.folders).get()).single.syncId,
            project.syncId,
          );
        }
      });
    }
  }

  test('a folder of a deleted project goes up on its own after a '
      'reset', () async {
    final phone = await openDevice();
    await addFolder(phone, 1);
    await reconcileLegacyFolderProjects(phone.db);
    await phone.db.customStatement('UPDATE projects SET is_deleted = 1');
    await phone.queue.clearAllSyncIds();
    await phone.queue.enqueueAllForInitialSync();

    await phone.cycle();

    await expectNothingWaits(phone);
    expect(cloudRows(SyncEntityType.folder), 1);
    final tablet = await openDevice();
    await tablet.cycle();
    expect(
      (await tablet.db.select(tablet.db.folders).get()).single.name,
      'Folder 1',
    );
  });

  test('a deleted folder neither deletes its live project nor comes '
      'back', () async {
    final phone = await openDevice();
    final folder = await addFolder(phone, 1);
    await reconcileLegacyFolderProjects(phone.db);
    await phone.db.customStatement('UPDATE projects SET pending_sync = 1');
    await phone.db.customStatement('UPDATE folders SET is_deleted = 1');
    await edit(phone, 'folder', folder.id, operation: SyncOperation.delete);

    await phone.cycle();

    await expectNothingWaits(phone);
    expect(phone.sentTo('sync_folders').single['is_deleted'], isFalse);
    await phone.cycle();
    expect(phone.sentTo('sync_folders'), hasLength(1));
    expect(
      (await phone.db.select(phone.db.folders).get()).single.isDeleted,
      isTrue,
    );
  });

  test('a new chat in a restored copy of a project goes to the '
      'original', () async {
    final tablet = await openDevice();
    await insertTestProject(tablet.db);
    await tablet.db.customStatement('UPDATE projects SET pending_sync = 1');
    await setCreated(tablet, 'projects', 1, 1);
    await tablet.cycle();
    final phone = await openDevice();
    final copy = await insertTestProject(phone.db);
    await setCreated(phone, 'projects', copy.id, 1);
    final chat = await addChat(phone, 2, projectId: copy.id);
    // Another project of the same second is not the original.
    final other = await insertTestProject(phone.db, name: 'Other');
    await setCreated(phone, 'projects', other.id, 1);
    final loose = await addChat(phone, 3, projectId: other.id);
    await saveChoice();

    await phone.cycle();

    await expectNothingWaits(phone);
    expect(cloudRows(SyncEntityType.folder), 1);
    await tablet.cycle();
    for (final (id, project) in [(chat.id, 1), (loose.id, null)]) {
      final syncId = (await phone.chat(id)).syncId!;
      expect((await tablet.chatBySyncId(syncId)).projectId, project);
    }
  });

  test('a restored folder is not sent again as a project', () async {
    final tablet = await openDevice();
    final original = await addFolder(tablet, 1);
    await edit(tablet, 'folder', original.id);
    await tablet.cycle();
    final phone = await openDevice();
    final copy = await addFolder(phone, 1);
    final chat = await addChat(phone, 2, folderId: copy.id);
    await reconcileLegacyFolderProjects(phone.db);
    await saveChoice();

    await phone.cycle();
    await reconcileLegacyFolderProjects(phone.db);
    await edit(phone, 'conversation', chat.id, operation: SyncOperation.update);
    await phone.cycle();

    await expectNothingWaits(phone);
    expect(cloudRows(SyncEntityType.folder), 1);
    await tablet.cycle();
    expect(
      (await tablet.db.select(tablet.db.conversations).get()).single.folderId,
      original.id,
    );
  });

  test('a memory of a restored copy of a project stays local', () async {
    final tablet = await openDevice();
    await insertTestProject(tablet.db);
    await tablet.db.customStatement('UPDATE projects SET pending_sync = 1');
    await setCreated(tablet, 'projects', 1, 1);
    await tablet.cycle();
    final phone = await openDevice();
    final copy = await insertTestProject(phone.db);
    await setCreated(phone, 'projects', copy.id, 1);
    final memory = await addMemory(phone, projectId: copy.id);
    await saveChoice();

    await phone.cycle();

    await expectNothingWaits(phone);
    expect((await memoryOf(phone, memory)).pendingSync, isFalse);
  });

  test('a folder whose project was deleted unsent arrives as a '
      'folder', () async {
    final phone = await openDevice();
    final folder = await addFolder(phone, 1);
    await reconcileLegacyFolderProjects(phone.db);
    await phone.db.customStatement('UPDATE projects SET is_deleted = 1');
    await saveChoice();

    await phone.cycle();

    await expectNothingWaits(phone);
    final sent = await (phone.db.select(
      phone.db.folders,
    )..where((row) => row.id.equals(folder.id))).getSingle();
    expect(phone.sentTo('sync_folders').single['sync_id'], sent.syncId);
  });

  for (final memoryEdited in [true, false]) {
    test(
      'an unreadable memory in the cloud does not hold back chats '
      '(refused edit of a ${memoryEdited ? 'memory' : 'tool record'})',
      () async {
        final phone = await openDevice();
        final first = await sendChat(phone, await addChat(phone, 1));
        final broken = await addMemory(phone, summary: 'Broken');
        await edit(phone, 'agent_memory', broken);
        await phone.cycle();
        await phone.cycle();
        final stored = server.findRow(
          userId: _userId,
          type: SyncEntityType.agentMemory,
          syncId: (await memoryOf(phone, broken)).syncId!,
        )!;
        server
            .newClient(userId: _userId)
            .rewriteCiphertext(
              type: SyncEntityType.agentMemory,
              syncId: stored.syncId,
              expectedRevision: stored.revision,
              encryptedContent: 'AAAA${stored.encryptedContent.substring(4)}',
              nonce: stored.nonce,
            );
        final unsent = await addChat(phone, 2);
        if (memoryEdited) {
          final memory = await addMemory(phone);
          await edit(
            phone,
            'agent_memory',
            memory,
            operation: SyncOperation.update,
          );
        } else {
          final tool = await insertTestToolData(
            phone.db,
            conversationId: first.id,
          );
          await edit(
            phone,
            'tool_data',
            tool.id,
            operation: SyncOperation.update,
          );
        }
        await saveChoice();

        await phone.service.sync();

        expect(phone.refused, hasLength(1));
        expect((await phone.chat(unsent.id)).syncId, isNotNull);
        expect((await phone.chat(unsent.id)).pendingSync, isFalse);
        expect(await doneMarker(), memoryEdited ? isNull : isTrue);
        expect(cloudRows(SyncEntityType.toolData), memoryEdited ? 0 : 1);
        expect(cloudRows(SyncEntityType.conversation), 2);
      },
    );
  }

  for (final moved in [false, true]) {
    test(
      'a chat sent without its folder '
      '${moved ? 'keeps a folder chosen elsewhere' : 'gets it back'}',
      () async {
        final phone = await openDevice();
        final tablet = await openDevice();
        final folder = await addFolder(phone, 1);
        final chat = await sendChat(
          phone,
          await addChat(phone, 2, folderId: folder.id),
        );
        expect((await phone.chat(chat.id)).folderId, folder.id);
        await tablet.cycle();
        final remote = await tablet.chatBySyncId(chat.syncId!);
        expect(remote.folderId, isNull);
        if (moved) {
          final other = await addFolder(tablet, 3);
          await edit(tablet, 'folder', other.id);
          await tablet.chats.updateFolder(remote.id, other.id);
          await tablet.cycle();
        }
        await saveChoice();
        phone.sent.clear();

        await phone.cycle();

        expect(phone.sentTo('sync_folders'), hasLength(1));
        expect(phone.sentTo('sync_conversations'), hasLength(moved ? 0 : 1));
        if (!moved) {
          expect((await phone.chat(chat.id)).updatedAt, chat.updatedAt);
        }
        expect(cloudRows(SyncEntityType.conversation), 1);
        await expectNothingWaits(phone);
        await tablet.cycle();
        final folderId = (await tablet.chat(remote.id)).folderId;
        final names = {
          for (final row in await tablet.db.select(tablet.db.folders).get())
            row.id: row.name,
        };
        expect(names[folderId], moved ? 'Folder 3' : 'Folder 1');
      },
    );
  }

  for (final repair in [false, true]) {
    test('a chat of a deleted project arrives without a folder '
        '(${repair ? 'repair' : 'new import'})', () async {
      final phone = await openDevice();
      final project = await insertTestProject(phone.db, isDeleted: true);
      final chat = await addChat(phone, 1, projectId: project.id);
      if (repair) {
        await saveChoice();
      } else {
        await phone.queue.enqueueAllForInitialSync();
      }

      await phone.cycle();

      expect((await phone.chat(chat.id)).syncId, isNotNull);
      expect(cloudRows(SyncEntityType.conversation), 1);
      expect(cloudRows(SyncEntityType.message), 1);
      await expectNothingWaits(phone);
      final tablet = await openDevice();
      await tablet.cycle();
      final arrived =
          (await tablet.db.select(tablet.db.conversations).get()).single;
      expect(arrived.folderId, isNull);
      expect(arrived.projectId, isNull);
    });
  }
}
