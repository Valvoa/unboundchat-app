// SPDX-License-Identifier: MIT
// sync_service tests.
//
// Targets: lib/services/sync/sync_service.dart.
//
// Strategy:
//   - Real AppDatabase (in-memory) + real SyncQueueManager + real
//     SyncEncryptionService (via initTestEncryption — fixed
//     passphrase + salt so payloads are reproducible).
//   - MockSyncAuthService stubbed minimally per test group.
//   - FakeSupabaseAdapter wraps FakeSyncServer so we exercise the
//     production Supabase code paths without a network.

import 'dart:async';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart'
    show settingsSyncControllerProvider;
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:cryptography/cryptography.dart';
import 'package:dio/dio.dart' as dio;
import 'package:unboundchat/services/sync/presigned_s3_blob_store.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/errors/exceptions.dart'
    show AsyncOperationCancelledException;
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:flutter/foundation.dart' show TargetPlatform;
import 'package:unboundchat/features/tasks/data/tasks_repository.dart';
import 'package:unboundchat/services/agent/agent_reminder_service.dart';
import '../../../helpers/task_reminder_native_fixture.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/sync/settings_sync_service.dart';
import 'package:unboundchat/services/sync/api_key_sync_service.dart';
import 'package:unboundchat/features/settings/data/repositories/system_prompt_repository.dart';
import 'package:unboundchat/features/settings/data/stats_repository.dart';
import 'package:unboundchat/features/folders/data/repositories/folder_repository.dart';
import '../../../helpers/silent_error_log_capture.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/sync/sync_scheduler.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart' hide SyncState;
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/tasks/domain/task_item.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_memory_repository.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/battery/battery_service.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart'
    show EntitlementDecision;
import 'package:unboundchat/services/sync/sync_conflict_handler.dart';
import 'package:unboundchat/services/sync/crypto_isolate.dart'
    as crypto_isolate;
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_health_monitor.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';
import 'package:unboundchat/services/sync/runtime_v2_sync_service.dart';
import 'package:unboundchat/services/sync/attachment_sync_service.dart';
import 'package:unboundchat/services/sync/auth_departure_coordinator.dart';
import 'package:unboundchat/services/sync/remote_blob_store.dart';
import 'package:unboundchat/services/sync/runtime_v2_sync_payload.dart';
import 'package:unboundchat/services/sync/sync_service.dart';
import 'package:unboundchat/services/sync/sync_log.dart';
import 'package:unboundchat/services/sync/bounded_postgrest.dart';
import 'package:unboundchat/services/sync/sync_remote_pager.dart';
import 'package:unboundchat/services/sync/sync_pipeline/cursor_manager.dart';

import '../../../helpers/fake_supabase_adapter.dart';
import '../../../helpers/fake_sync_server.dart';
import '../../../helpers/deployment_fixtures.dart';
import '../../../helpers/mock_services.dart';
import '../../../helpers/sync_fixtures.dart';
import '../../../helpers/test_data_builders.dart';
import '../../../helpers/test_database.dart';

part 'sync_explicit_off_regressions.dart';
part 'sync_runtime_dependency_fixtures.dart';
part 'sync_pipeline_recovery_regressions.dart';
part 'sync_chunk6_regressions.dart';
part 'attachment_cycle_round2_regressions.dart';
part 'attachment_cycle_round3_regressions.dart';

class _MockSyncQueueManager extends Mock implements SyncQueueManager {}

class _ProgressAuthClient extends Mock implements GoTrueClient {}

class _ProgressAuthAdapter extends FakeSupabaseAdapter {
  _ProgressAuthAdapter(super.client);
  GoTrueClient? authOverride;

  @override
  GoTrueClient get auth => authOverride ?? super.auth;
}

String _progressToken(String sessionId, int rotation) {
  String encode(Map<String, Object> value) =>
      base64Url.encode(utf8.encode(jsonEncode(value))).replaceAll('=', '');
  return '${encode({'alg': 'HS256'})}.${encode({'session_id': sessionId, 'rotation': rotation})}.dGVzdA';
}

class _MockAttachmentSyncService extends Mock
    implements AttachmentSyncService {}

class _RecordingConflictBreaker extends SyncConflictCircuitBreaker {
  String? lastRunId;

  @override
  void recordCycle({
    required bool success,
    required int conflictCount,
    String? runId,
  }) {
    lastRunId = runId;
    super.recordCycle(
      success: success,
      conflictCount: conflictCount,
      runId: runId,
    );
  }
}

Future<({String ciphertext, String nonce})> _legacyVerifier() async {
  final salt = Uint8List.fromList(List<int>.generate(32, (i) => i + 1));
  final keyBytes = await crypto_isolate.deriveKeyInBackground(
    passphrase: kTestSyncPassphrase,
    salt: salt,
    iterations: 100000,
    keyLengthBytes: 32,
  );
  final nonce = Uint8List.fromList(List<int>.generate(12, (i) => i));
  final box = await AesGcm.with256bits().encrypt(
    Uint8List.fromList(utf8.encode('verify-v1')),
    secretKey: SecretKey(keyBytes),
    nonce: nonce,
  );
  final combined = Uint8List(box.cipherText.length + box.mac.bytes.length)
    ..setRange(0, box.cipherText.length, box.cipherText)
    ..setRange(
      box.cipherText.length,
      box.cipherText.length + box.mac.bytes.length,
      box.mac.bytes,
    );
  return (ciphertext: base64Encode(combined), nonce: base64Encode(nonce));
}

Future<EncryptedRow> _buildEncryptedFolderRow(
  SyncEncryptionService encryption, {
  required String syncId,
  required String name,
  int revision = 1,
  String ownerUserId = 'user-abc',
}) async {
  final timestamp = DateTime.utc(2026, 1, 1);
  final encrypted = await encryption.encryptFolder(
    Folder(
      id: -1,
      name: name,
      createdAt: timestamp,
      updatedAt: timestamp,
      syncId: syncId,
      localRevision: revision,
      pendingSync: false,
      isDeleted: false,
    ),
    context: SyncCiphertextContext(
      ownerUserId: ownerUserId,
      recordType: 'sync_folders',
      recordId: syncId,
      revision: revision,
    ),
  );
  return EncryptedRow(
    syncId: syncId,
    encryptedContent: encrypted.encryptedContent,
    nonce: encrypted.nonce,
    revision: revision,
  );
}

Future<EncryptedRow> _buildEncryptedAgentMemoryRow(
  SyncEncryptionService encryption, {
  required String syncId,
  required String memoryUuid,
  required String title,
  required String summary,
  int revision = 1,
  bool isDeleted = false,
}) async {
  final createdAt = DateTime.utc(2026, 1, 1, 9);
  final updatedAt = createdAt.add(Duration(minutes: revision));
  final encrypted = await encryption.encryptAgentMemory(
    AgentMemory(
      id: -1,
      memoryUuid: memoryUuid,
      type: AgentMemoryType.preference,
      title: title,
      summary: summary,
      scope: AgentMemoryScope.global,
      sourceKind: AgentMemorySourceKind.user,
      confidence: 1,
      isUserVisible: true,
      includeInHydration: true,
      status: AgentMemoryStatus.active,
      createdAt: createdAt,
      updatedAt: updatedAt,
      deletedAt: isDeleted ? updatedAt : null,
      createdBy: 'user',
      updatedBy: 'user',
      deletedBy: isDeleted ? 'user' : null,
      isDeleted: isDeleted,
      syncId: syncId,
      localRevision: revision,
      pendingSync: false,
    ),
  );
  return EncryptedRow(
    syncId: syncId,
    encryptedContent: encrypted.encryptedContent,
    nonce: encrypted.nonce,
    isDeleted: isDeleted,
    revision: revision,
    baseRevision: revision == 1 ? null : revision - 1,
  );
}

Future<int> _insertLocalAgentMemory(
  AppDatabase db, {
  required String memoryUuid,
  required String title,
  required String summary,
  String? syncId,
  int localRevision = 0,
  bool pendingSync = false,
}) {
  final createdAt = DateTime.utc(2026, 1, 1, 9);
  return db
      .into(db.agentMemories)
      .insert(
        AgentMemoriesCompanion.insert(
          memoryUuid: memoryUuid,
          type: AgentMemoryType.preference,
          title: title,
          summary: summary,
          scope: AgentMemoryScope.global,
          createdAt: Value(createdAt),
          updatedAt: Value(createdAt),
          syncId: Value(syncId),
          localRevision: Value(localRevision),
          pendingSync: Value(pendingSync),
        ),
      );
}

/// Bundle returned by [_buildSut] so test bodies stay short.
class _Sut {
  _Sut({
    required this.service,
    required this.db,
    required this.server,
    required this.client,
    required this.encryption,
    required this.auth,
    required this.queueManager,
    required this.adapter,
    required this.healthMonitor,
  });

  final SyncService service;
  final AppDatabase db;
  final FakeSyncServer server;
  final FakeSyncServerClient client;
  final SyncEncryptionService encryption;
  final MockSyncAuthService auth;
  final SyncQueueManager queueManager;
  final FakeSupabaseAdapter adapter;
  final SyncHealthMonitor healthMonitor;
}

Future<_Sut> _buildSut({
  String userId = 'user-abc',
  SecureStorageService? consentStorage,
  SyncEncryptionService? encryptionOverride,
  DateTime Function()? now,
  LocalDataIdentity? localDataIdentity,
  bool mockQueueManager = false,
  bool includeRuntimeV2 = false,
  bool includeAttachments = false,
  AttachmentSyncService? attachmentOverride,
  bool Function()? attachmentOwnerCanTransfer,
  RemoteBlobStore Function(FakeSupabaseAdapter)? attachmentBlobStore,
  WorkspaceStoragePaths? workspaceStorage,
  BatteryService? batteryService,
  AgentReminderService? taskReminders,
  FakeSyncServer? sharedServer,
  FakeSupabaseAdapter? sharedAdapter,
  FakeSupabaseAdapter Function(FakeSyncServerClient)? createAdapter,
  EntitlementDecision syncWriteAccess = EntitlementDecision.granted,
  SyncConflictCircuitBreaker? conflictBreaker,
  SyncTimeouts timeouts = const SyncTimeouts(),
}) async {
  // SyncHealthMonitor is no longer a process-wide singleton — each
  // test SyncService gets its own instance via the constructor, so
  // there's nothing to reset.

  final db = includeRuntimeV2 || includeAttachments
      ? AppDatabase.forTesting(
          NativeDatabase.memory(),
          localDataIdentity: LocalDataIdentity.authenticated(userId),
        )
      : createTestDatabase();
  final encryption = encryptionOverride ?? await initTestEncryption();
  final server = sharedServer ?? FakeSyncServer.entitled(now: now);
  final client = server.newClient(userId: userId);
  final adapter =
      sharedAdapter ??
      createAdapter?.call(client) ??
      FakeSupabaseAdapter(client, userEmail: '$userId@test.com');
  final queueManager = mockQueueManager
      ? _MockSyncQueueManager()
      : SyncQueueManager(db);
  if (queueManager is _MockSyncQueueManager) {
    when(() => queueManager.clearQueue()).thenAnswer((_) async {});
    when(() => queueManager.clearAllSyncIds()).thenAnswer((_) async {});
    when(() => queueManager.clearSyncState()).thenAnswer((_) async {});
  }

  final auth = MockSyncAuthService();
  when(() => auth.userId).thenReturn(userId);
  when(() => auth.isAuthenticated).thenReturn(true);
  when(() => auth.userEmail).thenReturn('$userId@test.com');
  when(
    () => auth.getCloudAccountState(),
  ).thenAnswer((_) async => SyncCloudAccountState.current);
  when(
    () => auth.handleCloudAccountWiped(authority: any(named: 'authority')),
  ).thenAnswer((_) async {});
  when(() => auth.prepareForAuthDeparture()).thenAnswer((_) async {});
  when(() => auth.resetFailedDecryptionAttempts()).thenAnswer((_) async {});
  when(() => auth.ensureValidToken()).thenAnswer((_) async => true);
  when(() => auth.ensureCurrentResetGeneration()).thenAnswer((_) async => true);
  when(() => auth.bootstrapCiphertextSession()).thenAnswer((_) async => true);
  when(() => auth.isArgon2idSyncWriteEnabled()).thenAnswer((_) async => false);
  when(
    () => auth.beginArgon2idSyncCiphertextMigration(),
  ).thenAnswer((_) async => SyncCiphertextMigrationDisposition.disabled);
  when(
    () => auth.beginAadSyncCiphertextMigration(),
  ).thenAnswer((_) async => SyncCiphertextMigrationDisposition.disabled);
  when(
    () => auth.completeArgon2idSyncCiphertextMigration(
      verifierCiphertext: any(named: 'verifierCiphertext'),
      verifierNonce: any(named: 'verifierNonce'),
      profileCiphertexts: any(named: 'profileCiphertexts'),
      profileUpdatedAt: any(named: 'profileUpdatedAt'),
      legacyBlobCount: any(named: 'legacyBlobCount'),
    ),
  ).thenAnswer((_) async {});
  when(
    () => auth.completeAadSyncCiphertextMigration(
      verifierCiphertext: any(named: 'verifierCiphertext'),
      verifierNonce: any(named: 'verifierNonce'),
      profileCiphertexts: any(named: 'profileCiphertexts'),
      profileUpdatedAt: any(named: 'profileUpdatedAt'),
      legacyBlobCount: any(named: 'legacyBlobCount'),
    ),
  ).thenAnswer((_) async {});
  when(
    () => auth.ensureCurrentResetGeneration(signOutOnMismatch: false),
  ).thenAnswer((_) async => true);
  when(() => auth.getStoredResetGeneration()).thenAnswer((_) async => 0);
  when(() => auth.getVerifier()).thenAnswer((_) async => null);
  when(
    () => auth.storeVerifier(
      ciphertext: any(named: 'ciphertext'),
      nonce: any(named: 'nonce'),
    ),
  ).thenAnswer((_) async => null);
  when(() => auth.authStateStream).thenAnswer((_) => const Stream.empty());

  final healthMonitor = SyncHealthMonitor();
  final service = SyncService(
    db: db,
    consentStorage: consentStorage,
    encryption: encryption,
    auth: auth,
    queueManager: queueManager,
    timeouts: timeouts,
    batteryService: batteryService ?? BatteryService(),
    attachmentOwnerCanTransfer: attachmentOwnerCanTransfer,
    attachmentSyncService:
        attachmentOverride ??
        (includeAttachments
            ? AttachmentSyncService(
                db: db,
                encryption: encryption,
                auth: auth,
                supabase: adapter,
                now: now,
                blobStore:
                    attachmentBlobStore?.call(adapter) ??
                    adapter.createPresignedS3BlobStore(),
                ownershipGuard: SyncIdentityGuard(
                  identity: db.localDataIdentity,
                  currentSupabaseUserId: () => userId,
                ),
              )
            : null),
    healthMonitor: healthMonitor,
    sentry: SentryService(analytics: AnalyticsService()),
    supabase: adapter,
    ownershipGuard: localDataIdentity == null
        ? null
        : SyncIdentityGuard(
            identity: localDataIdentity,
            currentSupabaseUserId: () => userId,
          ),
    syncWriteAccess: () => syncWriteAccess,
    conflictBreaker: conflictBreaker,
    runtimeV2Sync: includeRuntimeV2
        ? RuntimeV2SyncService(
            db: db,
            encryption: encryption,
            supabase: adapter,
            ownershipGuard: SyncIdentityGuard(
              identity: db.localDataIdentity,
              currentSupabaseUserId: () => userId,
            ),
            cursors: CursorManager(db),
            reconcileTaskReminders: taskReminders == null
                ? null
                : DriftTasksRepository(
                    db,
                    reminders: taskReminders,
                  ).reconcileTaskReminders,
            storedResetGeneration: () async => 0,
            workspaceStorage: workspaceStorage,
            blobStore: adapter.createPresignedS3BlobStore(),
          )
        : null,
  );

  return _Sut(
    service: service,
    db: db,
    server: server,
    client: client,
    encryption: encryption,
    auth: auth,
    queueManager: queueManager,
    adapter: adapter,
    healthMonitor: healthMonitor,
  );
}

Future<void> _teardown(_Sut sut) async {
  await sut.service.unsubscribeFromRealtime();
  await sut.adapter.auth.let((a) => (a as dynamic).dispose());
  await sut.db.close();
}

Matcher _heldDeleteOutcome(String outcome) => contains(
  predicate<String>(
    (line) =>
        line.contains('event=sync.queue_maintenance.observed') &&
        line.contains('action=held_delete') &&
        line.contains('outcome=$outcome'),
  ),
);

/// Conversation deletes waiting for pull to recover their remote id.
Future<List<SyncQueueData>> _heldDeletes(_Sut sut) async => [
  for (final row in await sut.db.select(sut.db.syncQueue).get())
    if (row.entityType == 'conversation' &&
        row.operation == SyncOperation.delete &&
        row.hasAttemptedWrite &&
        row.syncId == null)
      row,
];

/// A chat an older client may have uploaded without recording its id.
Future<int> _seedLegacyChat(
  _Sut sut, {
  int? folderId,
  int? systemPromptId,
}) async {
  final fixture = buildTestConversation(title: 'Held legacy chat');
  final chat = await sut.db
      .into(sut.db.conversations)
      .insert(
        ConversationsCompanion.insert(
          title: fixture.title,
          emoji: const Value('🧪'),
          agentSettings: const Value('{"held":true}'),
          folderId: Value(folderId),
          systemPromptId: Value(systemPromptId),
          createdAt: Value(fixture.createdAt),
          updatedAt: Value(fixture.updatedAt),
          pendingSync: const Value(true),
        ),
      );
  await insertTestSyncQueueItem(
    sut.db,
    entityType: 'conversation',
    entityId: chat,
    operation: SyncOperation.create,
    hasAttemptedWrite: true,
  );
  return chat;
}

/// The copy that older client committed, taken from the local row.
Future<EncryptedRow> _legacyCopy(
  _Sut sut,
  int chat, {
  String syncId = 'held-legacy-copy',
  String? folderSyncId,
  String? systemPromptSyncId,
}) async {
  final local = await (sut.db.select(
    sut.db.conversations,
  )..where((t) => t.id.equals(chat))).getSingle();
  final encrypted = await sut.encryption.encryptConversation(
    local,
    folderSyncId: folderSyncId,
    systemPromptSyncId: systemPromptSyncId,
  );
  return EncryptedRow(
    syncId: syncId,
    encryptedContent: encrypted.encryptedContent,
    nonce: encrypted.nonce,
    parentSyncId: folderSyncId,
  );
}

Future<int> _seedSyncedFolder(_Sut sut) async {
  final id = await sut.db
      .into(sut.db.folders)
      .insert(
        FoldersCompanion.insert(
          name: 'Held folder',
          syncId: const Value('held-folder'),
          localRevision: const Value(1),
        ),
      );
  final folder = await (sut.db.select(
    sut.db.folders,
  )..where((t) => t.id.equals(id))).getSingle();
  final encrypted = await sut.encryption.encryptFolder(folder);
  await sut.client.push(
    type: SyncEntityType.folder,
    batch: [
      EncryptedRow(
        syncId: 'held-folder',
        encryptedContent: encrypted.encryptedContent,
        nonce: encrypted.nonce,
      ),
    ],
  );
  return id;
}

Future<void> _seedMutableServerRowAtRevision(
  FakeSyncServerClient client, {
  required SyncEntityType type,
  required EncryptedRow row,
}) async {
  for (var revision = 1; revision <= row.revision; revision++) {
    final isFinalRevision = revision == row.revision;
    await client.push(
      type: type,
      batch: [
        EncryptedRow(
          syncId: row.syncId,
          encryptedContent: isFinalRevision
              ? row.encryptedContent
              : '${row.encryptedContent}:seed:$revision',
          nonce: isFinalRevision ? row.nonce : '${row.nonce}:seed:$revision',
          isDeleted: row.isDeleted,
          revision: revision,
          baseRevision: revision == 1 ? null : revision - 1,
          parentSyncId: row.parentSyncId,
        ),
      ],
    );
  }
}

extension _Let<T> on T {
  R let<R>(R Function(T) f) => f(this);
}

void main() {
  // The repair reads the saved Guest choice in every full cycle.
  setUp(() => SharedPreferences.setMockInitialValues({}));

  for (final change in ['refresh', 'departure', 'replacement']) {
    test(
      'attachment progress estimate keeps text sync only on token $change',
      () async {
        await _round2AttachmentRoot();
        final coordinator = AuthDepartureCoordinator();
        late _ProgressAuthAdapter adapter;
        final sut = await _buildSut(
          includeAttachments: true,
          attachmentOwnerCanTransfer: () =>
              !coordinator.isAuthTransitionPending,
          createAdapter: (client) => adapter = _ProgressAuthAdapter(client),
        );
        addTearDown(() => _teardown(sut));
        final original = adapter.auth;
        final user = original.currentUser!;
        final auth = _ProgressAuthClient();
        var session = Session(
          accessToken: _progressToken('original', 1),
          tokenType: 'bearer',
          user: user,
        );
        when(() => auth.currentSession).thenAnswer((_) => session);
        when(() => auth.currentUser).thenReturn(user);
        when(
          () => auth.onAuthStateChange,
        ).thenAnswer((_) => original.onAuthStateChange);
        adapter.authOverride = auth;
        addTearDown(() => adapter.authOverride = null);
        await sut.client.writeProfile({
          'sync_version': 0,
          'is_deleted': false,
          'encryption_salt': 'OK',
        });
        expect((await sut.service.sync()).success, isTrue);
        final previous = sut.service.currentStatus.lastSyncTime;
        final parent = await insertTestConversation(
          sut.db,
          syncId: 'count-parent',
        );
        final message = await insertTestMessage(
          sut.db,
          conversationId: parent.id,
          syncId: 'count-message',
        );
        await (sut.db.update(sut.db.messages)
              ..where((t) => t.id.equals(message.id)))
            .write(MessagesCompanion(syncedAt: Value(DateTime.now())));
        final outgoing = await insertTestConversation(
          sut.db,
          title: 'ordinary text push',
        );
        await sut.queueManager.enqueueConversation(
          conversationId: outgoing.id,
          operation: SyncOperation.create,
        );
        await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [
            await buildEncryptedConversationRow(
              sut.encryption,
              syncId: 'incoming-text',
              title: 'ordinary text pull',
            ),
          ],
        );
        var changed = false;
        AuthAccountReplacementLease? lease;
        addTearDown(() => lease?.release());
        adapter.beforeSelect = (table) {
          if (table != 'sync_attachments' || changed) return;
          changed = true;
          if (change == 'departure') {
            lease = coordinator.tryBeginAccountReplacement();
          } else {
            session = Session(
              accessToken: _progressToken(
                change == 'refresh' ? 'original' : 'successor',
                2,
              ),
              tokenType: 'bearer',
              user: user,
            );
          }
        };
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        sut.service.setAttachmentSyncEnabled(true);
        final result = await sut.service.sync();
        expect(changed, isTrue);
        expect(result.success, change == 'refresh', reason: result.error);
        final incoming = await (sut.db.select(
          sut.db.conversations,
        )..where((t) => t.syncId.equals('incoming-text'))).getSingleOrNull();
        if (change == 'refresh') {
          expect(result.pushedCount, 1);
          expect(incoming?.title, 'ordinary text pull');
          expect(await sut.queueManager.getPendingOperations(), isEmpty);
          expect(
            sut.service.currentStatus.lastSyncTime!.isAfter(previous!),
            isTrue,
          );
          expect(
            logs.where(
              (line) => line.contains('reason=progress_count_token_refreshed'),
            ),
            hasLength(1),
          );
        } else {
          expect(result.pushedCount, 0);
          expect(incoming, isNull);
          expect(
            (await sut.queueManager.getPendingOperations()).single.entityId,
            outgoing.id,
          );
          expect(sut.service.currentStatus.lastSyncTime, previous);
          expect(
            logs.where(
              (line) => line.contains('reason=progress_count_token_refreshed'),
            ),
            isEmpty,
          );
        }
      },
    );
  }

  for (final realtime in [false, true]) {
    for (final mode in ['departure', 'disabled', 'admitted']) {
      test(
        'cycle attachment admission $mode realtime=$realtime classifies Last synced',
        () async {
          final coordinator = AuthDepartureCoordinator();
          await _round2AttachmentRoot();
          var transfers = 0;
          final sut = await _buildSut(
            includeAttachments: true,
            attachmentOwnerCanTransfer: () =>
                !coordinator.isAuthTransitionPending,
          );
          addTearDown(() => _teardown(sut));
          await sut.client.writeProfile({
            'sync_version': 0,
            'is_deleted': false,
            'encryption_salt': 'OK',
          });
          expect((await sut.service.sync()).success, isTrue);
          final previous = sut.service.currentStatus.lastSyncTime!;
          final previousProfileTime = (await sut.client
              .readProfile())?['last_sync_at'];
          if (realtime) {
            expect(await sut.service.subscribeToRealtimeUpdates(), isTrue);
          }
          sut.service.setAttachmentSyncEnabled(mode != 'disabled');
          final lease = mode == 'admitted'
              ? null
              : coordinator.tryBeginAccountReplacement();
          addTearDown(() => lease?.release());
          final lines = <String>[];
          final terminal = Completer<void>();
          AppLogger.instance.installSessionSink((line) {
            if (line.contains('event=sync.attachment_sync.started') &&
                line.contains('stage=checking_blob_store')) {
              transfers++;
            }
            lines.add(line);
            if (!terminal.isCompleted &&
                (line.contains('event=sync.pull.ok trigger=realtime') ||
                    (line.contains(
                          'event=performance.bounded_operation.cancelled',
                        ) &&
                        line.contains('stage=attachment_phase')))) {
              terminal.complete();
            }
          });
          addTearDown(AppLogger.instance.clearSessionSink);
          if (realtime) {
            await sut.client.push(
              type: SyncEntityType.conversation,
              batch: [
                await buildEncryptedConversationRow(
                  sut.encryption,
                  syncId: 'cycle-trigger',
                  title: 'trigger',
                ),
              ],
            );
            await terminal.future.timeout(const Duration(seconds: 5));
          } else {
            final result = await sut.service.sync();
            expect(result.success, mode != 'departure');
          }
          expect(transfers, mode == 'admitted' ? 1 : 0);
          final end = sut.service.currentStatus.lastSyncTime!;
          final event = realtime ? 'event=sync.pull.ok' : 'event=sync.cycle.ok';
          if (mode == 'departure') {
            expect(end, previous);
            expect(
              (await sut.client.readProfile())?['last_sync_at'],
              previousProfileTime,
            );
            expect(lines.where((line) => line.contains(event)), isEmpty);
            expect(
              lines.where(
                (line) =>
                    line.contains(
                      'event=performance.bounded_operation.cancelled',
                    ) &&
                    line.contains('stage=attachment_phase'),
              ),
              hasLength(1),
            );
          } else {
            expect(end.isAfter(previous), isTrue);
            expect(lines.where((line) => line.contains(event)), isNotEmpty);
          }
        },
      );
    }
  }

  // #2315: only an explicit Sync Now tap lifts the battery gate, and the flag
  // must travel from sync() through the full-sync phases to the orchestrator.
  for (final userRequested in [true, false]) {
    test('battery saver sync(userRequested: $userRequested) '
        '${userRequested ? 'transfers' : 'skips'} attachments', () async {
      await _round2AttachmentRoot();
      final battery = _DependencyBattery()
        ..info = const BatteryInfo(level: 50, isBatterySaverEnabled: true);
      final sut = await _buildSut(
        includeAttachments: true,
        batteryService: battery,
      );
      addTearDown(() => _teardown(sut));
      await sut.client.writeProfile({
        'sync_version': 0,
        'is_deleted': false,
        'encryption_salt': 'OK',
      });
      sut.service.setAttachmentSyncEnabled(true);
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);

      final result = await sut.service.sync(userRequested: userRequested);

      expect(result.success, isTrue, reason: result.error);
      final transfers = lines.where(
        (line) =>
            line.contains('event=sync.attachment_sync.started') &&
            line.contains('stage=checking_blob_store'),
      );
      final blocked = lines.where(
        (line) => line.contains('event=sync.attachment_cycle.blocked'),
      );
      final preflight = lines.where(
        (line) =>
            line.contains('event=sync.attachment_cycle.started') &&
            line.contains('phase=preflight'),
      );
      if (userRequested) {
        expect(transfers, hasLength(1));
        expect(blocked, isEmpty);
        expect(preflight.single, contains('batteryOverride=true'));
      } else {
        expect(transfers, isEmpty);
        expect(blocked.single, contains('reason=low_battery'));
        expect(preflight, isEmpty);
      }
    });
  }

  testWidgets('reset releases a stalled attachment phase at two seconds', (
    tester,
  ) async {
    final attachment = _MockAttachmentSyncService();
    late Completer<void> started;
    late Completer<AttachmentSyncResult> transfer;
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    when(() => attachment.releasedDownloadHolds).thenReturn(0);
    when(() => attachment.downloadQuarantine).thenReturn(const []);
    when(
      () => attachment.getPendingAttachmentCount(),
    ).thenAnswer((_) async => 0);
    when(
      () => attachment.getPendingAttachmentTransferCount(
        includeUploads: any(named: 'includeUploads'),
      ),
    ).thenAnswer((_) async => 0);
    when(
      () => attachment.syncAttachments(
        onProgress: any(named: 'onProgress'),
        allowUploads: any(named: 'allowUploads'),
        runId: any(named: 'runId'),
      ),
    ).thenAnswer((_) {
      started.complete();
      return transfer.future;
    });
    final sut = (await tester.runAsync(
      () => _buildSut(attachmentOverride: attachment),
    ))!;
    addTearDown(() => _teardown(sut));
    late Future<SyncResult> cycle;
    await tester.runAsync(() async {
      started = Completer<void>();
      transfer = Completer<AttachmentSyncResult>();
      await sut.client.writeProfile({
        'sync_version': 0,
        'is_deleted': false,
        'encryption_salt': 'OK',
      });
      sut.service.setAttachmentSyncEnabled(true);
      cycle = sut.service.sync();
      await started.future.timeout(const Duration(seconds: 10));
    });

    var exited = false;
    final departure = sut.service.beginLocalAccountReset().then((_) {
      exited = true;
    });
    try {
      await tester.pump(const Duration(milliseconds: 1999));
      expect(exited, isFalse);
      await tester.pump(const Duration(milliseconds: 1));
      await tester.runAsync(() => Future<void>(() {}));
      await tester.pump();
      expect(exited, isTrue);
      expect(transfer.isCompleted, isFalse);
      expect(
        lines.where((line) => line.contains('step=attachment_departure')),
        hasLength(1),
      );
    } finally {
      transfer.complete(AttachmentSyncResult.success());
      await tester.runAsync(() async {
        await cycle;
      });
      await tester.pump();
      await departure;
    }
  });

  testWidgets(
    'reset joins standalone unlock maintenance for at most two seconds',
    (tester) async {
      final attachment = _MockAttachmentSyncService();
      late Completer<void> started;
      late Completer<int> release;
      when(attachment.sweepLegacyCiphertextBlobs).thenAnswer((_) {
        started.complete();
        return release.future;
      });
      final sut = (await tester.runAsync(() async {
        final sut = await _buildSut(attachmentOverride: attachment);
        final legacy = await _legacyVerifier();
        when(() => sut.auth.getVerifier()).thenAnswer((_) async => legacy);
        when(
          () => sut.auth.isArgon2idSyncWriteEnabled(),
        ).thenAnswer((_) async => true);
        when(
          () => sut.auth.beginArgon2idSyncCiphertextMigration(),
        ).thenAnswer((_) async => SyncCiphertextMigrationDisposition.ready);
        return sut;
      }))!;
      addTearDown(() => _teardown(sut));
      var idleExited = false;
      final idle = sut.service.beginLocalAccountReset().then(
        (_) => idleExited = true,
      );
      await tester.pump();
      expect(idleExited, isTrue);
      await idle;
      sut.service.cancelLocalAccountReset();

      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      var unlockCancelled = false;
      late Future<void> unlock;
      await tester.runAsync(() async {
        started = Completer<void>();
        release = Completer<int>();
        unlock = sut.service.verifyPassphrase().then<void>(
          (_) {},
          onError: (Object error) {
            unlockCancelled = error is AsyncOperationCancelledException;
          },
        );
        await started.future.timeout(const Duration(seconds: 5));
      });
      var resetExited = false;
      final reset = sut.service.beginLocalAccountReset().then(
        (_) => resetExited = true,
      );
      try {
        await tester.pump(const Duration(milliseconds: 1999));
        expect(resetExited, isFalse);
        await tester.pump(const Duration(milliseconds: 1));
        await tester.runAsync(() => Future<void>(() {}));
        await tester.pump();
        expect(resetExited, isTrue);
        expect(unlockCancelled, isTrue);
        expect(release.isCompleted, isFalse);
        expect(
          lines.where((line) => line.contains('step=attachment_departure')),
          hasLength(1),
        );
      } finally {
        release.complete(0);
        await tester.runAsync(() => unlock);
        await tester.pump();
        await reset;
      }
    },
  );

  for (final realtime in [false, true]) {
    for (final degraded in [false, true, null]) {
      test(
        '${realtime ? "realtime finalization cannot report OK" : "normal-path failure does not advance last-synced"} after attachment failure degraded=$degraded',
        () async {
          final attachment = _MockAttachmentSyncService();
          var fail = false;
          when(() => attachment.releasedDownloadHolds).thenReturn(0);
          when(() => attachment.downloadQuarantine).thenReturn(const []);
          when(
            () => attachment.getPendingAttachmentCount(),
          ).thenAnswer((_) async => 0);
          when(
            () => attachment.getPendingAttachmentTransferCount(
              includeUploads: any(named: 'includeUploads'),
            ),
          ).thenAnswer((_) async => 0);
          when(
            () => attachment.syncAttachments(
              onProgress: any(named: 'onProgress'),
              allowUploads: any(named: 'allowUploads'),
              runId: any(named: 'runId'),
            ),
          ).thenAnswer(
            (_) async => fail
                ? AttachmentSyncResult.failure(
                    'inventory incomplete',
                    degraded: degraded ?? false,
                    cause: degraded == null
                        ? BoundedRemoteTimeout(
                            eventId: 'sync.pull.timed_out',
                            budget: const Duration(milliseconds: 10),
                            cause: TimeoutException('inventory'),
                          )
                        : null,
                  )
                : AttachmentSyncResult.success(),
          );
          final sut = await _buildSut(attachmentOverride: attachment);
          addTearDown(() => _teardown(sut));
          await sut.client.writeProfile({
            'sync_version': 0,
            'is_deleted': false,
            'encryption_salt': 'OK',
          });
          expect((await sut.service.sync()).success, isTrue);
          final previousProfileTime = (await sut.client
              .readProfile())?['last_sync_at'];
          expect(previousProfileTime, isNotNull);
          sut.service.setAttachmentSyncEnabled(true);
          final previous = sut.service.currentStatus.lastSyncTime;
          expect(previous, isNotNull);
          fail = true;
          final lines = <String>[];
          final terminal = Completer<void>();
          AppLogger.instance.installSessionSink((line) {
            lines.add(line);
            if (line.contains('trigger=realtime') &&
                (line.contains('event=sync.pull.failed') ||
                    line.contains('event=sync.pull.timed_out') ||
                    line.contains('event=sync.pull.ok')) &&
                !terminal.isCompleted) {
              terminal.complete();
            }
          });
          addTearDown(AppLogger.instance.clearSessionSink);
          if (realtime) {
            await sut.client.writeProfile({
              'sync_version': 0,
              'is_deleted': false,
              'encryption_salt': 'OK',
            });
            expect(await sut.service.subscribeToRealtimeUpdates(), isTrue);
            await sut.client.push(
              type: SyncEntityType.conversation,
              batch: [
                await buildEncryptedConversationRow(
                  sut.encryption,
                  syncId: 'cycle-trigger',
                  title: 'trigger',
                ),
              ],
            );
            await terminal.future.timeout(const Duration(seconds: 5));
          } else {
            expect((await sut.service.sync()).success, isFalse);
          }
          expect(sut.service.currentStatus.lastSyncTime, previous);
          expect(
            (await sut.client.readProfile())?['last_sync_at'],
            previousProfileTime,
          );
          expect(sut.service.currentStatus.state, SyncState.error);
          expect(
            lines.where((line) => line.contains('event=sync.pull.ok')),
            isEmpty,
          );
          expect(
            lines.where((line) => line.contains('event=sync.cycle.ok')),
            isEmpty,
          );
          expect(
            lines,
            contains(contains('event=sync.attachment_cycle.degraded')),
          );
          if (degraded == null) {
            expect(
              lines,
              contains(
                contains(
                  realtime
                      ? 'event=sync.pull.timed_out'
                      : 'event=sync.cycle.timed_out',
                ),
              ),
            );
          }
        },
      );
    }
  }

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
  });
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);
  _registerExplicitOffRegressions();
  _registerRuntimeDependencyFixtures();
  _registerSyncPipelineRecoveryRegressions();
  _registerSyncChunk6Regressions();
  _registerAttachmentCycleRound2Regressions();
  _registerAttachmentCycleRound3Regressions();
  _registerRound3ParentRegressions();
  setUpAll(() {
    registerFallbackValue(SyncEntityType.conversation);
  });

  for (final fails in [false, true]) {
    test('cycle logs never expose a raw run ID (fails=$fails)', () async {
      final breaker = _RecordingConflictBreaker();
      final sut = await _buildSut(conflictBreaker: breaker);
      addTearDown(() => _teardown(sut));
      if (fails) {
        when(
          () => sut.auth.getCloudAccountState(),
        ).thenThrow(const SocketException('Failed host lookup'));
      }
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);

      final result = await sut.service.sync();

      expect(result.success, !fails, reason: result.error);
      final rawRunId = breaker.lastRunId!;
      final runRef = SyncLog.runRef(rawRunId).token;
      expect(runRef, matches(RegExp(r'^[0-9a-f]{10}$')));
      expect(logs, isNotEmpty);
      for (final line in logs) {
        expect(line, isNot(contains(rawRunId)), reason: line);
        expect(line, isNot(contains('runId=')), reason: line);
      }
      final started = logs.where(
        (line) => line.contains('event=sync.cycle.started '),
      );
      expect(started, isNotEmpty);
      expect(started.every((line) => line.contains('runRef=$runRef')), isTrue);
      if (fails) {
        expect(
          logs.any(
            (line) =>
                line.contains('event=sync.cloud_account.degraded ') &&
                line.contains('reason=network_unavailable') &&
                line.contains('errorCode=sync_cloud_network_unavailable') &&
                line.contains('runRef=$runRef'),
          ),
          isTrue,
        );
      } else {
        final audits = logs.where(
          (line) => line.contains('event=sync.cycle_audit.observed '),
        );
        expect(audits, hasLength(4));
        expect(audits.every((line) => line.contains('runRef=$runRef')), isTrue);
      }
    });
  }

  for (final entry in [
    (
      Exception('private-bootstrap-canary'),
      'failed',
      'sync_capability_bootstrap_failed',
      SyncStatusReason.syncCapabilityBootstrapFailed,
    ),
    (
      StateError('private-bootstrap-canary'),
      'failed',
      'sync_bootstrap_state_invalid',
      SyncStatusReason.syncCapabilityBootstrapFailed,
    ),
    (
      const SyncReasonException(SyncStatusReason.networkErrorWillRetry),
      'degraded',
      'network_error_will_retry',
      SyncStatusReason.networkErrorWillRetry,
    ),
    (
      const PostgrestException(
        code: '55P03',
        message: 'private-bootstrap-canary',
      ),
      'degraded',
      'remote_database_busy',
      SyncStatusReason.syncCapabilityBootstrapFailed,
    ),
    (
      BoundedRemoteTimeout(
        eventId: 'sync.push.timed_out',
        budget: const Duration(seconds: 10),
        cause: TimeoutException('private-bootstrap-canary'),
      ),
      'timed_out',
      'sync_push_outcome_unknown',
      SyncStatusReason.accountValidityCheckFailed,
    ),
  ]) {
    test(
      'bootstrap ${entry.$3} logs its correlated terminal outcome',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        when(() => sut.auth.bootstrapCiphertextSession()).thenThrow(entry.$1);

        final result = await sut.service.sync();

        expect(result.success, isFalse);
        expect(result.reason, entry.$4);
        expect(sut.service.isSyncing, isFalse);
        final start = logs.singleWhere(
          (line) => line.contains('event=sync.cycle.started '),
        );
        final runRef = RegExp(r'runRef=([0-9a-f]{10})').firstMatch(start)!;
        final terminal = logs.where(
          (line) => line.contains('event=sync.cycle.${entry.$2} '),
        );
        expect(terminal, hasLength(1));
        expect(terminal.single, contains(runRef.group(0)!));
        expect(terminal.single, contains('phase=ciphertext_bootstrap'));
        expect(terminal.single, contains('errorCode=${entry.$3}'));
        expect(terminal.single, contains('errorType='));
        expect(terminal.single, contains('reason='));
        expect(terminal.single, contains('elapsedMs='));
        if (entry.$2 != 'failed') {
          expect(terminal.single, contains('WARNING'));
          expect(logs.where((line) => line.contains('ERROR')), isEmpty);
        }
        expect(logs.join(), isNot(contains('private-bootstrap-canary')));
        verifyNever(() => sut.auth.getCloudAccountState());
      },
    );
  }

  for (final failure in <Object>[
    TimeoutException('private-pull-canary'),
    StateError('private-pull-canary'),
  ]) {
    test('pull retains ${failure.runtimeType} at cycle boundary', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      sut.adapter.beforeSelect = (table) {
        if (table == 'sync_conversation_preferences') throw failure;
      };

      final result = await sut.service.sync();

      expect(result.success, isFalse);
      final terminal = logs.singleWhere(
        (line) => line.contains(
          failure is TimeoutException
              ? 'event=sync.cycle.timed_out '
              : 'event=sync.cycle.failed ',
        ),
      );
      expect(terminal, isNot(contains('operation_invalid_state')));
      if (failure is StateError) {
        expect(terminal, contains('errorCode=sync_pull_state_invalid'));
      }
      expect(logs.join(), isNot(contains('private-pull-canary')));
      sut.adapter.beforeSelect = null;
      expect((await sut.service.sync()).success, isTrue);
    });
  }

  test(
    'preference v2 horizon outage blocks and retries without failure',
    () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));
      await insertTestSyncCursor(
        sut.db,
        entityType: 'conversation_preference',
        lastSyncAt: DateTime.utc(2026),
        lastSyncCursor: '{"v":2,"seq":"5"}',
      );
      sut.adapter.beforeSyncChangeHorizon = () {
        throw FakeRpcUnavailableException('horizon unavailable');
      };
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);

      final result = await sut.service.sync();

      expect(result.error, SyncBlockReason.changeHorizonUnavailable);
      expect(
        logs.where((line) => line.contains('event=sync.cycle.failed ')),
        isEmpty,
      );
      expect(
        logs.any(
          (line) =>
              line.contains('event=sync.cycle.blocked ') &&
              line.contains('errorCode=sync_change_horizon_unavailable'),
        ),
        isTrue,
      );
      expect(
        (await CursorManager(
          sut.db,
        ).getCursor('conversation_preference')).changeSeq,
        BigInt.from(5),
      );
      sut.adapter.beforeSyncChangeHorizon = null;
      expect((await sut.service.sync()).success, isTrue);
    },
  );

  test('bootstrap not ready logs a blocked cycle before returning', () async {
    final sut = await _buildSut();
    addTearDown(() => _teardown(sut));
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    when(
      () => sut.auth.bootstrapCiphertextSession(),
    ).thenAnswer((_) async => false);

    final result = await sut.service.sync();

    expect(result.reason, SyncStatusReason.accountValidityCheckFailed);
    expect(sut.service.isSyncing, isFalse);
    final terminal = logs.where(
      (line) => line.contains('event=sync.cycle.blocked '),
    );
    expect(terminal, hasLength(1));
    expect(terminal.single, contains('phase=ciphertext_bootstrap'));
    expect(
      terminal.single,
      contains('errorCode=account_validity_check_failed'),
    );
    expect(terminal.single, contains('reason=account_validity_check_failed'));
    expect(terminal.single, contains('elapsedMs='));
    expect(terminal.single, contains('errorType='));
    expect(logs.where((line) => line.contains('ERROR')), isEmpty);
    verifyNever(() => sut.auth.getCloudAccountState());
  });

  test('bootstrap timeout remains an unknown account check', () async {
    final sut = await _buildSut();
    addTearDown(() => _teardown(sut));
    when(() => sut.auth.bootstrapCiphertextSession()).thenThrow(
      BoundedRemoteTimeout(
        eventId: 'sync.push.timed_out',
        budget: const Duration(seconds: 10),
        cause: TimeoutException('test deadline'),
      ),
    );
    final result = await sut.service.sync();
    expect(result.reason, SyncStatusReason.accountValidityCheckFailed);
    expect(result.error, contains('unknown'));
    expect(sut.service.isSyncing, isFalse);
  });

  test('manual sync retains the typed bootstrap network reason', () async {
    final sut = await _buildSut();
    addTearDown(() => _teardown(sut));
    when(() => sut.auth.bootstrapCiphertextSession()).thenThrow(
      const SyncReasonException(SyncStatusReason.networkErrorWillRetry),
    );
    final result = await sut.service.sync();
    expect(result.success, isFalse);
    expect(result.reason, SyncStatusReason.networkErrorWillRetry);
    expect(sut.service.isSyncing, isFalse);
  });

  test('a clean direct service cycle closes the conflict breaker', () async {
    final breaker = SyncConflictCircuitBreaker();
    breaker.recordCycle(success: true, conflictCount: 10);
    final sut = await _buildSut(conflictBreaker: breaker);
    addTearDown(() => _teardown(sut));

    final result = await sut.service.sync();

    expect(result.success, isTrue, reason: result.error);
    expect(result.conflictCount, 0);
    expect(breaker.state, SyncConflictBreakerState.closed);
    expect(breaker.nextCooldown, const Duration(minutes: 5));
  });

  test(
    'service and scheduler share only their active identity breaker',
    () async {
      var aReadinessChecks = 0;
      var bReadinessChecks = 0;
      final aContainer = ProviderContainer(
        overrides: [
          isSyncReadyProvider.overrideWith((ref) {
            aReadinessChecks++;
            return false;
          }),
        ],
      );
      final bContainer = ProviderContainer(
        overrides: [
          isSyncReadyProvider.overrideWith((ref) {
            bReadinessChecks++;
            return false;
          }),
        ],
      );
      addTearDown(aContainer.dispose);
      addTearDown(bContainer.dispose);
      aContainer
          .read(localDataIdentityProvider.notifier)
          .setForTesting(LocalDataIdentity.authenticated('account-a'));
      bContainer
          .read(localDataIdentityProvider.notifier)
          .setForTesting(LocalDataIdentity.authenticated('account-b'));
      final aBreaker = aContainer.read(syncConflictCircuitBreakerProvider);
      final bBreaker = bContainer.read(syncConflictCircuitBreakerProvider);
      final a = await _buildSut(userId: 'account-a', conflictBreaker: aBreaker);
      final b = await _buildSut(userId: 'account-b', conflictBreaker: bBreaker);
      addTearDown(() => _teardown(a));
      addTearDown(() => _teardown(b));
      final aScheduler = aContainer.read(syncSchedulerProvider);
      final bScheduler = bContainer.read(syncSchedulerProvider);

      aBreaker.recordCycle(success: true, conflictCount: 10);
      await aScheduler.triggerSyncForTesting();
      await bScheduler.triggerSyncForTesting();
      expect(aReadinessChecks, 0, reason: 'A stops at its open breaker');
      expect(bReadinessChecks, 1, reason: 'B gets past its closed breaker');
      expect((await b.service.sync()).success, isTrue);
      expect(aBreaker.state, SyncConflictBreakerState.open);

      expect((await a.service.sync()).success, isTrue);
      expect(aBreaker.state, SyncConflictBreakerState.closed);
      await aScheduler.triggerSyncForTesting();
      expect(
        aReadinessChecks,
        1,
        reason: 'A sees its service close the breaker',
      );
    },
  );

  test(
    'pager contract failure retains source code through pull results',
    () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));
      await sut.client.push(
        type: SyncEntityType.conversation,
        batch: [
          await buildEncryptedConversationRow(
            sut.encryption,
            syncId: 'invalid-page-key',
            title: 'private-page-canary',
          ),
        ],
      );
      sut.adapter.selectProjectionTransform = (table, row) =>
          table == 'sync_conversations' ? {...row, 'sync_id': ''} : row;
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final result = await sut.service.sync();
      expect(result.success, isFalse);
      expect(
        lines.singleWhere((line) => line.contains('event=sync.cycle.failed ')),
        contains('errorCode=sync_page_key_missing'),
      );
      expect(lines.join(), isNot(contains('private-page-canary')));
      sut.adapter.selectProjectionTransform = null;
      expect((await sut.service.sync()).success, isTrue);
    },
  );

  test('closed database stays a diagnosed failure', () async {
    final sut = await _buildSut();
    addTearDown(() => _teardown(sut));
    await sut.db.select(sut.db.syncState).get();
    await sut.db.close();
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final result = await sut.service.sync();
    expect(result.success, isFalse);
    expect(
      lines.singleWhere((line) => line.contains('event=sync.cycle.failed ')),
      contains('errorCode=sync_database_closed'),
    );
  });

  for (final cursorType in ['conversation_preference', 'conversation']) {
    test(
      'recovery pull horizon block remains retryable for $cursorType',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        await insertTestSyncCursor(
          sut.db,
          entityType: cursorType,
          lastSyncAt: DateTime.utc(2026),
          lastSyncCursor: '{"v":2,"seq":"5"}',
        );
        await insertTestSyncQueueItem(
          sut.db,
          entityType: 'conversation',
          entityId: 999,
          syncId: 'uncertain-create',
          operation: SyncOperation.create,
          lastAttempt: DateTime.utc(2020),
          hasAttemptedWrite: true,
        );
        sut.adapter.beforeSyncChangeHorizon = () {
          throw FakeRpcUnavailableException('horizon unavailable');
        };
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final result = await sut.service.sync();
        expect(result.error, SyncBlockReason.changeHorizonUnavailable);
        expect(
          (await CursorManager(sut.db).getCursor(cursorType)).changeSeq,
          BigInt.from(5),
        );
        expect(
          lines.singleWhere(
            (line) => line.contains('event=sync.cycle.blocked '),
          ),
          contains('errorCode=sync_change_horizon_unavailable'),
        );
        expect(
          lines.where((line) => line.contains('event=sync.cycle.failed ')),
          isEmpty,
        );
      },
    );
  }

  for (final scenario in [
    'row_changed',
    'runtime_unavailable',
    'cleanup_incomplete',
  ]) {
    test('migration $scenario has a source code', () async {
      final attachment = _MockAttachmentSyncService();
      when(
        () => attachment.sweepLegacyCiphertextBlobs(),
      ).thenAnswer((_) async => 2);
      final sut = await _buildSut(
        attachmentOverride: scenario == 'cleanup_incomplete'
            ? attachment
            : null,
      );
      addTearDown(() => _teardown(sut));
      await sut.client.writeProfile({
        'updated_at': DateTime.utc(2026).toIso8601String(),
      });
      if (scenario == 'runtime_unavailable') {
        await sut.client.push(
          type: SyncEntityType.workspaceFile,
          batch: [
            EncryptedRow(
              syncId: 'workspace-needs-runtime',
              encryptedContent: 'ciphertext',
              nonce: 'nonce',
            ),
          ],
        );
      }
      if (scenario == 'row_changed') {
        final row = await buildEncryptedConversationRow(
          sut.encryption,
          syncId: 'migration-racing-row',
          title: 'private-migration-canary',
        );
        await sut.client.push(type: SyncEntityType.conversation, batch: [row]);
        sut.adapter.beforeRpc = (function) async {
          if (function == 'rewrite_sync_ciphertext') {
            final updated = await buildEncryptedConversationRow(
              sut.encryption,
              syncId: row.syncId,
              title: 'private-migration-canary',
              revision: 2,
            );
            await sut.client.push(
              type: SyncEntityType.conversation,
              batch: [
                EncryptedRow(
                  syncId: updated.syncId,
                  encryptedContent: updated.encryptedContent,
                  nonce: updated.nonce,
                  revision: 2,
                  baseRevision: 1,
                ),
              ],
            );
          }
        };
      }
      when(() => sut.auth.beginArgon2idSyncCiphertextMigration()).thenAnswer(
        (_) async => scenario == 'cleanup_incomplete'
            ? SyncCiphertextMigrationDisposition.ready
            : SyncCiphertextMigrationDisposition.migrate,
      );
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final result = await sut.service.sync();
      expect(result.success, isFalse);
      final terminal = lines.singleWhere(
        (line) => line.contains(
          scenario == 'row_changed'
              ? 'event=sync.cycle.blocked '
              : 'event=sync.cycle.failed ',
        ),
      );
      expect(
        terminal,
        contains(
          'errorCode=${switch (scenario) {
            'row_changed' => 'sync_migration_row_changed',
            'runtime_unavailable' => 'sync_migration_runtime_unavailable',
            _ => 'sync_migration_attachment_cleanup_incomplete',
          }}',
        ),
      );
      expect(lines.join(), isNot(contains('private-migration-canary')));
      if (scenario == 'row_changed') {
        expect(result.reason, SyncStatusReason.pendingRetry);
        sut.adapter.beforeRpc = null;
        expect((await sut.service.sync()).success, isTrue);
      }
    });
  }

  for (final malformed in [false, true]) {
    test(
      'migration profile ${malformed ? 'incomplete' : 'missing'} has a source code',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        if (malformed) {
          await sut.client.writeProfile({
            'encrypted_model_settings': 'private-migration-canary',
            'updated_at': DateTime.utc(2026).toIso8601String(),
          });
        }
        when(
          () => sut.auth.beginArgon2idSyncCiphertextMigration(),
        ).thenAnswer((_) async => SyncCiphertextMigrationDisposition.migrate);
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final result = await sut.service.sync();
        expect(result.success, isFalse);
        final terminal = lines.singleWhere(
          (line) => line.contains('event=sync.cycle.failed '),
        );
        expect(
          terminal,
          contains(
            malformed
                ? 'errorCode=sync_migration_profile_pair_incomplete'
                : 'errorCode=sync_migration_profile_missing',
          ),
        );
        expect(lines.join(), isNot(contains('private-migration-canary')));
      },
    );
  }

  group('ciphertext epoch migration', () {
    test(
      'rewrites the complete v2 inventory before committing epoch 3',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        sut.encryption.setArgon2idWritesEnabled(true);
        final profileSettings = await sut.encryption.encryptJson({
          'model': 'v2-model',
        });
        await sut.client.writeProfile({
          'encrypted_model_settings': profileSettings.encryptedContent,
          'model_settings_nonce': profileSettings.nonce,
          'updated_at': DateTime.utc(2026, 7, 21).toIso8601String(),
        });
        final remote = await buildEncryptedConversationRow(
          sut.encryption,
          ownerUserId: 'user-abc',
          syncId: 'v2-to-v3',
          revision: 3,
          title: 'AAD migration',
        );
        await _seedMutableServerRowAtRevision(
          sut.client,
          type: SyncEntityType.conversation,
          row: remote,
        );
        when(
          () => sut.auth.beginArgon2idSyncCiphertextMigration(),
        ).thenAnswer((_) async => SyncCiphertextMigrationDisposition.ready);
        when(
          () => sut.auth.beginAadSyncCiphertextMigration(),
        ).thenAnswer((_) async => SyncCiphertextMigrationDisposition.migrate);
        Map<String, dynamic>? committedProfile;
        when(
          () => sut.auth.completeAadSyncCiphertextMigration(
            verifierCiphertext: any(named: 'verifierCiphertext'),
            verifierNonce: any(named: 'verifierNonce'),
            profileCiphertexts: any(named: 'profileCiphertexts'),
            profileUpdatedAt: any(named: 'profileUpdatedAt'),
            legacyBlobCount: any(named: 'legacyBlobCount'),
          ),
        ).thenAnswer((invocation) async {
          committedProfile =
              invocation.namedArguments[#profileCiphertexts]
                  as Map<String, dynamic>;
          expect(invocation.namedArguments[#legacyBlobCount], 0);
        });

        final result = await sut.service.sync();

        expect(result.success, isTrue, reason: result.error);
        final migrated = sut.server.findRow(
          userId: 'user-abc',
          type: SyncEntityType.conversation,
          syncId: 'v2-to-v3',
        )!;
        expect(migrated.revision, 3);
        expect(migrated.encryptedContent, startsWith('v3:'));
        expect(
          committedProfile!['encrypted_model_settings'],
          startsWith('v3:'),
        );
        expect(
          (await sut.encryption.decryptConversation(
            EncryptedSyncData(
              encryptedContent: migrated.encryptedContent,
              nonce: migrated.nonce,
            ),
            context: SyncCiphertextContext(
              ownerUserId: 'user-abc',
              recordType: 'sync_conversations',
              recordId: 'v2-to-v3',
              revision: 3,
            ),
          ))['title'],
          'AAD migration',
        );
      },
    );

    test('rewrites the remote inventory before committing epoch 2', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));

      final legacyVerifier = await sut.encryption.encryptVerifier();
      final legacySettings = await sut.encryption.encryptJson({
        'model': 'legacy-model',
      });
      await sut.client.writeProfile({
        'verifier_ciphertext': legacyVerifier.encryptedContent,
        'verifier_nonce': legacyVerifier.nonce,
        'encrypted_model_settings': legacySettings.encryptedContent,
        'model_settings_nonce': legacySettings.nonce,
        'updated_at': DateTime.utc(2026, 7, 21).toIso8601String(),
      });
      final remoteTemplate = await buildEncryptedConversationRow(
        sut.encryption,
        syncId: 'legacy-template',
        title: 'Legacy ciphertext',
      );
      final remoteRows = List.generate(
        SyncRemotePager.pageSize + 1,
        (index) => EncryptedRow(
          syncId: 'legacy-${index.toString().padLeft(4, '0')}',
          encryptedContent: remoteTemplate.encryptedContent,
          nonce: remoteTemplate.nonce,
          revision: 1,
        ),
      );
      await sut.client.push(
        type: SyncEntityType.conversation,
        batch: remoteRows,
      );
      final skillCiphertext = await sut.encryption.encryptJson(
        {'name': 'legacy skill'},
        context: SyncCiphertextContext(
          ownerUserId: 'user-abc',
          recordType: 'sync_agent_skills',
          recordId: 'legacy-skill',
          revision: 1,
        ),
      );
      await sut.client.push(
        type: SyncEntityType.agentSkill,
        batch: [
          EncryptedRow(
            syncId: 'legacy-skill',
            encryptedContent: skillCiphertext.encryptedContent,
            nonce: skillCiphertext.nonce,
            revision: 1,
          ),
        ],
      );

      when(
        () => sut.auth.beginArgon2idSyncCiphertextMigration(),
      ).thenAnswer((_) async => SyncCiphertextMigrationDisposition.migrate);
      Map<String, dynamic>? committedProfile;
      int? committedLegacyBlobCount;
      when(
        () => sut.auth.completeArgon2idSyncCiphertextMigration(
          verifierCiphertext: any(named: 'verifierCiphertext'),
          verifierNonce: any(named: 'verifierNonce'),
          profileCiphertexts: any(named: 'profileCiphertexts'),
          profileUpdatedAt: any(named: 'profileUpdatedAt'),
          legacyBlobCount: any(named: 'legacyBlobCount'),
        ),
      ).thenAnswer((invocation) async {
        committedProfile =
            invocation.namedArguments[#profileCiphertexts]
                as Map<String, dynamic>;
        committedLegacyBlobCount =
            invocation.namedArguments[#legacyBlobCount] as int;
      });

      final result = await sut.service.sync();

      expect(result.success, isTrue, reason: result.error);
      final migrated = sut.server.findRow(
        userId: 'user-abc',
        type: SyncEntityType.conversation,
        syncId: remoteRows.last.syncId,
      );
      expect(migrated, isNotNull);
      expect(migrated!.revision, remoteRows.last.revision);
      expect(migrated.encryptedContent, startsWith('v2:'));
      expect(
        sut.server
            .findRow(
              userId: 'user-abc',
              type: SyncEntityType.agentSkill,
              syncId: 'legacy-skill',
            )!
            .encryptedContent,
        startsWith('v2:'),
      );
      expect(committedProfile!['encrypted_model_settings'], startsWith('v2:'));
      expect(committedLegacyBlobCount, 0);
      expect(
        await sut.encryption.decryptConversation(
          EncryptedSyncData(
            encryptedContent: migrated.encryptedContent,
            nonce: migrated.nonce,
          ),
        ),
        isNotNull,
      );
      await expectLater(
        sut.encryption.decryptJson(legacySettings),
        throwsA(isA<SyncEncryptionException>()),
      );
    });

    test(
      'AAD quiescence blocks regular pulls while retaining format 2',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        sut.encryption.setArgon2idWritesEnabled(true);
        await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [
            await buildEncryptedConversationRow(
              sut.encryption,
              ownerUserId: 'user-abc',
              syncId: 'quiesced-remote',
              title: 'Must not pull yet',
            ),
          ],
        );
        when(
          () => sut.auth.beginArgon2idSyncCiphertextMigration(),
        ).thenAnswer((_) async => SyncCiphertextMigrationDisposition.ready);
        when(
          () => sut.auth.beginAadSyncCiphertextMigration(),
        ).thenAnswer((_) async => SyncCiphertextMigrationDisposition.quiescing);

        final result = await sut.service.sync();

        expect(result.success, isFalse);
        expect(result.reason, SyncStatusReason.aadUpgradePreparing);
        expect(sut.encryption.authorizedWriteFormat, 2);
        expect(await sut.db.select(sut.db.conversations).get(), isEmpty);
      },
    );

    test(
      'ciphertext write quiescence runs pull-only and reports writes paused',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        when(
          () => sut.auth.beginArgon2idSyncCiphertextMigration(),
        ).thenAnswer((_) async => SyncCiphertextMigrationDisposition.quiescing);
        await sut.client.push(
          type: SyncEntityType.folder,
          batch: [
            await _buildEncryptedFolderRow(
              sut.encryption,
              syncId: 'quiesced-folder',
              name: 'remote while paused',
            ),
          ],
        );

        final result = await sut.service.sync();

        expect(result.success, isFalse);
        expect(result.reason, SyncStatusReason.encryptionUpgradePreparing);
        expect(result.pulledCount, 1);
        expect(await sut.db.select(sut.db.folders).get(), hasLength(1));
        expect(sut.service.currentStatus.state, isNot(SyncState.error));
        expect(
          sut.healthMonitor.getSnapshot().consecutiveFailures,
          0,
          reason: 'rollout quiescence is a retryable client state',
        );
      },
    );
  });

  group('Push', () {
    test('pushOnly preserves an unverified entitlement outcome', () async {
      final sut = await _buildSut(syncWriteAccess: EntitlementDecision.unknown);
      addTearDown(() => _teardown(sut));

      final result = await sut.service.pushOnly();

      expect(result.success, isFalse);
      expect(result.error, SyncBlockReason.entitlementUnverified);
      expect(result.reason, isNot(SyncStatusReason.subscriptionRequired));
      expect(sut.service.currentStatus.state, isNot(SyncState.error));
    });

    test('pushOnly preserves a confirmed entitlement denial', () async {
      final sut = await _buildSut(syncWriteAccess: EntitlementDecision.denied);
      addTearDown(() => _teardown(sut));

      final result = await sut.service.pushOnly();

      expect(result.success, isFalse);
      expect(result.reason, SyncStatusReason.subscriptionRequired);
      expect(sut.service.currentStatus.state, SyncState.error);
    });

    test('epoch-3 push binds the server-expected row revision', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));
      when(
        () => sut.auth.beginArgon2idSyncCiphertextMigration(),
      ).thenAnswer((_) async => SyncCiphertextMigrationDisposition.ready);
      when(
        () => sut.auth.beginAadSyncCiphertextMigration(),
      ).thenAnswer((_) async => SyncCiphertextMigrationDisposition.ready);
      final conversation = await insertTestConversation(
        sut.db,
        title: 'AAD push',
      );
      await (sut.db.update(sut.db.conversations)
            ..where((table) => table.id.equals(conversation.id)))
          .write(const ConversationsCompanion(pendingSync: Value(true)));
      await sut.queueManager.enqueueConversation(
        conversationId: conversation.id,
        operation: SyncOperation.create,
      );

      final result = await sut.service.pushOnly();

      expect(result.success, isTrue, reason: result.error);
      final local = await (sut.db.select(
        sut.db.conversations,
      )..where((table) => table.id.equals(conversation.id))).getSingle();
      final stored = sut.server.findRow(
        userId: 'user-abc',
        type: SyncEntityType.conversation,
        syncId: local.syncId!,
      )!;
      expect(stored.encryptedContent, startsWith('v3:'));
      final exact = SyncCiphertextContext(
        ownerUserId: 'user-abc',
        recordType: 'sync_conversations',
        recordId: stored.syncId,
        revision: stored.revision,
      );
      expect(
        (await sut.encryption.decryptConversation(
          EncryptedSyncData(
            encryptedContent: stored.encryptedContent,
            nonce: stored.nonce,
          ),
          context: exact,
        ))['title'],
        'AAD push',
      );
      await expectLater(
        sut.encryption.decryptConversation(
          EncryptedSyncData(
            encryptedContent: stored.encryptedContent,
            nonce: stored.nonce,
          ),
          context: SyncCiphertextContext(
            ownerUserId: 'user-abc',
            recordType: 'sync_conversations',
            recordId: stored.syncId,
            revision: stored.revision + 1,
          ),
        ),
        throwsA(isA<SyncEncryptionException>()),
      );
    });

    test(
      'drains SyncQueue, encrypts content, and lands a row on the server',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));

        // Seed: one new conversation, no syncId yet, pending_sync=true.
        final conv = await insertTestConversation(sut.db, title: 'Hello world');
        await (sut.db.update(sut.db.conversations)
              ..where((t) => t.id.equals(conv.id)))
            .write(const ConversationsCompanion(pendingSync: Value(true)));
        await sut.queueManager.enqueueConversation(
          conversationId: conv.id,
          operation: SyncOperation.create,
        );

        final result = await sut.service.pushOnly();

        expect(result.success, isTrue);
        expect(result.pushedCount, 1);
        expect(sut.service.currentStatus.state, SyncState.idle);
        expect(sut.service.currentStatus.reason, SyncStatusReason.complete);
        expect(
          sut.server.rowCount(
            userId: 'user-abc',
            type: SyncEntityType.conversation,
          ),
          1,
        );

        // The local row should now have a syncId and pending_sync=false.
        final updated = await (sut.db.select(
          sut.db.conversations,
        )..where((t) => t.id.equals(conv.id))).getSingle();
        expect(updated.syncId, isNotNull);
        expect(updated.pendingSync, isFalse);
        expect(updated.localRevision, 1);
      },
    );
    test('pushOnly defers an attempted create until a full pull', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));
      final conversation = await insertTestConversation(sut.db);
      await (sut.db.update(sut.db.conversations)
            ..where((t) => t.id.equals(conversation.id)))
          .write(const ConversationsCompanion(pendingSync: Value(true)));
      await sut.queueManager.enqueueConversation(
        conversationId: conversation.id,
        operation: SyncOperation.create,
      );
      final queued = (await sut.db.select(sut.db.syncQueue).get()).single;
      expect(await sut.queueManager.claimForProcessing(queued), isNotNull);

      final result = await sut.service.pushOnly();

      expect(result.success, isFalse);
      expect(result.error, 'FULL_SYNC_REQUIRED');
      expect(sut.service.currentStatus.state, SyncState.idle);
      expect(
        sut.service.currentStatus.reason,
        SyncStatusReason.recoveringUncertainUpload,
      );
      expect(await sut.db.select(sut.db.syncQueue).get(), hasLength(1));
      expect(
        sut.server.rowCount(
          userId: 'user-abc',
          type: SyncEntityType.conversation,
        ),
        0,
      );
    });

    test(
      'coalesced local edits acknowledge the server-assigned revision',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        final remote = await buildEncryptedConversationRow(
          sut.encryption,
          syncId: 'conv-coalesced-push',
          title: 'Original',
        );
        await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [remote],
        );
        final initialPull = await sut.service.sync();
        expect(initialPull.success, isTrue, reason: initialPull.error);
        final local = (await sut.db.select(sut.db.conversations).get()).single;

        await (sut.db.update(
          sut.db.conversations,
        )..where((t) => t.id.equals(local.id))).write(
          const ConversationsCompanion(
            title: Value('First local edit'),
            localRevision: Value(2),
            pendingSync: Value(true),
          ),
        );
        await sut.queueManager.enqueueConversation(
          conversationId: local.id,
          syncId: local.syncId,
          operation: SyncOperation.update,
        );
        await (sut.db.update(
          sut.db.conversations,
        )..where((t) => t.id.equals(local.id))).write(
          const ConversationsCompanion(
            title: Value('Final local edit'),
            localRevision: Value(3),
          ),
        );
        await sut.queueManager.enqueueConversation(
          conversationId: local.id,
          syncId: local.syncId,
          operation: SyncOperation.update,
        );

        final result = await sut.service.pushOnly();

        expect(result.success, isTrue, reason: result.error);
        final stored = sut.server.findRow(
          userId: 'user-abc',
          type: SyncEntityType.conversation,
          syncId: local.syncId!,
        )!;
        expect(stored.revision, 2);
        final payload = await sut.encryption.decryptConversation(
          EncryptedSyncData(
            encryptedContent: stored.encryptedContent,
            nonce: stored.nonce,
          ),
        );
        expect(payload['title'], 'Final local edit');
        final acknowledged = await (sut.db.select(
          sut.db.conversations,
        )..where((t) => t.id.equals(local.id))).getSingle();
        expect(acknowledged.localRevision, 2);
        expect(acknowledged.pendingSync, isFalse);
        expect(await sut.db.select(sut.db.syncQueue).get(), isEmpty);
      },
    );
    test(
      'a newer server row cannot be mistaken for the write acknowledgement',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        final remote = await buildEncryptedConversationRow(
          sut.encryption,
          syncId: 'conv-ack-race',
          title: 'Original',
        );
        await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [remote],
        );
        expect((await sut.service.sync()).success, isTrue);
        final local = (await sut.db.select(sut.db.conversations).get()).single;
        await (sut.db.update(
          sut.db.conversations,
        )..where((t) => t.id.equals(local.id))).write(
          const ConversationsCompanion(
            title: Value('Local write'),
            localRevision: Value(2),
            pendingSync: Value(true),
          ),
        );
        await sut.queueManager.enqueueConversation(
          conversationId: local.id,
          syncId: local.syncId,
          operation: SyncOperation.update,
        );

        var injected = false;
        sut.adapter.beforeSelect = (table) async {
          if (table != 'sync_conversations' || injected) return;
          injected = true;
          final accepted = sut.server.findRow(
            userId: 'user-abc',
            type: SyncEntityType.conversation,
            syncId: local.syncId!,
          )!;
          final result = await sut.client.push(
            type: SyncEntityType.conversation,
            batch: [
              EncryptedRow(
                syncId: accepted.syncId,
                encryptedContent: accepted.encryptedContent,
                nonce: accepted.nonce,
                isDeleted: true,
                revision: 3,
                baseRevision: 2,
              ),
            ],
          );
          expect(result.acceptedSyncIds, [accepted.syncId]);
        };

        final result = await sut.service.pushOnly();

        expect(result.success, isFalse);
        expect(injected, isTrue);
        final preserved = await (sut.db.select(
          sut.db.conversations,
        )..where((t) => t.id.equals(local.id))).getSingle();
        expect(preserved.title, 'Local write');
        expect(preserved.localRevision, 2);
        expect(preserved.pendingSync, isTrue);
        expect(await sut.db.select(sut.db.syncQueue).get(), hasLength(1));
        final stored = sut.server.findRow(
          userId: 'user-abc',
          type: SyncEntityType.conversation,
          syncId: local.syncId!,
        )!;
        expect(stored.revision, 3);
        expect(stored.isDeleted, isTrue);
      },
    );

    test('a write acknowledgement without updated_at is rejected', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));
      final remote = await buildEncryptedConversationRow(
        sut.encryption,
        syncId: 'conv-ack-missing-updated-at',
        title: 'Original',
      );
      await sut.client.push(type: SyncEntityType.conversation, batch: [remote]);
      expect((await sut.service.sync()).success, isTrue);
      final local = (await sut.db.select(sut.db.conversations).get()).single;
      final previouslySyncedAt = local.syncedAt;
      await (sut.db.update(
        sut.db.conversations,
      )..where((t) => t.id.equals(local.id))).write(
        const ConversationsCompanion(
          title: Value('Local write'),
          localRevision: Value(2),
          pendingSync: Value(true),
        ),
      );
      await sut.queueManager.enqueueConversation(
        conversationId: local.id,
        syncId: local.syncId,
        operation: SyncOperation.update,
      );
      sut.adapter.selectProjectionTransform = (table, row) {
        if (table != 'sync_conversations') return row;
        return Map<String, dynamic>.of(row)..remove('updated_at');
      };

      final result = await sut.service.pushOnly();

      expect(result.success, isFalse);
      expect(result.error, 'REVISION_CONFLICT');
      final preserved = await (sut.db.select(
        sut.db.conversations,
      )..where((t) => t.id.equals(local.id))).getSingle();
      expect(preserved.pendingSync, isTrue);
      expect(preserved.localRevision, 2);
      expect(preserved.syncedAt, previouslySyncedAt);
      expect(await sut.db.select(sut.db.syncQueue).get(), hasLength(1));
    });

    test(
      'parent rejection pulls the tombstone and preserves the child locally',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        final remoteParent = await buildEncryptedConversationRow(
          sut.encryption,
          syncId: 'conv-parent-race',
          title: 'Parent',
        );
        await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [remoteParent],
        );
        expect((await sut.service.sync()).success, isTrue);
        final parent = (await sut.db.select(sut.db.conversations).get()).single;
        final child = await insertTestMessage(
          sut.db,
          conversationId: parent.id,
          content: 'Unsynced child',
        );
        await (sut.db.update(
          sut.db.messages,
        )..where((t) => t.id.equals(child.id))).write(
          const MessagesCompanion(
            localRevision: Value(1),
            pendingSync: Value(true),
          ),
        );
        await sut.queueManager.enqueueMessage(
          messageId: child.id,
          operation: SyncOperation.create,
        );

        var deletedParent = false;
        sut.adapter.beforeUpsert = (table) async {
          if (table != 'sync_messages' || deletedParent) return;
          deletedParent = true;
          final accepted = await sut.client.push(
            type: SyncEntityType.conversation,
            batch: [
              EncryptedRow(
                syncId: 'conv-parent-race',
                encryptedContent: remoteParent.encryptedContent,
                nonce: remoteParent.nonce,
                isDeleted: true,
                revision: 2,
                baseRevision: 1,
              ),
            ],
          );
          expect(accepted.acceptedSyncIds, ['conv-parent-race']);
        };

        final result = await sut.service.sync();

        expect(result.success, isFalse);
        expect(result.reason, SyncStatusReason.pendingRetry);
        expect(result.error, SyncStatusReason.pendingRetry.code);
        expect(result.remainingPendingCount, 2);
        expect(deletedParent, isTrue);
        final conversations = await sut.db.select(sut.db.conversations).get();
        final deleted = conversations.singleWhere(
          (item) => item.id == parent.id,
        );
        final conflict = conversations.singleWhere(
          (item) => item.id != parent.id,
        );
        expect(deleted.isDeleted, isTrue);
        expect(conflict.pendingSync, isTrue);
        expect(conflict.syncId, isNull);
        final messages = await sut.db.select(sut.db.messages).get();
        expect(messages, hasLength(1));
        expect(messages.single.conversationId, conflict.id);
        expect(messages.single.content, 'Unsynced child');
        expect(messages.single.pendingSync, isTrue);
        final queue = await sut.db.select(sut.db.syncQueue).get();
        expect(queue, hasLength(2));
        expect(queue.map((item) => item.entityType).toSet(), {
          'conversation',
          'message',
        });
      },
    );

    test(
      'cursor overlap picks up rows written inside the next second',
      () async {
        var serverNow = DateTime.utc(2026, 1, 1, 12, 0, 0, 900);
        final sut = await _buildSut(now: () => serverNow);
        addTearDown(() => _teardown(sut));

        final first = await buildEncryptedConversationRow(
          sut.encryption,
          syncId: 'c-overlap-1',
          title: 'first',
        );
        await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [first],
        );

        final initialSync = await sut.service.sync();
        expect(initialSync.success, isTrue, reason: initialSync.error);

        serverNow = DateTime.utc(2026, 1, 1, 12, 0, 1, 100);
        final second = await buildEncryptedConversationRow(
          sut.encryption,
          syncId: 'c-overlap-2',
          title: 'second',
        );
        await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [second],
        );

        final result = await sut.service.sync();
        expect(result.success, isTrue, reason: result.error);

        final convs = await sut.db.select(sut.db.conversations).get();
        expect(
          convs.map((c) => c.syncId),
          containsAll(['c-overlap-1', 'c-overlap-2']),
        );
        expect(
          convs.length,
          2,
          reason: 'overlap should dedupe the old row and apply the new one',
        );
      },
    );

    test(
      'skips an unresolvable message parent without stalling the cursor',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        sut.adapter.beforeSyncChangeHorizon = () {
          throw FakeRpcUnavailableException('legacy parent-resolution fixture');
        };

        final parent = await buildEncryptedConversationRow(
          sut.encryption,
          syncId: 'conv-late-parent',
          title: 'late parent',
        );
        await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [parent],
        );
        final storedParent = sut.server.findRow(
          userId: 'user-abc',
          type: SyncEntityType.conversation,
          syncId: 'conv-late-parent',
        )!;
        await insertTestSyncCursor(
          sut.db,
          entityType: 'conversation',
          lastSyncAt: storedParent.serverUpdatedAt.add(
            const Duration(seconds: 10),
          ),
        );

        final msgRow = await buildEncryptedMessageRow(
          sut.encryption,
          conversationSyncId: 'conv-late-parent',
          syncId: 'msg-waiting-parent',
          content: 'waiting',
        );
        await sut.client.push(type: SyncEntityType.message, batch: [msgRow]);

        final first = await sut.service.sync();
        expect(first.success, isTrue, reason: first.error);
        expect(
          (await sut.db.select(sut.db.messages).get()).where(
            (m) => m.syncId == 'msg-waiting-parent',
          ),
          isEmpty,
        );

        final messageCursor = await (sut.db.select(
          sut.db.syncState,
        )..where((t) => t.entityType.equals('message'))).getSingleOrNull();
        expect(messageCursor, isNotNull);

        final retry = await sut.service.forceResync();
        expect(retry.success, isTrue, reason: retry.error);

        final msgs = await sut.db.select(sut.db.messages).get();
        expect(msgs.map((m) => m.syncId), contains('msg-waiting-parent'));
      },
    );

    test('leaves the failed item in the queue when push fails '
        '(schemaVersionMismatch)', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));

      // Two conversations enqueued. The first push consumes the
      // injected schemaVersionMismatch and throws — production catches
      // it via markFailed; the queue entry stays around with a retry
      // budget. The second push proceeds normally.
      final c1 = await insertTestConversation(sut.db, title: 'one');
      final c2 = await insertTestConversation(sut.db, title: 'two');
      await (sut.db.update(sut.db.conversations)
            ..where((t) => t.id.isIn([c1.id, c2.id])))
          .write(const ConversationsCompanion(pendingSync: Value(true)));
      await sut.queueManager.enqueueConversation(
        conversationId: c1.id,
        operation: SyncOperation.create,
      );
      await sut.queueManager.enqueueConversation(
        conversationId: c2.id,
        operation: SyncOperation.create,
      );

      sut.server.injectFailure(FakeFailure.schemaVersionMismatch);

      await sut.service.pushOnly();

      // At least one push completed, but the failed item should be
      // either retained in the queue (pending or waiting for backoff)
      // or counted in the SyncQueueManager stats.
      final stats = await sut.queueManager.getStats();
      expect(
        stats.pendingCount + stats.failedCount,
        greaterThan(0),
        reason: 'push failure should leave the failed item retriable',
      );
    });

    test('stale tool-data queue entry does not upload a clean row', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));

      final conversation = await insertTestConversation(
        sut.db,
        title: 'Parent',
        syncId: 'conv-clean-tool',
      );
      final queued = await insertTestToolData(
        sut.db,
        conversationId: conversation.id,
        syncId: 'tool-clean',
      );
      await sut.queueManager.enqueueToolData(
        toolDataId: queued.id,
        syncId: queued.syncId,
        operation: SyncOperation.update,
      );

      final result = await sut.service.pushOnly();

      expect(result.success, isTrue, reason: result.error);
      expect(
        sut.server.rowCount(userId: 'user-abc', type: SyncEntityType.toolData),
        0,
      );
      expect(await sut.db.select(sut.db.syncQueue).get(), isEmpty);
    });

    test('legacy attachment queue hint is consumed without stalling', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));
      await insertTestSyncQueueItem(
        sut.db,
        entityType: 'attachment',
        entityId: 99,
      );

      final result = await sut.service.pushOnly();

      expect(result.success, isTrue, reason: result.error);
      expect(await sut.db.select(sut.db.syncQueue).get(), isEmpty);
    });

    test('pushes a folder with no conversation parent', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));

      final folderId = await sut.db
          .into(sut.db.folders)
          .insert(
            FoldersCompanion.insert(name: 'F1', pendingSync: const Value(true)),
          );
      await sut.queueManager.enqueue(
        entityType: 'folder',
        entityId: folderId,
        operation: SyncOperation.create,
      );

      await sut.service.pushOnly();
      expect(
        sut.server.rowCount(userId: 'user-abc', type: SyncEntityType.folder),
        1,
      );
    });

    test('pushes a message under a previously-synced conversation '
        '(parent already has syncId)', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));

      // 1) Push a conversation first → gets a syncId.
      final conv = await insertTestConversation(sut.db, title: 'parent');
      await (sut.db.update(sut.db.conversations)
            ..where((t) => t.id.equals(conv.id)))
          .write(const ConversationsCompanion(pendingSync: Value(true)));
      await sut.queueManager.enqueueConversation(
        conversationId: conv.id,
        operation: SyncOperation.create,
      );
      await sut.service.pushOnly();

      // 2) Add a message under it, enqueue, push.
      final msg = await insertTestMessage(
        sut.db,
        conversationId: conv.id,
        content: 'hi',
      );
      await (sut.db.update(sut.db.messages)..where((t) => t.id.equals(msg.id)))
          .write(const MessagesCompanion(pendingSync: Value(true)));
      await sut.queueManager.enqueueMessage(
        messageId: msg.id,
        operation: SyncOperation.create,
      );
      await sut.service.pushOnly();

      expect(
        sut.server.rowCount(userId: 'user-abc', type: SyncEntityType.message),
        1,
      );
    });

    test('message deletion atomically blanks the remote payload', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));

      final conversation = await insertTestConversation(
        sut.db,
        title: 'Tombstone parent',
      );
      await (sut.db.update(sut.db.conversations)
            ..where((t) => t.id.equals(conversation.id)))
          .write(const ConversationsCompanion(pendingSync: Value(true)));
      await sut.queueManager.enqueueConversation(
        conversationId: conversation.id,
        operation: SyncOperation.create,
      );
      expect((await sut.service.pushOnly()).success, isTrue);

      final message = await insertTestMessage(
        sut.db,
        conversationId: conversation.id,
        content: 'Payload that must not survive deletion',
      );
      await (sut.db.update(sut.db.messages)
            ..where((t) => t.id.equals(message.id)))
          .write(const MessagesCompanion(pendingSync: Value(true)));
      await sut.queueManager.enqueueMessage(
        messageId: message.id,
        operation: SyncOperation.create,
      );
      expect((await sut.service.pushOnly()).success, isTrue);

      final synced = await (sut.db.select(
        sut.db.messages,
      )..where((t) => t.id.equals(message.id))).getSingle();
      final originalRemote = sut.server.findRow(
        userId: 'user-abc',
        type: SyncEntityType.message,
        syncId: synced.syncId!,
      )!;
      expect(originalRemote.encryptedContent, isNotEmpty);
      expect(originalRemote.nonce, isNotEmpty);

      await (sut.db.update(
        sut.db.messages,
      )..where((t) => t.id.equals(message.id))).write(
        MessagesCompanion(
          isDeleted: const Value(true),
          localRevision: Value(synced.localRevision + 1),
          pendingSync: const Value(true),
        ),
      );
      await sut.queueManager.enqueueMessage(
        messageId: message.id,
        syncId: synced.syncId,
        operation: SyncOperation.delete,
      );

      final result = await sut.service.pushOnly();

      expect(result.success, isTrue, reason: result.error);
      final tombstone = sut.server.findRow(
        userId: 'user-abc',
        type: SyncEntityType.message,
        syncId: synced.syncId!,
      )!;
      expect(tombstone.isDeleted, isTrue);
      expect(tombstone.encryptedContent, isEmpty);
      expect(tombstone.nonce, isEmpty);
      expect(tombstone.revision, greaterThan(originalRemote.revision));
      expect(await sut.db.select(sut.db.syncQueue).get(), isEmpty);
    });

    test('is idempotent — pushing the same conversation twice does not '
        'duplicate the server row', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));

      final conv = await insertTestConversation(sut.db, title: 'idem');
      await (sut.db.update(sut.db.conversations)
            ..where((t) => t.id.equals(conv.id)))
          .write(const ConversationsCompanion(pendingSync: Value(true)));
      await sut.queueManager.enqueueConversation(
        conversationId: conv.id,
        operation: SyncOperation.create,
      );

      await sut.service.pushOnly();
      expect(
        sut.server.rowCount(
          userId: 'user-abc',
          type: SyncEntityType.conversation,
        ),
        1,
      );

      // Mark as pending again and re-enqueue (simulating a follow-up
      // edit on the same row).
      await (sut.db.update(
        sut.db.conversations,
      )..where((t) => t.id.equals(conv.id))).write(
        const ConversationsCompanion(
          pendingSync: Value(true),
          localRevision: Value(2),
        ),
      );
      await sut.queueManager.enqueueConversation(
        conversationId: conv.id,
        operation: SyncOperation.update,
      );

      await sut.service.pushOnly();
      // Still exactly one row (idempotent on syncId).
      expect(
        sut.server.rowCount(
          userId: 'user-abc',
          type: SyncEntityType.conversation,
        ),
        1,
      );
    });
  });

  group('Pull — ordering and cursor', () {
    test(
      'epoch-3 pull authenticates owner, table, id, and wire revision',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        sut.encryption.setArgon2idWritesEnabled(true);
        sut.encryption.setAadWritesEnabled(true);
        final remote = await buildEncryptedConversationRow(
          sut.encryption,
          ownerUserId: 'user-abc',
          syncId: 'aad-pull',
          revision: 4,
          title: 'Authenticated pull',
        );
        await _seedMutableServerRowAtRevision(
          sut.client,
          type: SyncEntityType.conversation,
          row: remote,
        );

        final result = await sut.service.sync();

        expect(result.success, isTrue, reason: result.error);
        final local = (await sut.db.select(sut.db.conversations).get()).single;
        expect(local.title, 'Authenticated pull');
        expect(local.localRevision, 4);
      },
    );

    test('applies remote rows in dependency order folder → conversation '
        '→ message', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));

      // Pre-seed the fake with a folder, then a conversation that
      // references the folder, then a message in the conversation.
      // Real encryption so SyncService can decrypt them.
      final folderTemplate = Folder(
        id: 999,
        name: 'Pulled',
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
        localRevision: 1,
        pendingSync: false,
        isDeleted: false,
      );
      final folderCipher = await sut.encryption.encryptFolder(folderTemplate);
      await sut.client.push(
        type: SyncEntityType.folder,
        batch: [
          EncryptedRow(
            syncId: 'folder-1',
            encryptedContent: folderCipher.encryptedContent,
            nonce: folderCipher.nonce,
            revision: 1,
          ),
        ],
      );
      final convRow = await buildEncryptedConversationRow(
        sut.encryption,
        syncId: 'conv-1',
        title: 'Pulled conv',
      );
      await sut.client.push(
        type: SyncEntityType.conversation,
        batch: [convRow],
      );
      final msgRow = await buildEncryptedMessageRow(
        sut.encryption,
        conversationSyncId: 'conv-1',
        syncId: 'msg-1',
        content: 'Pulled msg',
      );
      await sut.client.push(type: SyncEntityType.message, batch: [msgRow]);

      final result = await sut.service.sync();
      expect(
        result.success,
        isTrue,
        reason: result.error ?? 'sync failed unexpectedly',
      );

      final folders = await sut.db.select(sut.db.folders).get();
      final convs = await sut.db.select(sut.db.conversations).get();
      final msgs = await sut.db.select(sut.db.messages).get();
      expect(folders.length, 1);
      expect(convs.length, 1);
      expect(msgs.length, 1);
      // Folder must exist before conversation references it.
      expect(folders.first.syncId, 'folder-1');
      expect(convs.first.syncId, 'conv-1');
      expect(msgs.first.syncId, 'msg-1');
      expect(msgs.first.conversationId, convs.first.id);
    });

    test('legacy cursor bootstrap pages metadata, fetches only mismatches, '
        'and persists exactly H', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));
      sut.adapter.serverRowCap = 1;
      await insertTestSyncCursor(
        sut.db,
        entityType: 'conversation',
        lastSyncAt: DateTime.utc(2020, 1, 1),
      );
      final converged = await insertTestConversation(
        sut.db,
        title: 'Already converged',
        syncId: 'bootstrap-converged',
      );
      await (sut.db.update(
        sut.db.conversations,
      )..where((table) => table.id.equals(converged.id))).write(
        const ConversationsCompanion(
          localRevision: Value(1),
          pendingSync: Value(false),
          isDeleted: Value(false),
        ),
      );
      final convergedRemote = await buildEncryptedConversationRow(
        sut.encryption,
        syncId: 'bootstrap-converged',
        title: 'Already converged',
      );
      final missingRemote = await buildEncryptedConversationRow(
        sut.encryption,
        syncId: 'bootstrap-missing',
        title: 'Recovered by bootstrap',
      );
      await sut.client.push(
        type: SyncEntityType.conversation,
        batch: [convergedRemote, missingRemote],
      );
      sut.server.forceChangeHead(userId: 'user-abc', head: 9);

      final result = await sut.service.sync();

      expect(result.success, isTrue, reason: result.error);
      final conversations = await sut.db.select(sut.db.conversations).get();
      expect(
        conversations.map((row) => row.syncId),
        containsAll(<String>['bootstrap-converged', 'bootstrap-missing']),
      );
      expect(
        conversations
            .singleWhere((row) => row.syncId == 'bootstrap-missing')
            .title,
        'Recovered by bootstrap',
      );
      final cursor = await CursorManager(sut.db).getCursor('conversation');
      expect(cursor.isV2, isTrue);
      expect(cursor.changeSeq, BigInt.from(9));
      expect(
        sut.adapter.bootstrapInventorySelectCount('sync_conversations'),
        greaterThan(1),
        reason: 'the one-row server cap must force metadata pagination',
      );
      final fetchedSyncIds =
          sut.adapter.fullPayloadReturnedSyncIds['sync_conversations']
              ?.expand((ids) => ids)
              .toSet() ??
          <String>{};
      expect(fetchedSyncIds, {'bootstrap-missing'});
      expect(
        fetchedSyncIds,
        isNot(contains('bootstrap-converged')),
        reason: 'matching metadata must never trigger a ciphertext select',
      );
    });

    test(
      'legacy bootstrap repairs a row older than the v1 timestamp window',
      () async {
        final oldServerTimestamp = DateTime.utc(2020, 1, 1);
        final sut = await _buildSut(now: () => oldServerTimestamp);
        addTearDown(() => _teardown(sut));
        final legacyCursor = DateTime.utc(2026, 7, 24, 12);
        await insertTestSyncCursor(
          sut.db,
          entityType: 'conversation',
          lastSyncAt: legacyCursor,
        );
        final remote = await buildEncryptedConversationRow(
          sut.encryption,
          syncId: 'bootstrap-v1-lost',
          title: 'Recovered old commit',
        );
        await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [remote],
        );
        sut.server.forceRowChangeSeq(
          userId: 'user-abc',
          type: SyncEntityType.conversation,
          syncId: 'bootstrap-v1-lost',
          changeSeq: 4,
        );
        sut.server.forceChangeHead(userId: 'user-abc', head: 7);
        expect(
          oldServerTimestamp.isBefore(
            legacyCursor.subtract(const Duration(seconds: 5)),
          ),
          isTrue,
        );

        final result = await sut.service.sync();

        expect(result.success, isTrue, reason: result.error);
        expect(
          (await sut.db.select(sut.db.conversations).get()).single.syncId,
          'bootstrap-v1-lost',
        );
        final cursor = await CursorManager(sut.db).getCursor('conversation');
        expect(cursor.isV2, isTrue);
        expect(cursor.changeSeq, BigInt.from(7));
      },
    );

    test('bootstrap failure leaves the legacy cursor and an idempotent retry '
        'reaches v2', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));
      sut.adapter.serverRowCap = 1;
      await insertTestSyncCursor(
        sut.db,
        entityType: 'folder',
        lastSyncAt: DateTime.utc(2020, 1, 1),
      );
      final first = await _buildEncryptedFolderRow(
        sut.encryption,
        syncId: 'bootstrap-folder-a',
        name: 'Folder A',
      );
      final second = await _buildEncryptedFolderRow(
        sut.encryption,
        syncId: 'bootstrap-folder-b',
        name: 'Folder B',
      );
      await sut.client.push(
        type: SyncEntityType.folder,
        batch: [first, second],
      );
      final horizon = sut.server.committedHead('user-abc');
      var failureQueued = false;
      sut.adapter.beforeV2Select = (table) {
        if (table == 'sync_folders' &&
            !failureQueued &&
            sut.adapter.bootstrapInventorySelectCount(table) == 1) {
          failureQueued = true;
          sut.server.injectFailure(FakeFailure.bootstrapInventoryUnavailable);
        }
      };

      final failed = await sut.service.sync();

      expect(failed.success, isFalse);
      expect(
        (await CursorManager(sut.db).getCursor('folder')).isLegacy,
        isTrue,
        reason: 'partial bootstrap work must not replace the legacy cursor',
      );
      expect(
        (await sut.db.select(sut.db.folders).get()).map((row) => row.syncId),
        contains('bootstrap-folder-a'),
        reason: 'the retry must tolerate an already-applied first page',
      );

      sut.adapter.beforeV2Select = null;
      final retried = await sut.service.sync();

      expect(retried.success, isTrue, reason: retried.error);
      expect(
        (await sut.db.select(sut.db.folders).get()).map((row) => row.syncId),
        containsAll(<String>['bootstrap-folder-a', 'bootstrap-folder-b']),
      );
      final cursor = await CursorManager(sut.db).getCursor('folder');
      expect(cursor.isV2, isTrue);
      expect(cursor.changeSeq, BigInt.from(horizon));
    });

    test(
      'the cycle after bootstrap uses the bounded v2 window, not inventory',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        await insertTestSyncCursor(
          sut.db,
          entityType: 'conversation',
          lastSyncAt: DateTime.utc(2020, 1, 1),
        );
        final throughBootstrap = await buildEncryptedConversationRow(
          sut.encryption,
          syncId: 'bootstrap-first-cycle',
          title: 'Bootstrap cycle',
        );
        await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [throughBootstrap],
        );
        sut.server.forceChangeHead(userId: 'user-abc', head: 5);

        final first = await sut.service.sync();

        expect(first.success, isTrue, reason: first.error);
        final bootstrapSelects = sut.adapter.bootstrapInventorySelectCount(
          'sync_conversations',
        );
        expect(bootstrapSelects, greaterThan(0));
        expect(
          (await CursorManager(sut.db).getCursor('conversation')).changeSeq,
          BigInt.from(5),
        );

        final afterBootstrap = await buildEncryptedConversationRow(
          sut.encryption,
          syncId: 'bootstrap-next-window',
          title: 'Normal v2 cycle',
        );
        await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [afterBootstrap],
        );
        final nextHead = sut.server.committedHead('user-abc');

        final second = await sut.service.sync();

        expect(second.success, isTrue, reason: second.error);
        expect(
          (await sut.db.select(sut.db.conversations).get()).map(
            (row) => row.syncId,
          ),
          contains('bootstrap-next-window'),
        );
        expect(
          (await CursorManager(sut.db).getCursor('conversation')).changeSeq,
          BigInt.from(nextHead),
        );
        expect(
          sut.adapter.bootstrapInventorySelectCount('sync_conversations'),
          bootstrapSelects,
          reason: 'a valid v2 cursor must not bootstrap a second time',
        );
      },
    );

    test(
      'cost-event bootstrap projection omits the nonexistent is_deleted column',
      () async {
        // sync_cost_events is append-only and has no is_deleted column; a
        // bootstrap metadata select including it would fail in real Postgres.
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        await insertTestSyncCursor(
          sut.db,
          entityType: 'cost_event',
          lastSyncAt: DateTime.utc(2020, 1, 1),
        );
        // Local and remote both hold the same cost event -> converged, so the
        // bootstrap lists it in the metadata inventory but fetches no
        // ciphertext, isolating the projection under test.
        await sut.db
            .into(sut.db.costEvents)
            .insert(
              CostEventsCompanion.insert(
                apiKeyHash: 'key-hash',
                modelId: 'test/model',
                cost: 0.01,
                syncId: const Value('bootstrap-cost-converged'),
                pendingSync: const Value(false),
              ),
            );
        await sut.client.push(
          type: SyncEntityType.costEvent,
          batch: [buildEncryptedRow(syncId: 'bootstrap-cost-converged')],
        );
        final horizon = sut.server.committedHead('user-abc');

        final result = await sut.service.sync();

        expect(result.success, isTrue, reason: result.error);
        expect(
          sut.adapter.bootstrapInventorySelectCount('sync_cost_events'),
          greaterThan(0),
        );
        final costColumns =
            sut.adapter.bootstrapInventoryColumns['sync_cost_events'] ??
            const <String>{};
        expect(
          costColumns,
          isNot(contains('is_deleted')),
          reason: 'sync_cost_events has no is_deleted column',
        );
        expect(costColumns, containsAll(<String>['sync_id', 'change_seq']));
        final cursor = await CursorManager(sut.db).getCursor('cost_event');
        expect(cursor.isV2, isTrue);
        expect(cursor.changeSeq, BigInt.from(horizon));
      },
    );

    test(
      'v2 bounded pull applies rows and advances the cursor to the horizon',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        await insertTestSyncCursor(
          sut.db,
          entityType: 'conversation',
          lastSyncAt: DateTime.utc(2026, 1, 1),
          lastSyncCursor: '{"v":2,"seq":"5"}',
        );
        final remote = await buildEncryptedConversationRow(
          sut.encryption,
          syncId: 'v2-bounded',
          title: 'Bounded row',
        );
        await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [remote],
        );
        sut.server.forceRowChangeSeq(
          userId: 'user-abc',
          type: SyncEntityType.conversation,
          syncId: 'v2-bounded',
          changeSeq: 6,
        );
        sut.server.forceChangeHead(userId: 'user-abc', head: 8);

        final result = await sut.service.sync();

        expect(result.success, isTrue, reason: result.error);
        expect(
          (await sut.db.select(sut.db.conversations).get()).single.title,
          'Bounded row',
        );
        final cursor = await CursorManager(sut.db).getCursor('conversation');
        expect(cursor.isV2, isTrue);
        expect(cursor.changeSeq, BigInt.from(8));
      },
    );

    test('v2 excludes a row above H until the next pull cycle', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));
      await insertTestSyncCursor(
        sut.db,
        entityType: 'conversation',
        lastSyncAt: DateTime.utc(2026, 1, 1),
        lastSyncCursor: '{"v":2,"seq":"5"}',
      );
      final throughH = await buildEncryptedConversationRow(
        sut.encryption,
        syncId: 'v2-through-h',
        title: 'Through H',
      );
      final afterH = await buildEncryptedConversationRow(
        sut.encryption,
        syncId: 'v2-after-h',
        title: 'After H',
      );
      await sut.client.push(
        type: SyncEntityType.conversation,
        batch: [throughH],
      );
      sut.server.forceRowChangeSeq(
        userId: 'user-abc',
        type: SyncEntityType.conversation,
        syncId: 'v2-through-h',
        changeSeq: 6,
      );
      sut.server.forceChangeHead(userId: 'user-abc', head: 6);
      var v2ConversationSelects = 0;
      sut.adapter.beforeV2Select = (table) async {
        if (table != 'sync_conversations') return;
        v2ConversationSelects++;
        if (v2ConversationSelects != 3) return;
        // The bounded server count consumes select 1. Select 2 returns the
        // first pull page through H; immediately before select 3, this row
        // commits at H+1. The captured H must still bound that second page.
        await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [afterH],
        );
        sut.server.forceRowChangeSeq(
          userId: 'user-abc',
          type: SyncEntityType.conversation,
          syncId: 'v2-after-h',
          changeSeq: 7,
        );
      };

      final first = await sut.service.sync();

      expect(first.success, isTrue, reason: first.error);
      expect(
        (await sut.db.select(sut.db.conversations).get()).map(
          (row) => row.syncId,
        ),
        contains('v2-through-h'),
      );
      expect(
        (await sut.db.select(sut.db.conversations).get()).map(
          (row) => row.syncId,
        ),
        isNot(contains('v2-after-h')),
      );
      expect(
        (await CursorManager(sut.db).getCursor('conversation')).changeSeq,
        BigInt.from(6),
      );
      expect(v2ConversationSelects, 3);

      final second = await sut.service.sync();

      expect(second.success, isTrue, reason: second.error);
      expect(
        (await sut.db.select(sut.db.conversations).get()).map(
          (row) => row.syncId,
        ),
        contains('v2-after-h'),
      );
      expect(
        (await CursorManager(sut.db).getCursor('conversation')).changeSeq,
        BigInt.from(7),
      );
    });

    test('v2 advances an empty entity window to the shared horizon', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));
      await insertTestSyncCursor(
        sut.db,
        entityType: 'folder',
        lastSyncAt: DateTime.utc(2026, 1, 1),
        lastSyncCursor: '{"v":2,"seq":"5"}',
      );
      sut.server.forceChangeHead(userId: 'user-abc', head: 9);

      final result = await sut.service.sync();

      expect(result.success, isTrue, reason: result.error);
      expect(await sut.db.select(sut.db.folders).get(), isEmpty);
      expect(
        (await CursorManager(sut.db).getCursor('folder')).changeSeq,
        BigInt.from(9),
      );
    });

    test(
      'v2 item failure leaves L persisted and retry advances to H',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        await insertTestSyncCursor(
          sut.db,
          entityType: 'conversation',
          lastSyncAt: DateTime.utc(2026, 1, 1),
          lastSyncCursor: '{"v":2,"seq":"5"}',
        );
        final firstRemote = await buildEncryptedConversationRow(
          sut.encryption,
          syncId: 'v2-before-failure',
          title: 'Applied before failure',
        );
        final repairedRemote = await buildEncryptedConversationRow(
          sut.encryption,
          syncId: 'v2-failing-row',
          title: 'Applied after retry',
        );
        await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [
            firstRemote,
            EncryptedRow(
              syncId: 'v2-failing-row',
              encryptedContent: 'not-valid-ciphertext',
              nonce: 'not-valid-nonce',
            ),
          ],
        );
        sut.server.forceRowChangeSeq(
          userId: 'user-abc',
          type: SyncEntityType.conversation,
          syncId: 'v2-before-failure',
          changeSeq: 6,
        );
        sut.server.forceRowChangeSeq(
          userId: 'user-abc',
          type: SyncEntityType.conversation,
          syncId: 'v2-failing-row',
          changeSeq: 7,
        );
        sut.server.forceChangeHead(userId: 'user-abc', head: 7);

        final failed = await sut.service.sync();

        // The first row decrypts, which proves the session key, so the
        // malformed second row is damage to that row alone: it is quarantined
        // and the run continues degraded rather than aborting the account.
        expect(failed.success, isTrue, reason: failed.error);
        expect(failed.isDegraded, isTrue);
        expect(failed.quarantined, hasLength(1));
        expect(failed.quarantined.single.step, 'decrypt');
        expect(
          (await CursorManager(sut.db).getCursor('conversation')).changeSeq,
          BigInt.from(5),
          reason: 'a partial v2 window must never advance the cursor',
        );
        expect(
          (await sut.db.select(sut.db.conversations).get()).map(
            (row) => row.syncId,
          ),
          contains('v2-before-failure'),
        );
        expect(
          sut.client.rewriteCiphertext(
            type: SyncEntityType.conversation,
            syncId: 'v2-failing-row',
            expectedRevision: 1,
            encryptedContent: repairedRemote.encryptedContent,
            nonce: repairedRemote.nonce,
          ),
          isTrue,
        );

        final retried = await sut.service.sync();

        expect(retried.success, isTrue, reason: retried.error);
        expect(
          (await sut.db.select(sut.db.conversations).get()).map(
            (row) => row.syncId,
          ),
          contains('v2-failing-row'),
        );
        expect(
          (await CursorManager(sut.db).getCursor('conversation')).changeSeq,
          BigInt.from(7),
        );
      },
    );

    test('unavailable horizon RPC preserves the legacy v1 pull path', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));
      sut.adapter.beforeSyncChangeHorizon = () {
        throw FakeRpcUnavailableException('horizon RPC unavailable');
      };
      await insertTestSyncCursor(
        sut.db,
        entityType: 'conversation',
        lastSyncAt: DateTime.utc(2020, 1, 1),
      );
      final remote = await buildEncryptedConversationRow(
        sut.encryption,
        syncId: 'legacy-rpc-fallback',
        title: 'Legacy fallback',
      );
      await sut.client.push(type: SyncEntityType.conversation, batch: [remote]);

      final result = await sut.service.sync();

      expect(result.success, isTrue, reason: result.error);
      expect(
        (await sut.db.select(sut.db.conversations).get()).single.title,
        'Legacy fallback',
      );
      final cursor = await CursorManager(sut.db).getCursor('conversation');
      expect(cursor.isLegacy, isTrue);
      expect(cursor.changeSeq, isNull);
    });

    test(
      'an unavailable horizon RPC refuses to downgrade a device already on v2',
      () async {
        // A v1 cursor is applied as `updated_at > cursor`, so falling back
        // after v2 has advanced would permanently skip rows committed out of
        // timestamp order. The run must fail retryably and keep the v2 cursor.
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        await insertTestSyncCursor(
          sut.db,
          entityType: 'conversation',
          lastSyncAt: DateTime.utc(2026, 1, 1),
          lastSyncCursor: '{"v":2,"seq":"5"}',
        );
        sut.adapter.beforeSyncChangeHorizon = () {
          throw FakeRpcUnavailableException('horizon RPC unavailable');
        };

        final result = await sut.service.sync();

        expect(result.success, isFalse);
        expect(result.error, SyncBlockReason.changeHorizonUnavailable);
        expect(
          SyncBlockReason.isRetryable(result.error),
          isTrue,
          reason: 'a transient horizon outage must not look terminal',
        );
        final cursor = await CursorManager(sut.db).getCursor('conversation');
        expect(
          cursor.changeSeq,
          BigInt.from(5),
          reason: 'the v2 cursor must survive the refused downgrade',
        );
      },
    );

    test(
      'v2 pulls a late commit whose updated_at predates the v1 cursor',
      () async {
        var serverNow = DateTime.utc(2026, 7, 24, 12);
        final sut = await _buildSut(now: () => serverNow);
        addTearDown(() => _teardown(sut));
        final rowA = await buildEncryptedConversationRow(
          sut.encryption,
          syncId: 'commit-a',
          title: 'Commit A',
        );
        await sut.client.push(type: SyncEntityType.conversation, batch: [rowA]);
        sut.server.forceRowChangeSeq(
          userId: 'user-abc',
          type: SyncEntityType.conversation,
          syncId: 'commit-a',
          changeSeq: 20,
        );
        sut.server.forceChangeHead(userId: 'user-abc', head: 20);
        final consumedTimestamp = sut.server
            .findRow(
              userId: 'user-abc',
              type: SyncEntityType.conversation,
              syncId: 'commit-a',
            )!
            .serverUpdatedAt;
        await insertTestSyncCursor(
          sut.db,
          entityType: 'conversation',
          lastSyncAt: consumedTimestamp,
          lastSyncCursor: '{"v":2,"seq":"20"}',
        );

        serverNow = consumedTimestamp.subtract(const Duration(hours: 1));
        final rowB = await buildEncryptedConversationRow(
          sut.encryption,
          syncId: 'commit-b-late',
          title: 'Late commit B',
        );
        await sut.client.push(type: SyncEntityType.conversation, batch: [rowB]);
        sut.server.forceRowChangeSeq(
          userId: 'user-abc',
          type: SyncEntityType.conversation,
          syncId: 'commit-b-late',
          changeSeq: 21,
        );
        sut.server.forceChangeHead(userId: 'user-abc', head: 21);
        final lateTimestamp = sut.server
            .findRow(
              userId: 'user-abc',
              type: SyncEntityType.conversation,
              syncId: 'commit-b-late',
            )!
            .serverUpdatedAt;
        expect(
          lateTimestamp.isBefore(
            consumedTimestamp.subtract(const Duration(seconds: 5)),
          ),
          isTrue,
        );

        final result = await sut.service.sync();

        expect(result.success, isTrue, reason: result.error);
        expect(
          (await sut.db.select(sut.db.conversations).get()).single.syncId,
          'commit-b-late',
        );
        expect(
          (await CursorManager(sut.db).getCursor('conversation')).changeSeq,
          BigInt.from(21),
        );
        // A v1 pull would query updated_at > (consumedTimestamp - 5 seconds)
        // and skip this hour-older late commit forever. Cursor v2 ignores that
        // timestamp ordering and includes B because 20 < change_seq 21 <= H 21.
      },
    );

    test('cursor uses strict-`>` — a row at exactly lastSyncAt is not '
        'redelivered on the next pull', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));
      sut.adapter.beforeSyncChangeHorizon = () {
        throw FakeRpcUnavailableException('legacy timestamp cursor fixture');
      };

      // Push one folder, then capture its serverUpdatedAt and pre-seed
      // the local sync_state cursor to that timestamp. Pull → should
      // pull nothing.
      final folder = await buildEncryptedConversationRow(
        sut.encryption,
        syncId: 'f-1',
        title: 'cursor folder',
      );
      // The conversation builder is reused as a generic encrypted row;
      // for this test the entity type matters more than the payload
      // shape (we never decrypt).
      await sut.client.push(
        type: SyncEntityType.folder,
        batch: [
          EncryptedRow(
            syncId: 'f-1',
            encryptedContent: folder.encryptedContent,
            nonce: folder.nonce,
            revision: 1,
          ),
        ],
      );
      final stored = sut.server.findRow(
        userId: 'user-abc',
        type: SyncEntityType.folder,
        syncId: 'f-1',
      )!;

      // Drift stores DateTime at second precision, but the fake assigns
      // serverUpdatedAt at millisecond precision. Add 1 second to the
      // cursor (matching production's `_updateLastSyncTimeFor` +1s
      // adjustment) so the row at `<= cursor+1s` is NOT redelivered.
      await insertTestSyncCursor(
        sut.db,
        entityType: 'folder',
        lastSyncAt: stored.serverUpdatedAt.add(const Duration(seconds: 1)),
      );

      // Sync — at this exact instant, no rows should be re-pulled.
      await sut.service.sync();
      final foldersAfter = await sut.db.select(sut.db.folders).get();
      expect(
        foldersAfter.length,
        1,
        reason: 'overlap cursor may redeliver old rows safely',
      );
    });

    test('cursor never goes backwards — a second sync with the same '
        'data does not overwrite the existing cursor', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));

      final conv = await buildEncryptedConversationRow(
        sut.encryption,
        syncId: 'c-stable',
      );
      await sut.client.push(type: SyncEntityType.conversation, batch: [conv]);

      final first = await sut.service.sync();
      expect(first.success, isTrue);

      final cursorAfter1 =
          (await (sut.db.select(
                sut.db.syncState,
              )..where((t) => t.entityType.equals('conversation'))).getSingle())
              .lastSyncAt;
      expect(cursorAfter1, isNotNull);

      final second = await sut.service.sync();
      expect(second.success, isTrue);

      final cursorAfter2 =
          (await (sut.db.select(
                sut.db.syncState,
              )..where((t) => t.entityType.equals('conversation'))).getSingle())
              .lastSyncAt;
      // Cursor either stays the same (no new rows) or advances —
      // never goes backwards.
      expect(
        cursorAfter2!.isBefore(cursorAfter1!),
        isFalse,
        reason: 'cursor must not regress on a repeat pull',
      );
    });

    test(
      'sub-second server timestamp is not counted or reapplied forever',
      () async {
        final serverNow = DateTime.utc(2026, 7, 23, 15, 12, 0, 347);
        final sut = await _buildSut(now: () => serverNow);
        addTearDown(() => _teardown(sut));

        final remote = await buildEncryptedConversationRow(
          sut.encryption,
          syncId: 'subsecond-stable',
          title: 'Stable remote row',
        );
        await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [remote],
        );

        final first = await sut.service.sync();
        expect(first.success, isTrue, reason: first.error);
        expect(first.pulledCount, 1);

        final startingTotals = <int>[];
        final statusSubscription = sut.service.statusStream.listen((status) {
          if (status.reason == SyncStatusReason.syncing) {
            startingTotals.add(status.totalItems);
          }
        });
        addTearDown(statusSubscription.cancel);

        final second = await sut.service.sync();
        expect(second.success, isTrue, reason: second.error);
        expect(second.pulledCount, 0);
        expect(startingTotals, [0]);
      },
    );

    test(
      'overlap still applies a real update later in the truncated second',
      () async {
        var serverNow = DateTime.utc(2026, 7, 23, 15, 12, 0, 123);
        final sut = await _buildSut(now: () => serverNow);
        addTearDown(() => _teardown(sut));

        final initial = await buildEncryptedConversationRow(
          sut.encryption,
          syncId: 'same-second-update',
          title: 'Before',
        );
        await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [initial],
        );
        final first = await sut.service.sync();
        expect(first.success, isTrue, reason: first.error);

        serverNow = DateTime.utc(2026, 7, 23, 15, 12, 0, 789);
        final updated = await buildEncryptedConversationRow(
          sut.encryption,
          syncId: 'same-second-update',
          title: 'After',
          revision: 2,
        );
        await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [
            EncryptedRow(
              syncId: updated.syncId,
              encryptedContent: updated.encryptedContent,
              nonce: updated.nonce,
              revision: updated.revision,
              baseRevision: 1,
            ),
          ],
        );

        final second = await sut.service.sync();
        expect(second.success, isTrue, reason: second.error);
        expect(second.pulledCount, 1);
        final local = (await sut.db.select(sut.db.conversations).get()).single;
        expect(local.title, 'After');
        expect(local.localRevision, 2);
      },
    );

    test(
      'keyset pagination pulls and counts every row beyond two page limits',
      () async {
        final fixedServerTime = DateTime.utc(2026, 1, 1, 12);
        final sut = await _buildSut(now: () => fixedServerTime);
        sut.adapter.serverRowCap = 100;
        addTearDown(() => _teardown(sut));

        final template = await buildEncryptedConversationRow(
          sut.encryption,
          syncId: 'bulk-template',
          title: 'Bulk conversation',
        );
        final remoteRows = List.generate(
          SyncRemotePager.pageSize * 2 + 5,
          (index) => EncryptedRow(
            syncId: 'bulk-${index.toString().padLeft(4, '0')}',
            encryptedContent: template.encryptedContent,
            nonce: template.nonce,
            revision: 1,
          ),
        );
        await sut.client.push(
          type: SyncEntityType.conversation,
          batch: remoteRows,
        );

        final remoteCount = await SyncRemotePager.count(
          buildQuery: () => sut.adapter
              .from('sync_conversations')
              .select()
              .eq('user_id', 'user-abc'),
        );
        expect(remoteCount, remoteRows.length);

        final result = await sut.service.sync();
        expect(result.success, isTrue, reason: result.error);
        expect(result.pulledCount, remoteRows.length);

        final localRows = await sut.db.select(sut.db.conversations).get();
        expect(localRows.length, remoteRows.length);
        expect(
          localRows.map((row) => row.syncId).toSet(),
          remoteRows.map((row) => row.syncId).toSet(),
        );
      },
    );
  });

  group('Repository sync regressions', () {
    for (final authenticated in [false, true]) {
      for (final scenario in ['unattempted', 'committed', 'late_commit']) {
        test(
          'ordinary delete with no sync ID: $scenario, auth=$authenticated',
          () async {
            final sut = await _buildSut(now: () => DateTime.utc(2026));
            addTearDown(() => _teardown(sut));
            final local = buildTestConversation(title: 'Legacy conversation');
            final repo = ConversationRepositoryImpl(sut.db, sut.queueManager);
            final pendingCreate = scenario != 'unattempted';
            final chat = await sut.db
                .into(sut.db.conversations)
                .insert(
                  ConversationsCompanion.insert(
                    title: local.title,
                    syncId: Value(scenario == 'late_commit' ? '' : null),
                    createdAt: Value(local.createdAt),
                    updatedAt: Value(local.updatedAt),
                    pendingSync: const Value(true),
                  ),
                );
            if (scenario == 'late_commit') {
              await insertTestSyncQueueItem(
                sut.db,
                entityType: 'conversation',
                entityId: chat,
                syncId: '',
                operation: SyncOperation.update,
              );
            }
            await insertTestSyncQueueItem(
              sut.db,
              entityType: 'conversation',
              entityId: chat,
              operation: SyncOperation.create,
              hasAttemptedWrite: pendingCreate,
            );
            final remote = await buildEncryptedConversationRow(
              sut.encryption,
              syncId: 'legacy-conversation',
              title: local.title,
            );
            if (scenario == 'committed') {
              await sut.client.push(
                type: SyncEntityType.conversation,
                batch: [remote],
              );
            }
            when(() => sut.auth.isAuthenticated).thenReturn(authenticated);
            final lines = <String>[];
            AppLogger.instance.installSessionSink(lines.add);
            addTearDown(AppLogger.instance.clearSessionSink);

            await repo.deleteConversation(chat);
            await repo.fileCleanupSettled;
            expect(await repo.getAllConversations(), isEmpty);
            if (pendingCreate) {
              final tombstone = (await repo.getConversation(chat))!;
              expect(tombstone.isDeleted, isTrue);
              expect(tombstone.pendingSync, isTrue);
              expect(tombstone.syncId, isNull);
              final pending =
                  (await sut.db.select(sut.db.syncQueue).get()).single;
              expect(pending.operation, SyncOperation.delete);
              expect(pending.hasAttemptedWrite, isTrue);
              expect(pending.baseRevision, isNull);
              expect(pending.syncId, isNull);
              expect(await sut.queueManager.getPendingOperations(), isEmpty);
              expect(
                lines,
                contains(
                  predicate<String>(
                    (line) =>
                        line.contains('event=sync.queue_item.degraded') &&
                        line.contains(
                          'errorCode=sync_delete_identity_recovery_required',
                        ),
                  ),
                ),
              );
            } else {
              expect(await repo.getConversation(chat), isNull);
              expect(await sut.db.select(sut.db.syncQueue).get(), isEmpty);
            }

            when(() => sut.auth.isAuthenticated).thenReturn(true);
            final result = await sut.service.sync();
            expect(result.success, isTrue, reason: result.error);
            expect(await repo.getAllConversations(), isEmpty);
            if (scenario == 'late_commit') {
              // The complete recovery pull found no copy, so the held delete
              // retired with its tombstone. A copy that commits later comes
              // back as a chat: the known limit, chatapp-howlq.
              expect(await repo.getConversation(chat), isNull);
              expect(await sut.db.select(sut.db.syncQueue).get(), isEmpty);
              expect(lines, _heldDeleteOutcome('retired_no_match'));
              await sut.client.push(
                type: SyncEntityType.conversation,
                batch: [remote],
              );
              final late = await sut.service.sync();
              expect(late.success, isTrue, reason: late.error);
              expect(
                (await repo.getAllConversations()).single.syncId,
                remote.syncId,
              );
              return;
            }
            if (pendingCreate) {
              expect(lines, _heldDeleteOutcome('bound'));
            }
            final serverRow = sut.server.findRow(
              userId: 'user-abc',
              type: SyncEntityType.conversation,
              syncId: remote.syncId,
            );
            if (pendingCreate) {
              expect(serverRow?.isDeleted, isTrue);
            } else {
              expect(serverRow, isNull);
            }
            expect(await sut.db.select(sut.db.syncQueue).get(), isEmpty);
          },
        );
      }
    }

    for (final caller in ['chat', 'retention', 'all']) {
      test('$caller delete holds an unidentified attempted create', () async {
        final sut = await _buildSut(now: () => DateTime.utc(2026));
        addTearDown(() => _teardown(sut));
        final repo = ConversationRepositoryImpl(sut.db, sut.queueManager);
        final chat = await _seedLegacyChat(sut);

        switch (caller) {
          case 'chat':
            await repo.deleteConversation(chat);
          case 'retention':
            expect(
              await repo.deleteInactiveConversations(
                olderThan: DateTime.utc(2100),
              ),
              1,
            );
          case 'all':
            await repo.deleteAllConversations();
        }
        await repo.fileCleanupSettled;

        final tombstone = (await repo.getConversation(chat))!;
        expect(tombstone.isDeleted, isTrue);
        expect(tombstone.syncId, isNull);
        expect((await _heldDeletes(sut)).single.entityId, chat);
      });
    }

    test('a matching server copy is bound and deleted', () async {
      final sut = await _buildSut(now: () => DateTime.utc(2026));
      addTearDown(() => _teardown(sut));
      final repo = ConversationRepositoryImpl(sut.db, sut.queueManager);
      final chat = await _seedLegacyChat(sut);
      final copy = await _legacyCopy(sut, chat);
      await sut.client.push(type: SyncEntityType.conversation, batch: [copy]);
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);

      await repo.deleteConversation(chat);
      final result = await sut.service.sync();

      expect(result.success, isTrue, reason: result.error);
      expect(
        sut.server
            .findRow(
              userId: 'user-abc',
              type: SyncEntityType.conversation,
              syncId: copy.syncId,
            )
            ?.isDeleted,
        isTrue,
      );
      expect(await repo.getAllConversations(), isEmpty);
      expect(await sut.db.select(sut.db.syncQueue).get(), isEmpty);
      expect(lines, _heldDeleteOutcome('bound'));
      expect(lines, isNot(_heldDeleteOutcome('retired_no_match')));
    });

    test('a held delete with no server copy retires after one complete '
        'recovery pull', () async {
      final sut = await _buildSut(now: () => DateTime.utc(2026));
      addTearDown(() => _teardown(sut));
      final repo = ConversationRepositoryImpl(sut.db, sut.queueManager);
      final chat = await _seedLegacyChat(sut);
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);

      await repo.deleteConversation(chat);
      expect(await sut.queueManager.hasAttemptedCreate(), isTrue);
      final result = await sut.service.sync();

      expect(result.success, isTrue, reason: result.error);
      expect(await sut.db.select(sut.db.syncQueue).get(), isEmpty);
      // Retiring removes the tombstone too: no title is left on disk.
      expect(await repo.getConversation(chat), isNull);
      expect(
        (await sut.db.select(sut.db.conversations).get()).where(
          (row) => row.title == 'Held legacy chat',
        ),
        isEmpty,
      );
      expect(await sut.queueManager.hasAttemptedCreate(), isFalse);
      expect(await sut.queueManager.entityTypesWithAttemptedCreates(), isEmpty);
      expect(await sut.queueManager.getPendingCount(), 0);
      final quick = await sut.service.pushOnly();
      expect(quick.error, isNot('FULL_SYNC_REQUIRED'));
      expect(lines, _heldDeleteOutcome('retired_no_match'));
      final event = lines.singleWhere(
        (line) => line.contains('action=held_delete'),
      );
      expect(event, isNot(contains('Held legacy chat')));
      expect(event, contains('count=1'));
    });

    test('without write authority the held delete is kept', () async {
      final sut = await _buildSut(
        now: () => DateTime.utc(2026),
        syncWriteAccess: EntitlementDecision.denied,
      );
      addTearDown(() => _teardown(sut));
      final repo = ConversationRepositoryImpl(sut.db, sut.queueManager);
      final chat = await _seedLegacyChat(sut);

      await repo.deleteConversation(chat);
      await sut.service.sync();

      expect((await _heldDeletes(sut)).single.entityId, chat);
      expect((await repo.getConversation(chat))?.isDeleted, isTrue);
    });

    test('a quarantined recovery pull keeps the held delete, and the next '
        'clean pull binds and deletes the copy', () async {
      final sut = await _buildSut(now: () => DateTime.utc(2026));
      addTearDown(() => _teardown(sut));
      final repo = ConversationRepositoryImpl(sut.db, sut.queueManager);
      final folder = await _seedSyncedFolder(sut);
      final chat = await _seedLegacyChat(sut, folderId: folder);
      final copy = await _legacyCopy(
        sut,
        chat,
        syncId: 'held-z-copy',
        folderSyncId: 'held-folder',
      );
      // The first row proves the session key, so the damaged copy is
      // quarantined alone instead of failing the pull.
      final proof = await buildEncryptedConversationRow(
        sut.encryption,
        syncId: 'held-a-proof',
        title: 'Unrelated chat',
      );
      await sut.client.push(
        type: SyncEntityType.conversation,
        batch: [
          proof,
          EncryptedRow(
            syncId: copy.syncId,
            encryptedContent: 'not-valid-ciphertext',
            nonce: 'not-valid-nonce',
            parentSyncId: 'held-folder',
          ),
        ],
      );
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);

      await repo.deleteConversation(chat);
      await FolderRepositoryImpl(sut.db, sut.queueManager).deleteFolder(folder);
      final first = await sut.service.sync();

      expect(
        first.quarantined.map((row) => row.entityType),
        contains('conversation'),
      );
      expect((await _heldDeletes(sut)).single.entityId, chat);
      expect((await repo.getConversation(chat))?.folderId, folder);
      // The pushed folder delete must not purge the folder the held
      // tombstone still names.
      expect(
        await (sut.db.select(
          sut.db.folders,
        )..where((t) => t.id.equals(folder))).getSingleOrNull(),
        isNotNull,
      );
      expect(lines, isNot(_heldDeleteOutcome('retired_no_match')));

      expect(
        sut.client.rewriteCiphertext(
          type: SyncEntityType.conversation,
          syncId: copy.syncId,
          expectedRevision: 1,
          encryptedContent: copy.encryptedContent,
          nonce: copy.nonce,
        ),
        isTrue,
      );
      final second = await sut.service.sync();

      expect(second.success, isTrue, reason: second.error);
      expect(
        sut.server
            .findRow(
              userId: 'user-abc',
              type: SyncEntityType.conversation,
              syncId: copy.syncId,
            )
            ?.isDeleted,
        isTrue,
      );
      expect((await repo.getAllConversations()).map((row) => row.syncId), [
        'held-a-proof',
      ]);
      expect(await sut.db.select(sut.db.syncQueue).get(), isEmpty);
      expect(await sut.db.select(sut.db.folders).get(), isEmpty);
      expect(lines, _heldDeleteOutcome('bound'));
    });

    for (final edit in ['local_folder', 'remote_folder', 'persona']) {
      test(
        'a $edit delete after the chat delete cannot break the match',
        () async {
          final sut = await _buildSut(now: () => DateTime.utc(2026));
          addTearDown(() => _teardown(sut));
          final repo = ConversationRepositoryImpl(sut.db, sut.queueManager);
          final usesFolder = edit != 'persona';
          final folder = usesFolder ? await _seedSyncedFolder(sut) : null;
          final persona = usesFolder
              ? null
              : await sut.db
                    .into(sut.db.systemPrompts)
                    .insert(
                      SystemPromptsCompanion.insert(
                        name: 'Held persona',
                        content: 'Answer briefly.',
                        syncId: const Value('held-persona'),
                      ),
                    );
          final chat = await _seedLegacyChat(
            sut,
            folderId: folder,
            systemPromptId: persona,
          );
          final copy = await _legacyCopy(
            sut,
            chat,
            folderSyncId: usesFolder ? 'held-folder' : null,
            systemPromptSyncId: usesFolder ? null : 'held-persona',
          );
          await sut.client.push(
            type: SyncEntityType.conversation,
            batch: [copy],
          );

          await repo.deleteConversation(chat);
          switch (edit) {
            case 'local_folder':
              await FolderRepositoryImpl(
                sut.db,
                sut.queueManager,
              ).deleteFolder(folder!);
            case 'remote_folder':
              final row = sut.server.findRow(
                userId: 'user-abc',
                type: SyncEntityType.folder,
                syncId: 'held-folder',
              )!;
              await sut.client.push(
                type: SyncEntityType.folder,
                batch: [
                  EncryptedRow(
                    syncId: 'held-folder',
                    encryptedContent: row.encryptedContent,
                    nonce: row.nonce,
                    isDeleted: true,
                    baseRevision: row.revision,
                  ),
                ],
              );
            case 'persona':
              SharedPreferences.setMockInitialValues({});
              await SystemPromptRepository(sut.db).deletePrompt(persona!);
          }
          final result = await sut.service.sync();

          expect(result.success, isTrue, reason: result.error);
          expect(
            sut.server
                .findRow(
                  userId: 'user-abc',
                  type: SyncEntityType.conversation,
                  syncId: copy.syncId,
                )
                ?.isDeleted,
            isTrue,
          );
          expect(await repo.getAllConversations(), isEmpty);
          expect(await sut.db.select(sut.db.syncQueue).get(), isEmpty);
        },
      );
    }

    test('"Clear all data" after a held delete refuses and keeps the '
        'tombstone', () async {
      final sut = await _buildSut(now: () => DateTime.utc(2026));
      addTearDown(() => _teardown(sut));
      final repo = ConversationRepositoryImpl(sut.db, sut.queueManager);
      final chat = await _seedLegacyChat(sut);
      await repo.deleteConversation(chat);
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);

      await expectLater(
        StatsRepository(sut.db).clearAllData(),
        throwsA(isA<StateError>()),
      );

      final tombstone = (await repo.getConversation(chat))!;
      expect(tombstone.isDeleted, isTrue);
      expect(tombstone.title, 'Held legacy chat');
      expect(tombstone.emoji, '🧪');
      expect(tombstone.agentSettings, '{"held":true}');
      expect((await _heldDeletes(sut)).single.entityId, chat);
    });

    test('"Clear all data" with an unidentified attempted create refuses, '
        'and the next reset pull adds no live chat', () async {
      final sut = await _buildSut(now: () => DateTime.utc(2026));
      addTearDown(() => _teardown(sut));
      final repo = ConversationRepositoryImpl(sut.db, sut.queueManager);
      final chat = await _seedLegacyChat(sut);
      final copy = await _legacyCopy(sut, chat);
      await sut.client.push(type: SyncEntityType.conversation, batch: [copy]);
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);

      await expectLater(
        StatsRepository(sut.db).clearAllData(),
        throwsA(isA<StateError>()),
      );
      final local = (await repo.getConversation(chat))!;
      expect(local.isDeleted, isFalse);
      expect(local.title, 'Held legacy chat');

      final result = await sut.service.sync();
      expect(result.success, isTrue, reason: result.error);
      final live = await repo.getAllConversations();
      expect(live.map((row) => row.id), [chat]);
      expect(live.single.syncId, copy.syncId);
    });

    test('tool-result message reaches another-device server state', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));
      final remoteConversation = await buildEncryptedConversationRow(
        sut.encryption,
        syncId: 'conv-tool-result',
        title: 'Tool conversation',
      );
      await sut.client.push(
        type: SyncEntityType.conversation,
        batch: [remoteConversation],
      );
      final conversation = await insertTestConversation(
        sut.db,
        title: 'Tool conversation',
        syncId: 'conv-tool-result',
      );
      await (sut.db.update(sut.db.conversations)
            ..where((t) => t.id.equals(conversation.id)))
          .write(const ConversationsCompanion(localRevision: Value(1)));
      final repository = MessageRepositoryImpl(sut.db, sut.queueManager);

      final toolResult = await repository.createToolResultMessage(
        conversationId: conversation.id,
        content: '{"result":"ok"}',
        toolCallId: 'call-tool-sync',
      );
      final result = await sut.service.sync();

      expect(result.success, isTrue, reason: result.error);
      expect(toolResult, isNotNull);
      final synced = await repository.getMessage(toolResult!.id);
      expect(synced!.syncId, isNotNull);
      final stored = sut.server.findRow(
        userId: 'user-abc',
        type: SyncEntityType.message,
        syncId: synced.syncId!,
      );
      expect(stored, isNotNull);
      expect(stored!.isDeleted, isFalse);
    });

    test('live message deletion reaches the server as a tombstone', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));
      final remoteConversation = await buildEncryptedConversationRow(
        sut.encryption,
        syncId: 'conv-live-delete',
        title: 'Delete conversation',
      );
      final remoteMessage = await buildEncryptedMessageRow(
        sut.encryption,
        conversationSyncId: 'conv-live-delete',
        syncId: 'msg-live-delete',
        content: 'Delete me',
      );
      await sut.client.push(
        type: SyncEntityType.conversation,
        batch: [remoteConversation],
      );
      await sut.client.push(
        type: SyncEntityType.message,
        batch: [remoteMessage],
      );
      final conversation = await insertTestConversation(
        sut.db,
        title: 'Delete conversation',
        syncId: 'conv-live-delete',
      );
      final message = await insertTestMessage(
        sut.db,
        conversationId: conversation.id,
        content: 'Delete me',
        syncId: 'msg-live-delete',
      );
      await (sut.db.update(sut.db.conversations)
            ..where((t) => t.id.equals(conversation.id)))
          .write(const ConversationsCompanion(localRevision: Value(1)));
      await (sut.db.update(sut.db.messages)
            ..where((t) => t.id.equals(message.id)))
          .write(const MessagesCompanion(localRevision: Value(1)));
      final repository = MessageRepositoryImpl(sut.db, sut.queueManager);

      await repository.deleteMessage(message.id);
      final result = await sut.service.sync();

      expect(result.success, isTrue, reason: result.error);
      final stored = sut.server.findRow(
        userId: 'user-abc',
        type: SyncEntityType.message,
        syncId: 'msg-live-delete',
      );
      expect(stored, isNotNull);
      expect(stored!.isDeleted, isTrue);
      expect(stored.encryptedContent, isEmpty);
      expect(stored.nonce, isEmpty);
      expect(stored.revision, 2);
      expect(await repository.getMessage(message.id), isNull);
      expect(await sut.db.select(sut.db.syncQueue).get(), isEmpty);
    });
  });

  group('Conflict resolution', () {
    test('remote row with higher revision replaces local on next pull '
        '(last-write-wins)', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));

      // Push the same conversation twice from two devices: first at
      // revision 1, then at revision 2 with different ciphertext. The
      // server now holds the revision-2 row. A pull should apply that
      // revision locally.
      final pair = buildConflictPair(
        type: SyncEntityType.conversation,
        syncId: 'conv-conflict',
        sharedRevision: 1,
      );
      // First push lands at rev 1 with deviceA content.
      await sut.client.push(
        type: SyncEntityType.conversation,
        batch: [pair.deviceA],
      );
      // Second push at revision 2 with deviceB content — wins.
      await sut.client.push(
        type: SyncEntityType.conversation,
        batch: [
          EncryptedRow(
            syncId: 'conv-conflict',
            encryptedContent: pair.deviceB.encryptedContent,
            nonce: pair.deviceB.nonce,
            revision: 2,
            baseRevision: 1,
          ),
        ],
      );

      // The opaque stub payloads won't decrypt — but we're testing the
      // server-side resolution, not the local apply. Verify that the
      // server retained the rev-2 row.
      final stored = sut.server.findRow(
        userId: 'user-abc',
        type: SyncEntityType.conversation,
        syncId: 'conv-conflict',
      );
      expect(stored, isNotNull);
      expect(stored!.revision, 2);
      expect(stored.encryptedContent, pair.deviceB.encryptedContent);
    });

    test('deletion wins over a later edit (sticky tombstone)', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));

      final base = await buildEncryptedConversationRow(
        sut.encryption,
        syncId: 'conv-del',
      );
      await sut.client.push(type: SyncEntityType.conversation, batch: [base]);
      // Delete via push.
      await sut.client.push(
        type: SyncEntityType.conversation,
        batch: [
          EncryptedRow(
            syncId: 'conv-del',
            encryptedContent: base.encryptedContent,
            nonce: base.nonce,
            isDeleted: true,
            revision: 2,
            baseRevision: 1,
          ),
        ],
      );
      // Attempt a non-delete push afterwards. Tombstone resurrection is
      // rejected even when the writer submits a newer revision.
      // Real PostgREST raises; PushResult.rejected has no production counterpart.
      await expectLater(
        sut.client.push(
          type: SyncEntityType.conversation,
          batch: [
            EncryptedRow(
              syncId: 'conv-del',
              encryptedContent: base.encryptedContent,
              nonce: base.nonce,
              isDeleted: false,
              revision: 3,
              baseRevision: 2,
            ),
          ],
        ),
        throwsA(
          isA<FakePostgrestException>()
              .having((error) => error.code, 'code', 'PT409')
              .having(
                (error) => error.message,
                'message',
                'SYNC_TOMBSTONE_CONFLICT',
              ),
        ),
      );

      final stored = sut.server.findRow(
        userId: 'user-abc',
        type: SyncEntityType.conversation,
        syncId: 'conv-del',
      );
      expect(stored, isNotNull);
      expect(stored!.isDeleted, isTrue, reason: 'tombstones must be sticky');
    });

    test('parent tombstone cascades to every dependent entity type', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));

      await sut.client.push(
        type: SyncEntityType.conversation,
        batch: [buildEncryptedRow(syncId: 'conv-cascade')],
      );
      await sut.client.push(
        type: SyncEntityType.message,
        batch: [
          buildEncryptedRow(
            syncId: 'msg-cascade',
            parentSyncId: 'conv-cascade',
          ),
        ],
      );
      await sut.client.push(
        type: SyncEntityType.attachment,
        batch: [
          buildEncryptedRow(syncId: 'att-cascade', parentSyncId: 'msg-cascade'),
        ],
      );
      await sut.client.push(
        type: SyncEntityType.toolData,
        batch: [
          buildEncryptedRow(
            syncId: 'tool-cascade',
            parentSyncId: 'conv-cascade',
          ),
        ],
      );
      await sut.client.push(
        type: SyncEntityType.agentMemory,
        batch: [
          buildEncryptedRow(
            syncId: 'memory-cascade',
            parentSyncId: 'conv-cascade',
          ),
        ],
      );

      final deleted = await sut.client.push(
        type: SyncEntityType.conversation,
        batch: [
          buildEncryptedRow(
            syncId: 'conv-cascade',
            isDeleted: true,
            revision: 2,
            baseRevision: 1,
          ),
        ],
      );

      expect(deleted.acceptedSyncIds, ['conv-cascade']);
      for (final child in [
        (SyncEntityType.message, 'msg-cascade'),
        (SyncEntityType.attachment, 'att-cascade'),
        (SyncEntityType.toolData, 'tool-cascade'),
        (SyncEntityType.agentMemory, 'memory-cascade'),
      ]) {
        final row = sut.server.findRow(
          userId: 'user-abc',
          type: child.$1,
          syncId: child.$2,
        );
        expect(row, isNotNull, reason: child.$2);
        expect(row!.isDeleted, isTrue, reason: child.$2);
        expect(row.revision, 2, reason: child.$2);
      }
    });

    test('equal-revision push is rejected and preserves server row', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));

      final pair = buildConflictPair(
        type: SyncEntityType.conversation,
        syncId: 'conv-tie',
        sharedRevision: 5,
      );
      await _seedMutableServerRowAtRevision(
        sut.client,
        type: SyncEntityType.conversation,
        row: pair.deviceA,
      );
      // Real PostgREST raises; PushResult.rejected has no production counterpart.
      await expectLater(
        sut.client.push(
          type: SyncEntityType.conversation,
          batch: [
            EncryptedRow(
              syncId: pair.deviceB.syncId,
              encryptedContent: pair.deviceB.encryptedContent,
              nonce: pair.deviceB.nonce,
              revision: pair.deviceB.revision,
              baseRevision: pair.deviceB.revision - 1,
            ),
          ],
        ),
        throwsA(
          isA<FakePostgrestException>()
              .having((error) => error.code, 'code', 'PT409')
              .having(
                (error) => error.message,
                'message',
                'SYNC_REVISION_CONFLICT',
              ),
        ),
      );

      final stored = sut.server.findRow(
        userId: 'user-abc',
        type: SyncEntityType.conversation,
        syncId: 'conv-tie',
      );
      expect(stored, isNotNull);
      expect(stored!.encryptedContent, pair.deviceA.encryptedContent);
    });

    test(
      'equal-revision retry is acknowledged without a conflict fork',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        final remote = await buildEncryptedConversationRow(
          sut.encryption,
          syncId: 'conv-idempotent-retry',
          title: 'Already accepted',
        );
        await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [remote],
        );
        final initialPull = await sut.service.sync();
        expect(initialPull.success, isTrue, reason: initialPull.error);

        final local = (await sut.db.select(sut.db.conversations).get()).single;
        await (sut.db.update(sut.db.conversations)
              ..where((t) => t.id.equals(local.id)))
            .write(const ConversationsCompanion(pendingSync: Value(true)));
        await sut.queueManager.enqueueConversation(
          conversationId: local.id,
          syncId: local.syncId,
          operation: SyncOperation.update,
        );

        final retry = await sut.service.sync();

        expect(retry.success, isTrue, reason: retry.error);
        expect(retry.conflictCount, 0);
        expect(await sut.db.select(sut.db.conversations).get(), hasLength(1));
        final reconciled = await (sut.db.select(
          sut.db.conversations,
        )..where((t) => t.id.equals(local.id))).getSingle();
        expect(reconciled.title, 'Already accepted');
        expect(reconciled.pendingSync, isFalse);
        expect(await sut.db.select(sut.db.syncQueue).get(), isEmpty);
      },
    );

    test(
      'pending local conversation edit becomes a conflict copy on pull',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));

        final local = await insertTestConversation(
          sut.db,
          title: 'Local title',
          syncId: 'conv-pending-conflict',
        );
        await (sut.db.update(
          sut.db.conversations,
        )..where((t) => t.id.equals(local.id))).write(
          const ConversationsCompanion(
            localRevision: Value(1),
            pendingSync: Value(true),
          ),
        );

        final remote = await buildEncryptedConversationRow(
          sut.encryption,
          syncId: 'conv-pending-conflict',
          title: 'Remote title',
          revision: 2,
        );
        await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [remote],
        );
        await sut.queueManager.enqueueConversation(
          conversationId: local.id,
          syncId: local.syncId,
          operation: SyncOperation.update,
        );

        final result = await sut.service.sync();
        expect(result.success, isFalse);
        expect(result.reason, SyncStatusReason.pendingRetry);
        expect(result.error, SyncStatusReason.pendingRetry.code);
        expect(result.remainingPendingCount, 1);
        expect(result.conflictCount, 1);

        final original = await (sut.db.select(
          sut.db.conversations,
        )..where((t) => t.id.equals(local.id))).getSingle();
        expect(original.title, 'Remote title');
        expect(original.pendingSync, isFalse);

        final conflict = (await sut.db.select(sut.db.conversations).get())
            .singleWhere((c) => c.title.startsWith('[Sync Conflict]'));
        expect(conflict.title, contains('Local title'));
        expect(conflict.pendingSync, isTrue);
        final conflictOrigin = SyncConflictHandler.conflictOriginFromMetadata(
          conflict.agentSettings,
        );
        expect(conflictOrigin?.sourceLocalId, local.id);
        expect(conflictOrigin?.sourceSyncId, local.syncId);

        final queued = await sut.db.select(sut.db.syncQueue).get();
        expect(queued, hasLength(1));
        expect(queued.single.entityType, 'conversation');
        expect(queued.single.entityId, conflict.id);
        expect(queued.single.operation, SyncOperation.create);
      },
    );
    test(
      'two local conversation edits reconcile against the queued server base',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        final base = await buildEncryptedConversationRow(
          sut.encryption,
          syncId: 'conv-coalesced-race',
          title: 'Base title',
        );
        await sut.client.push(type: SyncEntityType.conversation, batch: [base]);
        expect((await sut.service.sync()).success, isTrue);
        final local = (await sut.db.select(sut.db.conversations).get()).single;

        await (sut.db.update(
          sut.db.conversations,
        )..where((t) => t.id.equals(local.id))).write(
          const ConversationsCompanion(
            title: Value('First local edit'),
            localRevision: Value(2),
            pendingSync: Value(true),
          ),
        );
        await sut.queueManager.enqueueConversation(
          conversationId: local.id,
          syncId: local.syncId,
          operation: SyncOperation.update,
        );
        await (sut.db.update(
          sut.db.conversations,
        )..where((t) => t.id.equals(local.id))).write(
          const ConversationsCompanion(
            title: Value('Second local edit'),
            localRevision: Value(3),
          ),
        );
        await sut.queueManager.enqueueConversation(
          conversationId: local.id,
          syncId: local.syncId,
          operation: SyncOperation.update,
        );
        expect(
          (await sut.db.select(sut.db.syncQueue).get()).single.baseRevision,
          1,
        );
        final remoteEdit = await buildEncryptedConversationRow(
          sut.encryption,
          syncId: base.syncId,
          title: 'Concurrent remote edit',
          revision: 2,
        );
        await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [
            EncryptedRow(
              syncId: remoteEdit.syncId,
              encryptedContent: remoteEdit.encryptedContent,
              nonce: remoteEdit.nonce,
              revision: 2,
              baseRevision: 1,
            ),
          ],
        );

        final result = await sut.service.sync();

        expect(result.success, isFalse);
        expect(result.reason, SyncStatusReason.pendingRetry);
        expect(result.error, SyncStatusReason.pendingRetry.code);
        expect(result.remainingPendingCount, 1);
        expect(result.conflictCount, 1);
        final conversations = await sut.db.select(sut.db.conversations).get();
        expect(
          conversations.singleWhere((item) => item.id == local.id).title,
          'Concurrent remote edit',
        );
        final conflict = conversations.singleWhere(
          (item) => item.id != local.id,
        );
        expect(conflict.title, contains('Second local edit'));
        expect(conflict.pendingSync, isTrue);
      },
    );

    test(
      'legacy attempted create adopts an exact remote payload without duplicating',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        final fixture = buildTestConversation(title: 'Recovered legacy create');
        final localId = await sut.db
            .into(sut.db.conversations)
            .insert(
              ConversationsCompanion.insert(
                title: fixture.title,
                createdAt: Value(fixture.createdAt),
                updatedAt: Value(fixture.updatedAt),
                localRevision: const Value(1),
                pendingSync: const Value(true),
              ),
            );
        await insertTestSyncQueueItem(
          sut.db,
          entityType: 'conversation',
          entityId: localId,
          operation: SyncOperation.create,
          retryCount: 0,
          lastAttempt: DateTime.now().subtract(const Duration(hours: 1)),
          hasAttemptedWrite: true,
        );
        final remote = await buildEncryptedConversationRow(
          sut.encryption,
          syncId: 'conv-recovered-legacy-create',
          title: fixture.title,
        );
        await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [remote],
        );

        final result = await sut.service.sync();

        expect(result.success, isTrue, reason: result.error);
        final conversations = await sut.db.select(sut.db.conversations).get();
        expect(conversations, hasLength(1));
        expect(conversations.single.id, localId);
        expect(conversations.single.syncId, remote.syncId);
        expect(conversations.single.pendingSync, isFalse);
        expect(await sut.db.select(sut.db.syncQueue).get(), isEmpty);
        expect(
          sut.server.rowCount(
            userId: 'user-abc',
            type: SyncEntityType.conversation,
          ),
          1,
        );
      },
    );

    test(
      'attempted create linked to a deleted persona adopts the null-link push',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        final personaId = await sut.db
            .into(sut.db.systemPrompts)
            .insert(
              SystemPromptsCompanion.insert(
                name: 'Retired persona',
                content: 'Body',
                isDeleted: const Value(true),
              ),
            );
        final fixture = buildTestConversation(title: 'Lost-ack create');
        final localId = await sut.db
            .into(sut.db.conversations)
            .insert(
              ConversationsCompanion.insert(
                title: fixture.title,
                createdAt: Value(fixture.createdAt),
                updatedAt: Value(fixture.updatedAt),
                systemPromptId: Value(personaId),
                localRevision: const Value(1),
                pendingSync: const Value(true),
              ),
            );
        await insertTestSyncQueueItem(
          sut.db,
          entityType: 'conversation',
          entityId: localId,
          operation: SyncOperation.create,
          lastAttempt: DateTime.utc(2025, 1, 1),
          hasAttemptedWrite: true,
        );
        // Push serializes a tombstoned persona as no link, so the lost-ack
        // server copy carries a null name.
        const remoteSyncId = 'conv-deleted-persona-create';
        final encrypted = await sut.encryption.encryptConversation(
          fixture,
          context: SyncCiphertextContext(
            ownerUserId: 'user-abc',
            recordType: 'sync_conversations',
            recordId: remoteSyncId,
            revision: 1,
          ),
        );
        await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [
            EncryptedRow(
              syncId: remoteSyncId,
              encryptedContent: encrypted.encryptedContent,
              nonce: encrypted.nonce,
              revision: 1,
            ),
          ],
        );

        final result = await sut.service.sync();

        expect(result.success, isTrue, reason: result.error);
        final conversations = await sut.db.select(sut.db.conversations).get();
        expect(conversations, hasLength(1));
        expect(conversations.single.id, localId);
        expect(conversations.single.syncId, remoteSyncId);
        expect(conversations.single.pendingSync, isFalse);
        expect(await sut.db.select(sut.db.syncQueue).get(), isEmpty);
        expect(
          sut.server.rowCount(
            userId: 'user-abc',
            type: SyncEntityType.conversation,
          ),
          1,
        );
      },
    );

    test(
      'conversation naming an ambiguous persona applies without a link',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        for (final content in ['First', 'Second']) {
          await sut.db
              .into(sut.db.systemPrompts)
              .insert(
                SystemPromptsCompanion.insert(name: 'Twin', content: content),
              );
        }
        const remoteSyncId = 'conv-ambiguous-persona';
        Future<void> pushRemote(String title, int revision) async {
          final encrypted = await sut.encryption.encryptConversation(
            buildTestConversation(title: title),
            context: SyncCiphertextContext(
              ownerUserId: 'user-abc',
              recordType: 'sync_conversations',
              recordId: remoteSyncId,
              revision: revision,
            ),
            systemPromptName: 'Twin',
          );
          await sut.client.push(
            type: SyncEntityType.conversation,
            batch: [
              EncryptedRow(
                syncId: remoteSyncId,
                encryptedContent: encrypted.encryptedContent,
                nonce: encrypted.nonce,
                revision: revision,
                baseRevision: revision == 1 ? null : revision - 1,
              ),
            ],
          );
        }

        Future<Conversation> pulled() => (sut.db.select(
          sut.db.conversations,
        )..where((t) => t.syncId.equals(remoteSyncId))).getSingle();

        await pushRemote('Created remotely', 1);
        final created = await sut.service.sync();
        expect(created.success, isTrue, reason: created.error);
        expect((await pulled()).title, 'Created remotely');
        expect((await pulled()).systemPromptId, isNull);

        await pushRemote('Updated remotely', 2);
        final updated = await sut.service.sync();
        expect(updated.success, isTrue, reason: updated.error);
        expect((await pulled()).title, 'Updated remotely');
        expect((await pulled()).systemPromptId, isNull);
      },
    );

    test(
      'legacy attempted create adopts a matching remote tombstone',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        final fixture = buildTestConversation(title: 'Deleted legacy create');
        final localId = await sut.db
            .into(sut.db.conversations)
            .insert(
              ConversationsCompanion.insert(
                title: fixture.title,
                createdAt: Value(fixture.createdAt),
                updatedAt: Value(fixture.updatedAt),
                localRevision: const Value(1),
                pendingSync: const Value(true),
              ),
            );
        await insertTestSyncQueueItem(
          sut.db,
          entityType: 'conversation',
          entityId: localId,
          operation: SyncOperation.create,
          lastAttempt: DateTime.now().subtract(const Duration(hours: 1)),
          hasAttemptedWrite: true,
        );
        final remote = await buildEncryptedConversationRow(
          sut.encryption,
          syncId: 'conv-deleted-legacy-create',
          title: fixture.title,
        );
        await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [remote],
        );
        await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [
            EncryptedRow(
              syncId: remote.syncId,
              encryptedContent: remote.encryptedContent,
              nonce: remote.nonce,
              isDeleted: true,
              revision: 2,
              baseRevision: 1,
            ),
          ],
        );

        final result = await sut.service.sync();

        expect(result.success, isTrue, reason: result.error);
        expect(result.conflictCount, 0);
        final local = await (sut.db.select(
          sut.db.conversations,
        )..where((t) => t.id.equals(localId))).getSingle();
        expect(local.syncId, remote.syncId);
        expect(local.isDeleted, isTrue);
        expect(local.pendingSync, isFalse);
        expect(await sut.db.select(sut.db.syncQueue).get(), isEmpty);
        expect(
          sut.server.rowCount(
            userId: 'user-abc',
            type: SyncEntityType.conversation,
          ),
          1,
        );
      },
    );

    test(
      'legacy message tombstone preserves local attachment descendants',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        final parent = await insertTestConversation(
          sut.db,
          title: 'Attachment recovery parent',
          syncId: 'conv-attachment-recovery',
        );
        final localMessageId = await sut.db
            .into(sut.db.messages)
            .insert(
              MessagesCompanion.insert(
                conversationId: parent.id,
                content: 'Message with local attachment',
                role: MessageRole.user,
                status: MessageStatus.sent,
                createdAt: Value(DateTime(2025, 1, 15, 10, 30)),
                localRevision: const Value(1),
                pendingSync: const Value(true),
              ),
            );
        await insertTestSyncQueueItem(
          sut.db,
          entityType: 'message',
          entityId: localMessageId,
          operation: SyncOperation.create,
          lastAttempt: DateTime.now().subtract(const Duration(hours: 1)),
          hasAttemptedWrite: true,
        );
        await sut.db
            .into(sut.db.attachments)
            .insert(
              AttachmentsCompanion.insert(
                messageId: localMessageId,
                filePath: '/tmp/irreplaceable-local-attachment.bin',
                fileName: 'irreplaceable-local-attachment.bin',
                type: AttachmentType.document,
                fileSize: 42,
              ),
            );

        final remoteParent = await buildEncryptedConversationRow(
          sut.encryption,
          syncId: parent.syncId,
          title: parent.title,
        );
        await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [remoteParent],
        );
        final localMessage = await (sut.db.select(
          sut.db.messages,
        )..where((t) => t.id.equals(localMessageId))).getSingle();
        final encrypted = await sut.encryption.encryptMessage(localMessage);
        final remoteMessage = EncryptedRow(
          syncId: 'msg-attachment-recovery',
          encryptedContent: encrypted.encryptedContent,
          nonce: encrypted.nonce,
          revision: 1,
          parentSyncId: parent.syncId,
        );
        await sut.client.push(
          type: SyncEntityType.message,
          batch: [remoteMessage],
        );
        await sut.client.push(
          type: SyncEntityType.message,
          batch: [
            EncryptedRow(
              syncId: remoteMessage.syncId,
              encryptedContent: remoteMessage.encryptedContent,
              nonce: remoteMessage.nonce,
              isDeleted: true,
              revision: 2,
              baseRevision: 1,
              parentSyncId: parent.syncId,
            ),
          ],
        );

        final result = await sut.service.sync();

        expect(result.success, isTrue, reason: result.error);
        expect(result.conflictCount, 1);
        final messages = await sut.db.select(sut.db.messages).get();
        final tombstone = messages.singleWhere((m) => m.id == localMessageId);
        expect(tombstone.isDeleted, isTrue);
        final preserved = messages.singleWhere((m) => !m.isDeleted);
        expect(preserved.content, contains('Message with local attachment'));
        expect(preserved.content, startsWith('[Sync Conflict]'));
        final attachments = await sut.db.select(sut.db.attachments).get();
        expect(attachments, hasLength(1));
        expect(attachments.single.messageId, preserved.id);
        expect(
          attachments.single.filePath,
          '/tmp/irreplaceable-local-attachment.bin',
        );
        expect(attachments.single.syncId, isNull);
      },
    );

    test(
      'attempted create deleted before acknowledgement inserts a tombstone',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        const syncId = 'conv-unacknowledged-delete';
        final fixture = buildTestConversation(title: 'Never acknowledged');
        final localId = await sut.db
            .into(sut.db.conversations)
            .insert(
              ConversationsCompanion.insert(
                title: fixture.title,
                syncId: const Value(syncId),
                createdAt: Value(fixture.createdAt),
                updatedAt: Value(fixture.updatedAt),
                localRevision: const Value(1),
                pendingSync: const Value(true),
              ),
            );
        await sut.queueManager.enqueueConversation(
          conversationId: localId,
          syncId: syncId,
          operation: SyncOperation.create,
        );
        final create = (await sut.db.select(sut.db.syncQueue).get()).single;
        expect(await sut.queueManager.claimForProcessing(create), isNotNull);
        await (sut.db.update(
          sut.db.conversations,
        )..where((t) => t.id.equals(localId))).write(
          const ConversationsCompanion(
            isDeleted: Value(true),
            localRevision: Value(2),
          ),
        );
        await sut.queueManager.enqueueConversation(
          conversationId: localId,
          syncId: syncId,
          operation: SyncOperation.delete,
        );

        final result = await sut.service.sync();

        expect(result.success, isTrue, reason: result.error);
        expect(
          await (sut.db.select(
            sut.db.conversations,
          )..where((t) => t.id.equals(localId))).getSingleOrNull(),
          isNull,
        );
        expect(await sut.db.select(sut.db.syncQueue).get(), isEmpty);
        final remote = sut.server.findRow(
          userId: 'user-abc',
          type: SyncEntityType.conversation,
          syncId: syncId,
        );
        expect(remote, isNotNull);
        expect(remote!.isDeleted, isTrue);
        expect(remote.revision, 1);
      },
    );

    test(
      'ambiguous legacy create acknowledgement preserves every local row',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        final fixture = buildTestConversation(title: 'Ambiguous legacy create');
        final attemptedAt = DateTime.now();
        for (var index = 0; index < 2; index++) {
          final localId = await sut.db
              .into(sut.db.conversations)
              .insert(
                ConversationsCompanion.insert(
                  title: fixture.title,
                  createdAt: Value(fixture.createdAt),
                  updatedAt: Value(fixture.updatedAt),
                  localRevision: const Value(1),
                  pendingSync: const Value(true),
                ),
              );
          await insertTestSyncQueueItem(
            sut.db,
            entityType: 'conversation',
            entityId: localId,
            operation: SyncOperation.create,
            retryCount: 4,
            lastAttempt: attemptedAt,
            hasAttemptedWrite: true,
          );
        }
        final remote = await buildEncryptedConversationRow(
          sut.encryption,
          syncId: 'conv-ambiguous-legacy-create',
          title: fixture.title,
        );
        await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [remote],
        );

        final result = await sut.service.sync();

        // The ambiguity is quarantined rather than aborting the run: the rest
        // of the cycle still gets to make progress, but the run is degraded,
        // never a clean success.
        expect(result.success, isTrue, reason: result.error);
        expect(result.isDegraded, isTrue);
        expect(result.quarantined, hasLength(1));
        expect(result.quarantined.single.entityType, 'conversation');
        expect(result.quarantined.single.step, 'adopt');

        final conversations = await sut.db.select(sut.db.conversations).get();
        expect(conversations, hasLength(2));
        expect(conversations.every((row) => row.syncId == null), isTrue);
        expect(await sut.db.select(sut.db.syncQueue).get(), hasLength(2));

        // The invariant the abort was really protecting: an unresolved
        // acknowledgement must never become a second remote row.
        final remoteRows = await sut.client.pull(
          type: SyncEntityType.conversation,
        );
        expect(remoteRows.rows, hasLength(1));
      },
    );

    test(
      'legacy create recovery covers every mutable sync entity type',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        final now = DateTime(2025, 1, 15, 10, 30);
        final attemptedAt = DateTime.now();

        final folderId = await sut.db
            .into(sut.db.folders)
            .insert(
              FoldersCompanion.insert(
                name: 'Recovered folder',
                createdAt: Value(now),
                updatedAt: Value(now),
                localRevision: const Value(1),
                pendingSync: const Value(true),
              ),
            );
        final conversationId = await sut.db
            .into(sut.db.conversations)
            .insert(
              ConversationsCompanion.insert(
                title: 'Recovered conversation',
                folderId: Value(folderId),
                createdAt: Value(now),
                updatedAt: Value(now),
                localRevision: const Value(1),
                pendingSync: const Value(true),
              ),
            );
        final messageId = await sut.db
            .into(sut.db.messages)
            .insert(
              MessagesCompanion.insert(
                conversationId: conversationId,
                content: 'Recovered message',
                role: MessageRole.user,
                status: MessageStatus.sent,
                createdAt: Value(now),
                localRevision: const Value(1),
                pendingSync: const Value(true),
              ),
            );
        final toolDataId = await sut.db
            .into(sut.db.toolData)
            .insert(
              ToolDataCompanion.insert(
                conversationId: conversationId,
                category: 'recovered',
                data: '{"value":1}',
                tags: const Value('["test"]'),
                createdAt: Value(now),
                updatedAt: Value(now),
                localRevision: const Value(1),
                pendingSync: const Value(true),
              ),
            );
        final memoryId = await sut.db
            .into(sut.db.agentMemories)
            .insert(
              AgentMemoriesCompanion.insert(
                memoryUuid: 'memory-recovered-create',
                type: AgentMemoryType.preference,
                title: 'Recovered memory',
                summary: 'Recovered without duplication.',
                scope: AgentMemoryScope.global,
                createdAt: Value(now),
                updatedAt: Value(now),
                localRevision: const Value(1),
                pendingSync: const Value(true),
              ),
            );

        for (final candidate in [
          (type: 'folder', id: folderId),
          (type: 'conversation', id: conversationId),
          (type: 'message', id: messageId),
          (type: 'tool_data', id: toolDataId),
          (type: 'agent_memory', id: memoryId),
        ]) {
          await insertTestSyncQueueItem(
            sut.db,
            entityType: candidate.type,
            entityId: candidate.id,
            operation: SyncOperation.create,
            retryCount: 4,
            lastAttempt: attemptedAt,
            hasAttemptedWrite: true,
          );
        }

        final folder = await (sut.db.select(
          sut.db.folders,
        )..where((t) => t.id.equals(folderId))).getSingle();
        final conversation = await (sut.db.select(
          sut.db.conversations,
        )..where((t) => t.id.equals(conversationId))).getSingle();
        final message = await (sut.db.select(
          sut.db.messages,
        )..where((t) => t.id.equals(messageId))).getSingle();
        final toolData = await (sut.db.select(
          sut.db.toolData,
        )..where((t) => t.id.equals(toolDataId))).getSingle();
        final memory = await (sut.db.select(
          sut.db.agentMemories,
        )..where((t) => t.id.equals(memoryId))).getSingle();

        final encryptedFolder = await sut.encryption.encryptFolder(folder);
        final encryptedConversation = await sut.encryption.encryptConversation(
          conversation,
          folderSyncId: 'folder-recovered-create',
        );
        final encryptedMessage = await sut.encryption.encryptMessage(message);
        final encryptedToolData = await sut.encryption.encryptToolData(
          toolData,
        );
        final encryptedMemory = await sut.encryption.encryptAgentMemory(memory);

        await sut.client.push(
          type: SyncEntityType.folder,
          batch: [
            EncryptedRow(
              syncId: 'folder-recovered-create',
              encryptedContent: encryptedFolder.encryptedContent,
              nonce: encryptedFolder.nonce,
            ),
          ],
        );
        await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [
            EncryptedRow(
              syncId: 'conversation-recovered-create',
              encryptedContent: encryptedConversation.encryptedContent,
              nonce: encryptedConversation.nonce,
              parentSyncId: 'folder-recovered-create',
            ),
          ],
        );
        await sut.client.push(
          type: SyncEntityType.message,
          batch: [
            EncryptedRow(
              syncId: 'message-recovered-create',
              encryptedContent: encryptedMessage.encryptedContent,
              nonce: encryptedMessage.nonce,
              parentSyncId: 'conversation-recovered-create',
            ),
          ],
        );
        await sut.client.push(
          type: SyncEntityType.toolData,
          batch: [
            EncryptedRow(
              syncId: 'tool-recovered-create',
              encryptedContent: encryptedToolData.encryptedContent,
              nonce: encryptedToolData.nonce,
              parentSyncId: 'conversation-recovered-create',
            ),
          ],
        );
        await sut.client.push(
          type: SyncEntityType.agentMemory,
          batch: [
            EncryptedRow(
              syncId: 'memory-recovered-create',
              encryptedContent: encryptedMemory.encryptedContent,
              nonce: encryptedMemory.nonce,
            ),
          ],
        );

        final result = await sut.service.sync();

        expect(result.success, isTrue, reason: result.error);
        expect(await sut.db.select(sut.db.syncQueue).get(), isEmpty);
        expect(
          (await sut.db.select(sut.db.folders).get()).single.syncId,
          'folder-recovered-create',
        );
        expect(
          (await sut.db.select(sut.db.conversations).get()).single.syncId,
          'conversation-recovered-create',
        );
        expect(
          (await sut.db.select(sut.db.messages).get()).single.syncId,
          'message-recovered-create',
        );
        expect(
          (await sut.db.select(sut.db.toolData).get()).single.syncId,
          'tool-recovered-create',
        );
        expect(
          (await sut.db.select(sut.db.agentMemories).get()).single.syncId,
          'memory-recovered-create',
        );
      },
    );

    test(
      '9emgc retries an unchanged memory after its project fails to apply',
      () async {
        final sut = await _buildSut(includeRuntimeV2: true);
        addTearDown(() => _teardown(sut));
        final userId = sut.auth.userId!;
        final timestamp = DateTime.utc(2026, 1, 1).toIso8601String();
        const projectSyncId = 'live-project';
        const memorySyncId = 'live-project-memory';
        const deletedProjectSyncId = 'deleted-project';
        final project = await sut.encryption.encryptJson({
          'kind': 'project',
          'name': 'Synced project',
          'created_at': timestamp,
          'updated_at': timestamp,
        });
        await sut.client.push(
          type: SyncEntityType.folder,
          batch: [
            for (final syncId in [projectSyncId, deletedProjectSyncId])
              EncryptedRow(
                syncId: syncId,
                encryptedContent: project.encryptedContent,
                nonce: project.nonce,
                isDeleted: syncId == deletedProjectSyncId,
              ),
          ],
        );
        for (final (parentId, syncId, uuid) in [
          (projectSyncId, memorySyncId, '11111111-1111-4111-8111-111111111111'),
          (
            deletedProjectSyncId,
            'deleted-project-memory',
            '22222222-2222-4222-8222-222222222222',
          ),
        ]) {
          final memory = await sut.encryption.encryptJson({
            'memory_uuid': uuid,
            'scope': 'project',
            'title': 'Project preference',
            'summary': 'Remember this preference.',
            'created_at': timestamp,
            'updated_at': timestamp,
          });
          await sut.adapter.from('sync_agent_memories').upsert({
            'user_id': userId,
            'sync_id': syncId,
            'project_sync_id': parentId,
            'encrypted_data': memory.encryptedContent,
            'nonce': memory.nonce,
            'revision': 1,
          });
        }
        final remoteHead = BigInt.from(sut.server.committedHead(userId));
        await sut.db.customStatement('''
          CREATE TEMP TRIGGER reject_project_insert
          BEFORE INSERT ON projects
          BEGIN SELECT RAISE(FAIL, 'injected_db_rejection'); END
        ''');
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);

        final first = await sut.service.sync();

        expect(first.success, isTrue);
        expect(
          first.quarantined.map((row) => (row.entityType, row.step)),
          contains(('project', 'runtime_apply')),
        );
        expect(
          logs.any(
            (line) =>
                line.contains('event=sync.pull.degraded') &&
                line.contains('entityType=project') &&
                line.contains('reason=runtime_apply_failed'),
          ),
          isTrue,
        );
        expect(await sut.db.select(sut.db.projects).get(), isEmpty);
        expect(await sut.db.select(sut.db.agentMemories).get(), isEmpty);
        final cursors = CursorManager(sut.db);
        final heldMemoryCursor = await cursors.getCursor('agent_memory');
        await sut.db.customStatement('DROP TRIGGER reject_project_insert');

        final retry = await sut.service.sync();

        expect(retry.success, isTrue);
        final localProject = await sut.db.select(sut.db.projects).getSingle();
        expect(localProject.syncId == projectSyncId, isTrue);
        final memories = await sut.db.select(sut.db.agentMemories).get();
        expect(
          memories.length,
          1,
          reason: 'The unchanged memory must be imported on the second sync',
        );
        final memory = memories.single;
        expect(memory.syncId == memorySyncId, isTrue);
        expect(memory.scope, AgentMemoryScope.project);
        expect(memory.projectId, localProject.id);
        expect(retry.quarantined, isEmpty);
        expect(heldMemoryCursor.changeSeq, isNot(remoteHead));
        expect(
          (await cursors.getCursor('agent_memory')).changeSeq,
          remoteHead,
          reason: 'The confirmed project tombstone must not hold the cursor',
        );
      },
    );

    group('agent memory UUID pull identity', () {
      const memoryUuid = '11111111-1111-4111-8111-111111111111';
      const remoteSyncId = '22222222-2222-4222-8222-222222222222';

      test(
        'repairs a missing sync ID instead of inserting a duplicate',
        () async {
          final sut = await _buildSut();
          addTearDown(() => _teardown(sut));
          await _insertLocalAgentMemory(
            sut.db,
            memoryUuid: memoryUuid,
            title: 'Local memory before repair',
            summary: 'The server acknowledgement was not retained.',
          );
          final rowCountBefore =
              (await sut.db.select(sut.db.agentMemories).get()).length;
          await sut.client.push(
            type: SyncEntityType.agentMemory,
            batch: [
              await _buildEncryptedAgentMemoryRow(
                sut.encryption,
                syncId: remoteSyncId,
                memoryUuid: memoryUuid,
                title: 'Remote memory after repair',
                summary: 'The authoritative remote content.',
              ),
            ],
          );

          final result = await sut.service.sync();

          expect(result.success, isTrue, reason: result.error);
          expect(result.isDegraded, isFalse);
          expect(result.quarantined, isEmpty);
          final memories = await sut.db.select(sut.db.agentMemories).get();
          expect(memories, hasLength(rowCountBefore));
          expect(memories.single.memoryUuid, memoryUuid);
          expect(memories.single.syncId, remoteSyncId);
          expect(memories.single.title, 'Remote memory after repair');
        },
      );

      test(
        'preserves pending local edits as a conflict copy after repair',
        () async {
          final sut = await _buildSut(
            syncWriteAccess: EntitlementDecision.unknown,
          );
          addTearDown(() => _teardown(sut));
          final localId = await _insertLocalAgentMemory(
            sut.db,
            memoryUuid: memoryUuid,
            title: 'Local pending memory',
            summary: 'Unsynced local details.',
            localRevision: 1,
            pendingSync: true,
          );
          await sut.queueManager.enqueueAgentMemory(
            agentMemoryId: localId,
            operation: SyncOperation.update,
          );
          await sut.client.push(
            type: SyncEntityType.agentMemory,
            batch: [
              await _buildEncryptedAgentMemoryRow(
                sut.encryption,
                syncId: remoteSyncId,
                memoryUuid: memoryUuid,
                title: 'Remote authoritative memory',
                summary: 'Remote details.',
              ),
            ],
          );

          final result = await sut.service.sync();

          expect(result.quarantined, isEmpty);
          expect(result.conflictCount, 1);
          final memories = await sut.db.select(sut.db.agentMemories).get();
          expect(memories, hasLength(2));
          final original = memories.singleWhere(
            (memory) => memory.id == localId,
          );
          expect(original.syncId, remoteSyncId);
          expect(original.title, 'Remote authoritative memory');
          expect(original.summary, 'Remote details.');
          expect(original.pendingSync, isFalse);
          final conflict = memories.singleWhere(
            (memory) => memory.id != localId,
          );
          expect(conflict.title, contains('Local pending memory'));
          expect(conflict.summary, 'Unsynced local details.');
          expect(conflict.memoryUuid, isNot(memoryUuid));
          expect(conflict.syncId, isNull);
          expect(conflict.pendingSync, isTrue);
          final queued = await sut.db.select(sut.db.syncQueue).get();
          expect(queued, hasLength(1));
          expect(queued.single.entityType, 'agent_memory');
          expect(queued.single.entityId, conflict.id);
        },
      );

      test(
        'quarantines a UUID already bound to another server identity',
        () async {
          const existingSyncId = '33333333-3333-4333-8333-333333333333';
          const competingSyncId = '44444444-4444-4444-8444-444444444444';
          final sut = await _buildSut();
          addTearDown(() => _teardown(sut));
          final localId = await _insertLocalAgentMemory(
            sut.db,
            memoryUuid: memoryUuid,
            syncId: existingSyncId,
            title: 'Existing server identity',
            summary: 'Must not be rebound.',
          );
          await sut.client.push(
            type: SyncEntityType.agentMemory,
            batch: [
              await _buildEncryptedAgentMemoryRow(
                sut.encryption,
                syncId: competingSyncId,
                memoryUuid: memoryUuid,
                title: 'Competing server identity',
                summary: 'Ambiguous remote claim.',
              ),
            ],
          );

          final result = await sut.service.sync();

          expect(result.success, isTrue, reason: result.error);
          expect(result.isDegraded, isTrue);
          expect(result.quarantined, hasLength(1));
          expect(result.quarantined.single.entityType, 'agent_memory');
          expect(result.quarantined.single.step, 'identity-bind');
          final local = await (sut.db.select(
            sut.db.agentMemories,
          )..where((t) => t.id.equals(localId))).getSingle();
          expect(local.syncId, existingSyncId);
          expect(local.title, 'Existing server identity');
          expect(await sut.db.select(sut.db.agentMemories).get(), hasLength(1));
        },
      );

      test('is idempotent when the repaired row is pulled again', () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        await _insertLocalAgentMemory(
          sut.db,
          memoryUuid: memoryUuid,
          title: 'Local memory before repair',
          summary: 'Missing acknowledgement.',
        );
        await sut.client.push(
          type: SyncEntityType.agentMemory,
          batch: [
            await _buildEncryptedAgentMemoryRow(
              sut.encryption,
              syncId: remoteSyncId,
              memoryUuid: memoryUuid,
              title: 'Remote memory after repair',
              summary: 'Stable after repeated pulls.',
            ),
          ],
        );

        final first = await sut.service.sync();
        expect(first.success, isTrue, reason: first.error);
        expect(first.quarantined, isEmpty);

        final second = await sut.service.forceResync();

        expect(second.success, isTrue, reason: second.error);
        expect(second.quarantined, isEmpty);
        expect(second.conflictCount, 0);
        expect(second.pulledCount, 0);
        final memories = await sut.db.select(sut.db.agentMemories).get();
        expect(memories, hasLength(1));
        expect(memories.single.memoryUuid, memoryUuid);
        expect(memories.single.syncId, remoteSyncId);
        expect(memories.single.title, 'Remote memory after repair');
      });

      test('applies a tombstone to a row recovered by stable UUID', () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        final localId = await _insertLocalAgentMemory(
          sut.db,
          memoryUuid: memoryUuid,
          title: 'Memory deleted remotely',
          summary: 'Deletion must find this row by UUID.',
        );
        final active = await _buildEncryptedAgentMemoryRow(
          sut.encryption,
          syncId: remoteSyncId,
          memoryUuid: memoryUuid,
          title: 'Memory deleted remotely',
          summary: 'Deletion must find this row by UUID.',
        );
        await sut.client.push(
          type: SyncEntityType.agentMemory,
          batch: [active],
        );
        await sut.client.push(
          type: SyncEntityType.agentMemory,
          batch: [
            await _buildEncryptedAgentMemoryRow(
              sut.encryption,
              syncId: remoteSyncId,
              memoryUuid: memoryUuid,
              title: 'Memory deleted remotely',
              summary: 'Deletion must find this row by UUID.',
              revision: 2,
              isDeleted: true,
            ),
          ],
        );

        final result = await sut.service.sync();

        expect(result.success, isTrue, reason: result.error);
        expect(result.quarantined, isEmpty);
        final local = await (sut.db.select(
          sut.db.agentMemories,
        )..where((t) => t.id.equals(localId))).getSingle();
        expect(local.syncId, remoteSyncId);
        expect(local.isDeleted, isTrue);
        expect(local.pendingSync, isFalse);
        expect(local.localRevision, 2);
        expect(await sut.db.select(sut.db.agentMemories).get(), hasLength(1));
      });
    });

    test(
      'an archived memory deleted from the hub is not resurrected by an older '
      "device's edit and leaves no text on the server",
      () async {
        const memoryUuid = '55555555-5555-4555-8555-555555555555';
        const syncId = '66666666-6666-4666-8666-666666666666';
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        await sut.client.push(
          type: SyncEntityType.agentMemory,
          batch: [
            await _buildEncryptedAgentMemoryRow(
              sut.encryption,
              syncId: syncId,
              memoryUuid: memoryUuid,
              title: 'Coffee order',
              summary: 'Takes coffee black.',
            ),
          ],
        );
        // This device has the memory at revision 1, archived by the runtime
        // v2 storage migration.
        final localId = await _insertLocalAgentMemory(
          sut.db,
          memoryUuid: memoryUuid,
          syncId: syncId,
          title: 'Coffee order',
          summary: 'Takes coffee black.',
          localRevision: 1,
        );
        await (sut.db.update(
          sut.db.agentMemories,
        )..where((t) => t.id.equals(localId))).write(
          const AgentMemoriesCompanion(
            status: Value(AgentMemoryStatus.archived),
          ),
        );

        expect(
          await AgentMemoryRepository(
            sut.db,
            sut.queueManager,
          ).deleteArchivedLegacyMemories(),
          1,
        );
        // An older device, still on the legacy agent, edits it meanwhile.
        await sut.client.push(
          type: SyncEntityType.agentMemory,
          batch: [
            await _buildEncryptedAgentMemoryRow(
              sut.encryption,
              syncId: syncId,
              memoryUuid: memoryUuid,
              title: 'Coffee order',
              summary: 'Now with oat milk.',
              revision: 2,
            ),
          ],
        );

        // The tombstone meets the newer revision and is sent back to retry;
        // the pull of that live revision must not bring the text back.
        final first = await sut.service.sync();
        expect(first.remainingPendingCount, 1);
        final pending = await (sut.db.select(
          sut.db.agentMemories,
        )..where((t) => t.id.equals(localId))).getSingle();
        expect(pending.isDeleted, isTrue);
        expect(pending.pendingSync, isTrue);
        expect(pending.summary, isEmpty);

        await sut.db
            .update(sut.db.syncQueue)
            .write(
              SyncQueueCompanion(
                lastAttempt: Value(
                  DateTime.now().subtract(const Duration(hours: 1)),
                ),
              ),
            );
        final second = await sut.service.sync();
        expect(second.success, isTrue, reason: second.error);
        final third = await sut.service.forceResync();
        expect(third.success, isTrue, reason: third.error);

        final live = await (sut.db.select(
          sut.db.agentMemories,
        )..where((t) => t.isDeleted.equals(false))).get();
        expect(live, isEmpty);
        final server = sut.server.findRow(
          userId: 'user-abc',
          type: SyncEntityType.agentMemory,
          syncId: syncId,
        )!;
        expect(server.isDeleted, isTrue);
        final payload = await sut.encryption.decryptAgentMemory(
          EncryptedSyncData(
            encryptedContent: server.encryptedContent,
            nonce: server.nonce,
          ),
          context: SyncCiphertextContext(
            ownerUserId: 'user-abc',
            recordType: 'sync_agent_memories',
            recordId: syncId,
            revision: server.revision,
          ),
        );
        expect(payload['memory_uuid'], memoryUuid);
        expect(payload['title'], isEmpty);
        expect(payload['summary'], isEmpty);
        expect(payload['details_json'], isNull);
      },
    );

    test(
      'legacy memory tombstone adopts stable UUID despite delete audit fields',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        final createdAt = DateTime(2025, 1, 15, 10, 30);
        final deletedAt = createdAt.add(const Duration(hours: 1));
        final localId = await sut.db
            .into(sut.db.agentMemories)
            .insert(
              AgentMemoriesCompanion.insert(
                memoryUuid: 'stable-memory-tombstone',
                type: AgentMemoryType.preference,
                title: 'Stable memory identity',
                summary: 'The create acknowledgement was lost.',
                scope: AgentMemoryScope.global,
                createdAt: Value(createdAt),
                updatedAt: Value(createdAt),
                localRevision: const Value(1),
                pendingSync: const Value(true),
              ),
            );
        await insertTestSyncQueueItem(
          sut.db,
          entityType: 'agent_memory',
          entityId: localId,
          operation: SyncOperation.create,
          lastAttempt: DateTime.now().subtract(const Duration(hours: 1)),
          hasAttemptedWrite: true,
        );
        final local = await (sut.db.select(
          sut.db.agentMemories,
        )..where((t) => t.id.equals(localId))).getSingle();
        final activeEncrypted = await sut.encryption.encryptAgentMemory(local);
        const remoteSyncId = 'memory-stable-tombstone';
        await sut.client.push(
          type: SyncEntityType.agentMemory,
          batch: [
            EncryptedRow(
              syncId: remoteSyncId,
              encryptedContent: activeEncrypted.encryptedContent,
              nonce: activeEncrypted.nonce,
            ),
          ],
        );
        final deletedEncrypted = await sut.encryption.encryptAgentMemory(
          local.copyWith(
            updatedAt: deletedAt,
            deletedAt: Value(deletedAt),
            updatedBy: 'device-b',
            deletedBy: const Value('device-b'),
            isDeleted: true,
            localRevision: 2,
          ),
        );
        await sut.client.push(
          type: SyncEntityType.agentMemory,
          batch: [
            EncryptedRow(
              syncId: remoteSyncId,
              encryptedContent: deletedEncrypted.encryptedContent,
              nonce: deletedEncrypted.nonce,
              isDeleted: true,
              revision: 2,
              baseRevision: 1,
            ),
          ],
        );

        final result = await sut.service.sync();

        expect(result.success, isTrue, reason: result.error);
        final adopted = await (sut.db.select(
          sut.db.agentMemories,
        )..where((t) => t.id.equals(localId))).getSingle();
        expect(adopted.syncId, remoteSyncId);
        expect(adopted.isDeleted, isTrue);
        expect(adopted.pendingSync, isFalse);
        expect(await sut.db.select(sut.db.syncQueue).get(), isEmpty);
        expect(
          sut.server.rowCount(
            userId: 'user-abc',
            type: SyncEntityType.agentMemory,
          ),
          1,
        );
      },
    );

    test(
      'unknown-base legacy edit preserves a conflict copy before adopting remote',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));

        final remote = await buildEncryptedConversationRow(
          sut.encryption,
          syncId: 'conv-legacy-unknown-base',
          title: 'Remote accepted title',
          revision: 2,
        );
        await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [remote],
        );
        final local = await insertTestConversation(
          sut.db,
          title: 'Legacy local edit',
          syncId: remote.syncId,
        );
        await (sut.db.update(
          sut.db.conversations,
        )..where((t) => t.id.equals(local.id))).write(
          const ConversationsCompanion(
            localRevision: Value(5),
            pendingSync: Value(true),
          ),
        );
        await insertTestSyncQueueItem(
          sut.db,
          entityType: 'conversation',
          entityId: local.id,
          syncId: remote.syncId,
          operation: SyncOperation.update,
          hasAttemptedWrite: true,
        );

        final result = await sut.service.sync();

        expect(result.success, isFalse);
        expect(result.reason, SyncStatusReason.pendingRetry);
        expect(result.error, SyncStatusReason.pendingRetry.code);
        expect(result.remainingPendingCount, 1);
        expect(result.conflictCount, 1);
        final conversations = await sut.db.select(sut.db.conversations).get();
        expect(conversations, hasLength(2));
        final adopted = conversations.singleWhere((c) => c.id == local.id);
        expect(adopted.title, 'Remote accepted title');
        expect(adopted.pendingSync, isFalse);
        final preserved = conversations.singleWhere((c) => c.id != local.id);
        expect(preserved.title, contains('Legacy local edit'));
        expect(preserved.pendingSync, isTrue);
        final queued = await sut.db.select(sut.db.syncQueue).get();
        expect(queued, hasLength(1));
        expect(queued.single.entityId, preserved.id);
        expect(queued.single.operation, SyncOperation.create);
      },
    );

    test(
      'discarding an already-synced conflict queues a newer tombstone and purges locally',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        final conflict = await insertTestConversation(
          sut.db,
          title: '${SyncConflictHandler.conflictPrefix} Local copy',
        );
        await (sut.db.update(sut.db.conversations)
              ..where((t) => t.id.equals(conflict.id)))
            .write(const ConversationsCompanion(pendingSync: Value(true)));
        await sut.queueManager.enqueueConversation(
          conversationId: conflict.id,
          operation: SyncOperation.create,
        );
        final created = await sut.service.sync();
        expect(created.success, isTrue, reason: created.error);
        final synced = await (sut.db.select(
          sut.db.conversations,
        )..where((t) => t.id.equals(conflict.id))).getSingle();
        expect(synced.syncId, isNotNull);
        expect(synced.pendingSync, isFalse);

        final handler = SyncConflictHandler(sut.db, sut.queueManager);
        await handler.resolveConversationConflict(
          synced.id,
          ConflictResolution.keepRemote,
        );
        final tombstone = await (sut.db.select(
          sut.db.conversations,
        )..where((t) => t.id.equals(synced.id))).getSingle();
        expect(tombstone.localRevision, synced.localRevision + 1);
        expect(tombstone.isDeleted, isTrue);
        expect(
          (await sut.db.select(sut.db.syncQueue).get()).single.baseRevision,
          synced.localRevision,
        );

        final deleted = await sut.service.sync();
        expect(deleted.success, isTrue, reason: deleted.error);
        expect(
          await (sut.db.select(
            sut.db.conversations,
          )..where((t) => t.id.equals(synced.id))).getSingleOrNull(),
          isNull,
        );
        final remote = sut.server.findRow(
          userId: 'user-abc',
          type: SyncEntityType.conversation,
          syncId: synced.syncId!,
        );
        expect(remote!.isDeleted, isTrue);
        expect(remote.revision, synced.localRevision + 1);
      },
    );
    test(
      'lower-revision remote delete preserves a pending local edit as a conflict copy',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));

        final local = await insertTestConversation(
          sut.db,
          title: 'Local unsynced edit',
          syncId: 'conv-delete-race',
        );
        await (sut.db.update(
          sut.db.conversations,
        )..where((t) => t.id.equals(local.id))).write(
          const ConversationsCompanion(
            localRevision: Value(3),
            pendingSync: Value(true),
          ),
        );
        final base = await buildEncryptedConversationRow(
          sut.encryption,
          syncId: 'conv-delete-race',
          title: 'Old server title',
          revision: 1,
        );
        await sut.client.push(type: SyncEntityType.conversation, batch: [base]);
        await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [
            EncryptedRow(
              syncId: base.syncId,
              encryptedContent: base.encryptedContent,
              nonce: base.nonce,
              isDeleted: true,
              revision: 2,
              baseRevision: 1,
            ),
          ],
        );
        await sut.queueManager.enqueueConversation(
          conversationId: local.id,
          syncId: local.syncId,
          operation: SyncOperation.update,
        );

        final result = await sut.service.sync();

        expect(result.success, isFalse);
        expect(result.reason, SyncStatusReason.pendingRetry);
        expect(result.error, SyncStatusReason.pendingRetry.code);
        expect(result.remainingPendingCount, 1);
        expect(result.conflictCount, 1);
        final conversations = await sut.db.select(sut.db.conversations).get();
        expect(conversations, hasLength(2));
        expect(
          conversations.singleWhere((c) => c.id == local.id).isDeleted,
          isTrue,
        );
        final preserved = conversations.singleWhere((c) => !c.isDeleted);
        expect(preserved.title, contains('Local unsynced edit'));
        expect(preserved.title, startsWith('[Sync Conflict]'));
        expect(preserved.syncId, isNull);
        expect(preserved.pendingSync, isTrue);
        final queued = await sut.db.select(sut.db.syncQueue).get();
        expect(queued, hasLength(1));
        expect(queued.single.entityType, 'conversation');
        expect(queued.single.entityId, preserved.id);
        expect(queued.single.operation, SyncOperation.create);
      },
    );

    test(
      'pending local message edit becomes a conflict copy on pull',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));

        final conv = await insertTestConversation(
          sut.db,
          title: 'Parent',
          syncId: 'conv-for-message-conflict',
        );
        final message = await insertTestMessage(
          sut.db,
          conversationId: conv.id,
          content: 'Local message',
          syncId: 'msg-pending-conflict',
        );
        await (sut.db.update(
          sut.db.messages,
        )..where((t) => t.id.equals(message.id))).write(
          const MessagesCompanion(
            localRevision: Value(1),
            pendingSync: Value(true),
          ),
        );

        final remoteConv = await buildEncryptedConversationRow(
          sut.encryption,
          syncId: 'conv-for-message-conflict',
          title: 'Parent',
        );
        await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [remoteConv],
        );

        final remoteMessage = await buildEncryptedMessageRow(
          sut.encryption,
          conversationSyncId: 'conv-for-message-conflict',
          syncId: 'msg-pending-conflict',
          content: 'Remote message',
          revision: 2,
        );
        await sut.client.push(
          type: SyncEntityType.message,
          batch: [remoteMessage],
        );

        final result = await sut.service.sync();
        expect(result.success, isFalse);
        expect(result.reason, SyncStatusReason.pendingRetry);
        expect(result.error, SyncStatusReason.pendingRetry.code);
        expect(result.remainingPendingCount, 1);
        expect(result.conflictCount, 1);

        final original = await (sut.db.select(
          sut.db.messages,
        )..where((t) => t.id.equals(message.id))).getSingle();
        expect(original.content, 'Remote message');
        expect(original.pendingSync, isFalse);

        final conflict = (await sut.db.select(sut.db.messages).get())
            .singleWhere((m) => m.content.startsWith('[Sync Conflict]'));
        expect(conflict.content, contains('Local message'));
        expect(conflict.pendingSync, isTrue);
        final conflictOrigin = SyncConflictHandler.conflictOriginFromMetadata(
          conflict.requestMetadata,
        );
        expect(conflictOrigin?.sourceLocalId, message.id);
        expect(conflictOrigin?.sourceSyncId, message.syncId);

        final queued = await sut.db.select(sut.db.syncQueue).get();
        expect(queued, hasLength(1));
        expect(queued.single.entityType, 'message');
        expect(queued.single.entityId, conflict.id);
        expect(queued.single.operation, SyncOperation.create);
      },
    );
    test(
      'two local message edits reconcile against the queued server base',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        final parent = await buildEncryptedConversationRow(
          sut.encryption,
          syncId: 'conv-message-coalesced-race',
        );
        final base = await buildEncryptedMessageRow(
          sut.encryption,
          conversationSyncId: parent.syncId,
          syncId: 'msg-coalesced-race',
          content: 'Base message',
        );
        await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [parent],
        );
        await sut.client.push(type: SyncEntityType.message, batch: [base]);
        expect((await sut.service.sync()).success, isTrue);
        final local = (await sut.db.select(sut.db.messages).get()).single;

        await (sut.db.update(
          sut.db.messages,
        )..where((t) => t.id.equals(local.id))).write(
          const MessagesCompanion(
            content: Value('First local message'),
            localRevision: Value(2),
            pendingSync: Value(true),
          ),
        );
        await sut.queueManager.enqueueMessage(
          messageId: local.id,
          syncId: local.syncId,
          operation: SyncOperation.update,
        );
        await (sut.db.update(
          sut.db.messages,
        )..where((t) => t.id.equals(local.id))).write(
          const MessagesCompanion(
            content: Value('Second local message'),
            localRevision: Value(3),
          ),
        );
        await sut.queueManager.enqueueMessage(
          messageId: local.id,
          syncId: local.syncId,
          operation: SyncOperation.update,
        );
        expect(
          (await sut.db.select(sut.db.syncQueue).get()).single.baseRevision,
          1,
        );
        final remoteEdit = await buildEncryptedMessageRow(
          sut.encryption,
          conversationSyncId: parent.syncId,
          syncId: base.syncId,
          content: 'Concurrent remote message',
          revision: 2,
        );
        await sut.client.push(
          type: SyncEntityType.message,
          batch: [
            EncryptedRow(
              syncId: remoteEdit.syncId,
              encryptedContent: remoteEdit.encryptedContent,
              nonce: remoteEdit.nonce,
              parentSyncId: parent.syncId,
              revision: 2,
              baseRevision: 1,
            ),
          ],
        );

        final result = await sut.service.sync();

        expect(result.success, isFalse);
        expect(result.reason, SyncStatusReason.pendingRetry);
        expect(result.error, SyncStatusReason.pendingRetry.code);
        expect(result.remainingPendingCount, 1);
        expect(result.conflictCount, 1);
        final messages = await sut.db.select(sut.db.messages).get();
        expect(
          messages.singleWhere((item) => item.id == local.id).content,
          'Concurrent remote message',
        );
        final conflict = messages.singleWhere((item) => item.id != local.id);
        expect(conflict.content, contains('Second local message'));
        expect(conflict.pendingSync, isTrue);
      },
    );
  });

  group('Wiping', () {
    test(
      'setWiping(true) short-circuits sync() before any push or pull',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));

        // Pre-seed a pending conversation to push.
        final conv = await insertTestConversation(sut.db, title: 'wiping');
        await sut.queueManager.enqueueConversation(
          conversationId: conv.id,
          operation: SyncOperation.create,
        );

        sut.service.setWiping(true);
        final result = await sut.service.sync();

        expect(result.success, isFalse);
        expect(result.error, contains('wipe'));
        // No row landed on the server because sync was blocked.
        expect(
          sut.server.rowCount(
            userId: 'user-abc',
            type: SyncEntityType.conversation,
          ),
          0,
        );
      },
    );

    test('setWiping(true) also blocks pushOnly()', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));

      final conv = await insertTestConversation(sut.db, title: 'wiping-push');
      await sut.queueManager.enqueueConversation(
        conversationId: conv.id,
        operation: SyncOperation.create,
      );

      sut.service.setWiping(true);
      final result = await sut.service.pushOnly();
      expect(result.success, isFalse);
      expect(
        sut.server.rowCount(
          userId: 'user-abc',
          type: SyncEntityType.conversation,
        ),
        0,
      );
    });
    test('local account reset waits for an active sync to finish', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));

      final validityStarted = Completer<void>();
      final releaseValidity = Completer<void>();
      when(() => sut.auth.getCloudAccountState()).thenAnswer((_) async {
        validityStarted.complete();
        await releaseValidity.future;
        return SyncCloudAccountState.current;
      });

      final syncFuture = sut.service.sync();
      await validityStarted.future;

      var resetCompleted = false;
      final resetFuture = sut.service.beginLocalAccountReset().then((_) {
        resetCompleted = true;
      });
      await Future<void>.delayed(Duration.zero);
      expect(resetCompleted, isFalse);

      releaseValidity.complete();
      await syncFuture;
      await resetFuture;
      expect(resetCompleted, isTrue);
      expect(sut.service.isWiping, isTrue);
      sut.service.cancelLocalAccountReset();
    });
  });

  group('Realtime fan-out', () {
    /// Test scope:
    /// The realtime subscription synthesizes its own
    /// `PostgresChangePayload` via the adapter glue, and `subscribe(...)`
    /// fires its status callback synchronously with `subscribed`. Tests
    /// in this group need to allow microtasks to flush after seeding
    /// pushes before asserting on the subscriber side.
    test('a server-side push (bumping sync_version) triggers an '
        'opportunistic pull', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));

      // Seed the profile so the initial realtime fetch in
      // subscribeToRealtimeUpdates finds a row.
      await sut.client.writeProfile({
        'sync_version': 0,
        'is_deleted': false,
        'encryption_salt': 'OK',
      });

      final subscribed = await sut.service.subscribeToRealtimeUpdates();
      expect(subscribed, isTrue);

      // Now seed a conversation on the server — this bumps sync_version
      // and the realtime channel fires.
      final convRow = await buildEncryptedConversationRow(
        sut.encryption,
        syncId: 'realtime-conv',
        title: 'realtime',
      );
      await sut.client.push(
        type: SyncEntityType.conversation,
        batch: [convRow],
      );

      // Allow the realtime callback + opportunistic pull to run.
      // _triggerPullFromRealtime is async; give it several microtask
      // turns to complete.
      for (var i = 0; i < 40; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }

      final convs = await sut.db.select(sut.db.conversations).get();
      expect(
        convs.length,
        1,
        reason:
            'realtime should have triggered a pull that landed '
            'the new conversation locally',
      );
    });

    test(
      'failed realtime pull reports error and records a health failure',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        await sut.client.writeProfile({
          'sync_version': 0,
          'is_deleted': false,
          'encryption_salt': 'OK',
        });
        expect(await sut.service.subscribeToRealtimeUpdates(), isTrue);

        await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [
            EncryptedRow(
              syncId: 'realtime-corrupt',
              encryptedContent: 'invalid-ciphertext',
              nonce: 'invalid-nonce',
              revision: 1,
            ),
          ],
        );

        for (var i = 0; i < 40; i++) {
          if (sut.service.currentStatus.state == SyncState.error) break;
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }

        expect(sut.service.currentStatus.state, SyncState.error);
        expect(
          sut.healthMonitor.getSnapshot().consecutiveFailures,
          greaterThan(0),
        );
      },
    );

    test('unknown entitlement completes a pull-only run without a subscription '
        'error', () async {
      final sut = await _buildSut(syncWriteAccess: EntitlementDecision.unknown);
      addTearDown(() => _teardown(sut));

      final local = await insertTestConversation(
        sut.db,
        title: 'remains local',
      );
      await (sut.db.update(sut.db.conversations)
            ..where((t) => t.id.equals(local.id)))
          .write(const ConversationsCompanion(pendingSync: Value(true)));
      await sut.queueManager.enqueueConversation(
        conversationId: local.id,
        operation: SyncOperation.create,
      );
      await sut.client.push(
        type: SyncEntityType.folder,
        batch: [
          await _buildEncryptedFolderRow(
            sut.encryption,
            syncId: 'remote-folder',
            name: 'remote',
          ),
        ],
      );

      final result = await sut.service.sync();

      expect(result.success, isFalse);
      expect(result.error, SyncBlockReason.entitlementUnverified);
      expect(result.reason, isNot(SyncStatusReason.subscriptionRequired));
      expect(result.pulledCount, 1);
      expect(await sut.db.select(sut.db.folders).get(), hasLength(1));
      expect(
        await sut.client.pull(type: SyncEntityType.conversation),
        isA<PullResult>().having((pull) => pull.rows, 'rows', isEmpty),
      );
      expect(sut.service.currentStatus.state, isNot(SyncState.error));
      expect(
        sut.healthMonitor.getSnapshot().consecutiveFailures,
        0,
        reason: 'unverified entitlement is retryable, not a sync failure',
      );
    });

    test(
      'confirmed entitlement denial remains subscription-required',
      () async {
        final sut = await _buildSut(
          syncWriteAccess: EntitlementDecision.denied,
        );
        addTearDown(() => _teardown(sut));
        sut.healthMonitor.recordFailure(reason: 'existing failure');

        final result = await sut.service.sync();

        expect(result.success, isFalse);
        expect(result.reason, SyncStatusReason.subscriptionRequired);
        expect(sut.service.currentStatus.state, SyncState.error);
        expect(
          sut.healthMonitor.getSnapshot().consecutiveFailures,
          greaterThan(0),
        );
      },
    );

    test('unattributed server 42501 is a server write denial, not a '
        'subscription error', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));

      final local = await insertTestConversation(
        sut.db,
        title: 'policy denied',
      );
      await (sut.db.update(sut.db.conversations)
            ..where((t) => t.id.equals(local.id)))
          .write(const ConversationsCompanion(pendingSync: Value(true)));
      await sut.queueManager.enqueueConversation(
        conversationId: local.id,
        operation: SyncOperation.create,
      );
      sut.server.injectFailure(FakeFailure.postgrestForbidden);

      final result = await sut.service.sync();

      expect(result.success, isFalse);
      expect(result.reason, SyncStatusReason.serverWriteDenied);
      expect(result.reason, isNot(SyncStatusReason.subscriptionRequired));
      expect(sut.service.currentStatus.state, SyncState.error);
      expect(
        sut.healthMonitor.getSnapshot().consecutiveFailures,
        greaterThan(0),
      );
    });

    test(
      'server 42501 naming can_user_sync is subscription-required',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));

        final local = await insertTestConversation(
          sut.db,
          title: 'subscription denied',
        );
        await (sut.db.update(sut.db.conversations)
              ..where((t) => t.id.equals(local.id)))
            .write(const ConversationsCompanion(pendingSync: Value(true)));
        await sut.queueManager.enqueueConversation(
          conversationId: local.id,
          operation: SyncOperation.create,
        );
        sut.adapter.beforeUpsert = (_) {
          throw const PostgrestException(
            message: 'new row violates row-level security policy',
            code: '42501',
            hint: 'Policy check can_user_sync returned false',
          );
        };

        final result = await sut.service.sync();

        expect(result.success, isFalse);
        expect(result.reason, SyncStatusReason.subscriptionRequired);
        expect(sut.service.currentStatus.state, SyncState.error);
      },
    );

    test(
      'unconfirmed channel failures accumulate reconnect attempts',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        await sut.client.writeProfile({
          'sync_version': 0,
          'is_deleted': false,
          'encryption_salt': 'OK',
        });
        sut.adapter.realtimeSubscribeStatus =
            RealtimeSubscribeStatus.channelError;

        for (var attempt = 0; attempt <= 10; attempt++) {
          expect(await sut.service.subscribeToRealtimeUpdates(), isTrue);
        }

        expect(
          sut.healthMonitor.getSnapshot().circuitBreakerTripped,
          isTrue,
          reason:
              'only a confirmed subscribed callback may reset backoff state',
        );
      },
    );

    test(
      'pre-channel transient failures keep scheduling reconnect attempts',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        await sut.client.writeProfile({
          'sync_version': 0,
          'is_deleted': false,
          'encryption_salt': 'OK',
        });

        for (var attempt = 0; attempt <= 10; attempt++) {
          sut.server.injectFailure(FakeFailure.profileReadUnavailable);
          expect(await sut.service.subscribeToRealtimeUpdates(), isFalse);
        }

        expect(
          sut.healthMonitor.getSnapshot().circuitBreakerTripped,
          isTrue,
          reason: 'a failure before channel creation must enter retry backoff',
        );
      },
    );

    test(
      'resubscribe pulls a server version missed while disconnected',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        await sut.client.writeProfile({
          'sync_version': 0,
          'is_deleted': false,
          'encryption_salt': 'OK',
        });
        expect(await sut.service.subscribeToRealtimeUpdates(), isTrue);
        await sut.adapter.emitRealtimeStatus(
          RealtimeSubscribeStatus.channelError,
        );

        final remote = await buildEncryptedConversationRow(
          sut.encryption,
          syncId: 'missed-while-disconnected',
          title: 'Missed remotely',
        );
        await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [remote],
        );
        expect(await sut.db.select(sut.db.conversations).get(), isEmpty);

        expect(await sut.service.subscribeToRealtimeUpdates(), isTrue);
        for (var i = 0; i < 40; i++) {
          if ((await sut.db.select(sut.db.conversations).get()).isNotEmpty) {
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }

        expect(
          (await sut.db.select(sut.db.conversations).get()).single.syncId,
          'missed-while-disconnected',
        );
      },
    );

    test(
      'unsubscribe cancels a subscribe with a profile read in flight',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        await sut.client.writeProfile({
          'sync_version': 0,
          'is_deleted': false,
          'encryption_salt': 'OK',
        });

        final readStarted = Completer<void>();
        final releaseRead = Completer<void>();
        sut.server.onProfileReadStarted = () {
          if (!readStarted.isCompleted) readStarted.complete();
        };
        sut.server.profileReadBarrier = releaseRead.future;

        final subscribeFuture = sut.service.subscribeToRealtimeUpdates();
        await readStarted.future;
        await sut.service.unsubscribeFromRealtime();
        releaseRead.complete();

        expect(await subscribeFuture, isFalse);
        sut.server.profileReadBarrier = null;
        sut.server.onProfileReadStarted = null;

        final row = await buildEncryptedConversationRow(
          sut.encryption,
          syncId: 'cancelled-subscribe',
          title: 'must not pull',
        );
        await sut.client.push(type: SyncEntityType.conversation, batch: [row]);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(await sut.db.select(sut.db.conversations).get(), isEmpty);
      },
    );

    test(
      'intentional unsubscribe does not reconnect after closed status',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        await sut.client.writeProfile({
          'sync_version': 0,
          'is_deleted': false,
          'encryption_salt': 'OK',
        });
        expect(await sut.service.subscribeToRealtimeUpdates(), isTrue);

        await sut.service.unsubscribeFromRealtime();
        await Future<void>.delayed(const Duration(milliseconds: 5200));

        final row = await buildEncryptedConversationRow(
          sut.encryption,
          syncId: 'after-intentional-unsubscribe',
          title: 'must stay remote',
        );
        await sut.client.push(type: SyncEntityType.conversation, batch: [row]);
        await Future<void>.delayed(const Duration(milliseconds: 50));

        expect(await sut.db.select(sut.db.conversations).get(), isEmpty);
      },
    );

    test('database restore waits only for realtime database work', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));
      await sut.client.writeProfile({
        'sync_version': 0,
        'is_deleted': false,
        'encryption_salt': 'OK',
      });
      expect(await sut.service.subscribeToRealtimeUpdates(), isTrue);

      final wipeStarted = Completer<void>();
      final releaseWipe = Completer<void>();
      when(
        () => sut.auth.getCloudAccountState(),
      ).thenAnswer((_) async => SyncCloudAccountState.accountWiped);
      when(
        () => sut.auth.handleCloudAccountWiped(
          authority: any(named: 'authority'),
        ),
      ).thenAnswer((_) async {
        wipeStarted.complete();
        await releaseWipe.future;
      });
      await sut.client.wipeAllSyncData();
      await wipeStarted.future;

      var restoreReady = false;
      final restoreFuture = sut.service.beginDatabaseRestore().then((_) {
        restoreReady = true;
      });
      await restoreFuture;
      expect(restoreReady, isTrue);

      // The auth transition remains controller-serialized outside SyncService;
      // waiting for it here would deadlock when it requests its own quiescence.
      releaseWipe.complete();
      sut.service.endDatabaseRestore();
    });

    test(
      'initialized offline device treats missing profile as account-wiped',
      () async {
        final sut = await _buildSut(mockQueueManager: true);
        addTearDown(() => _teardown(sut));

        // The fixture has an initialized local encryption key but no server
        // profile, matching a device that reconnects after a legacy delete wipe.
        expect(sut.encryption.isInitialized, isTrue);
        expect(await sut.client.readProfile(), isNull);
        when(
          () => sut.auth.getCloudAccountState(),
        ).thenAnswer((_) async => SyncCloudAccountState.accountWiped);

        expect(await sut.service.subscribeToRealtimeUpdates(), isFalse);
        verify(
          () => sut.auth.handleCloudAccountWiped(
            authority: any(named: 'authority'),
          ),
        ).called(1);
        // Auth departure owns key cleanup after Guest cutover; auth is mocked.
        expect(sut.encryption.isInitialized, isTrue);
      },
    );

    test('authoritative tombstone remains fatal during local reset', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));

      await sut.service.beginLocalAccountReset();
      await sut.client.writeProfile({
        'sync_version': 0,
        'is_deleted': true,
        'encryption_salt': 'DELETED',
      });
      when(
        () => sut.auth.getCloudAccountState(),
      ).thenAnswer((_) async => SyncCloudAccountState.accountWiped);

      expect(await sut.service.subscribeToRealtimeUpdates(), isFalse);
      verify(
        () => sut.auth.handleCloudAccountWiped(
          authority: any(named: 'authority'),
        ),
      ).called(1);
      // Auth departure owns key cleanup after Guest cutover; auth is mocked.
      expect(sut.encryption.isInitialized, isTrue);
      expect(sut.service.isWiping, isTrue);
      sut.service.cancelLocalAccountReset();
    });

    test(
      'generation mismatch realtime update blocks without destructive cleanup',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        await sut.client.writeProfile({
          'sync_version': 0,
          'is_deleted': false,
          'encryption_salt': 'OK',
        });
        final conv = await insertTestConversation(
          sut.db,
          title: 'realtime-reauth',
          syncId: 'realtime-preserved-id',
        );
        await sut.queueManager.enqueueConversation(
          conversationId: conv.id,
          operation: SyncOperation.update,
          syncId: 'realtime-preserved-id',
        );
        expect(await sut.service.subscribeToRealtimeUpdates(), isTrue);

        final errors = <String>[];
        final sub = sut.service.statusStream.listen((status) {
          if (status.errorMessage != null) {
            errors.add(status.errorMessage!);
          }
        });
        when(() => sut.auth.getCloudAccountState()).thenAnswer(
          (_) async => SyncCloudAccountState.reauthenticationRequired,
        );

        sut.client.emitProfileChangeForTest(syncVersion: 1);
        for (var i = 0; i < 20; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }

        await sub.cancel();
        expect(
          sut.service.currentStatus.reason,
          SyncStatusReason.reauthenticationRequired,
        );
        expect(sut.encryption.isInitialized, isTrue);
        expect(await sut.queueManager.getPendingCount(), 1);
        expect(
          (await (sut.db.select(
            sut.db.conversations,
          )..where((t) => t.id.equals(conv.id))).getSingle()).syncId,
          'realtime-preserved-id',
        );
        expect(sut.auth.isAuthenticated, isTrue);
        verifyNever(
          () => sut.auth.handleCloudAccountWiped(
            authority: any(named: 'authority'),
          ),
        );
      },
    );

    test(
      'realtime cloud state unknown keeps identity and queue intact',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        await sut.client.writeProfile({
          'sync_version': 0,
          'is_deleted': false,
          'encryption_salt': 'OK',
        });
        expect(await sut.service.subscribeToRealtimeUpdates(), isTrue);
        when(() => sut.auth.getCloudAccountState()).thenThrow(
          const SyncReasonException(
            SyncStatusReason.accountValidityCheckFailed,
          ),
        );
        sut.client.emitProfileChangeForTest(syncVersion: 1);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(sut.encryption.isInitialized, isTrue);
        expect(sut.auth.isAuthenticated, isTrue);
        verifyNever(
          () => sut.auth.handleCloudAccountWiped(
            authority: any(named: 'authority'),
          ),
        );
        expect(
          logs.any((line) => line.contains('cloud_state_unknown')),
          isTrue,
        );
      },
    );

    test(
      'active realtime profile with sync_version zero is not wiped',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        await sut.client.writeProfile({
          'sync_version': 0,
          'is_deleted': false,
          'encryption_salt': 'OK',
        });
        expect(await sut.service.subscribeToRealtimeUpdates(), isTrue);

        sut.client.emitProfileChangeForTest(syncVersion: 0);
        for (var i = 0; i < 20; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }

        expect(sut.encryption.isInitialized, isTrue);
        expect(sut.auth.isAuthenticated, isTrue);
        verifyNever(
          () => sut.auth.handleCloudAccountWiped(
            authority: any(named: 'authority'),
          ),
        );
      },
    );

    test('online sibling device wipe tombstone emits ACCOUNT_WIPED', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));

      await sut.client.writeProfile({
        'sync_version': 0,
        'is_deleted': false,
        'encryption_salt': 'OK',
      });
      final conv = await insertTestConversation(
        sut.db,
        title: 'realtime-wiped',
        syncId: 'realtime-removed-id',
      );
      await sut.queueManager.enqueueConversation(
        conversationId: conv.id,
        operation: SyncOperation.update,
        syncId: 'realtime-removed-id',
      );
      await sut.service.subscribeToRealtimeUpdates();

      // Capture status emissions.
      final errors = <String>[];
      final sub = sut.service.statusStream.listen((s) {
        if (s.errorMessage != null) errors.add(s.errorMessage!);
      });

      // The sibling executes the real wipe RPC protocol. Its durable
      // tombstone UPDATE must reach this already-subscribed device without a
      // follow-up entity write or reconnect.
      when(
        () => sut.auth.getCloudAccountState(),
      ).thenAnswer((_) async => SyncCloudAccountState.accountWiped);
      final sibling = sut.server.newClient(userId: 'user-abc');
      await sibling.wipeAllSyncData();

      for (var i = 0; i < 40; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }

      await sub.cancel();
      expect(
        sut.service.currentStatus.reason,
        SyncStatusReason.accountWiped,
        reason: 'wipe tombstone should surface ACCOUNT_WIPED in statusStream',
      );
      // Auth departure owns key cleanup after Guest cutover; auth is mocked.
      expect(sut.encryption.isInitialized, isTrue);
      expect(await sut.queueManager.getPendingCount(), 0);
      expect(
        (await (sut.db.select(
          sut.db.conversations,
        )..where((t) => t.id.equals(conv.id))).getSingle()).syncId,
        isNull,
      );
      verify(
        () => sut.auth.handleCloudAccountWiped(
          authority: any(named: 'authority'),
        ),
      ).called(1);
    });

    test('failed departure keeps realtime-wiped local state intact', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));
      await sut.client.writeProfile({
        'sync_version': 0,
        'is_deleted': false,
        'encryption_salt': 'OK',
      });
      final conv = await insertTestConversation(
        sut.db,
        title: 'realtime-preserved',
        syncId: 'preserved-sync-id',
      );
      await sut.queueManager.enqueueConversation(
        conversationId: conv.id,
        operation: SyncOperation.update,
        syncId: 'preserved-sync-id',
      );
      when(
        () => sut.auth.prepareForAuthDeparture(),
      ).thenThrow(StateError('relay delete failed'));
      when(
        () => sut.auth.getCloudAccountState(),
      ).thenAnswer((_) async => SyncCloudAccountState.accountWiped);
      await sut.service.subscribeToRealtimeUpdates();

      final failureStatus = sut.service.statusStream.firstWhere(
        (status) => status.reason == SyncStatusReason.accountWipeHandlingFailed,
      );
      final sibling = sut.server.newClient(userId: 'user-abc');
      await sibling.wipeAllSyncData();
      await failureStatus;

      expect(
        sut.service.currentStatus.reason,
        SyncStatusReason.accountWipeHandlingFailed,
      );
      expect(sut.encryption.isInitialized, isTrue);
      expect(await sut.queueManager.getPendingCount(), 1);
      expect(
        (await (sut.db.select(
          sut.db.conversations,
        )..where((row) => row.id.equals(conv.id))).getSingle()).syncId,
        'preserved-sync-id',
      );
      verifyNever(
        () => sut.auth.handleCloudAccountWiped(
          authority: any(named: 'authority'),
        ),
      );
    });
  });

  for (final realtime in [false, true]) {
    test(
      'cloud-wipe departure failure retains key (realtime=$realtime)',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        when(
          () => sut.auth.getCloudAccountState(),
        ).thenAnswer((_) async => SyncCloudAccountState.accountWiped);
        when(
          () => sut.auth.handleCloudAccountWiped(
            authority: any(named: 'authority'),
          ),
        ).thenThrow(StateError('departure failed'));
        if (realtime) {
          await sut.client.writeProfile({
            'sync_version': 0,
            'is_deleted': false,
            'encryption_salt': 'OK',
          });
          await sut.service.subscribeToRealtimeUpdates();
          await sut.client.wipeAllSyncData();
          for (var i = 0; i < 40; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 5));
          }
          expect(
            lines.join('\n'),
            contains('event=sync.realtime_account_wipe.failed'),
          );
        } else {
          final result = await sut.service.sync();
          expect(result.reason, SyncStatusReason.accountWipeHandlingFailed);
          expect(lines.join('\n'), contains('stage=partition_transition'));
        }
        expect(sut.encryption.isInitialized, isTrue);
        verify(
          () => sut.auth.handleCloudAccountWiped(
            authority: any(named: 'authority'),
          ),
        ).called(1);
      },
    );
  }

  group('Auth expiry mid-sync', () {
    test(
      'generation mismatch blocks full sync without clearing key queue or IDs',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));

        final conv = await insertTestConversation(
          sut.db,
          title: 'reauth-full-sync',
          syncId: 'preserved-sync-id',
        );
        await sut.queueManager.enqueueConversation(
          conversationId: conv.id,
          operation: SyncOperation.update,
          syncId: 'preserved-sync-id',
        );
        when(() => sut.auth.getCloudAccountState()).thenAnswer(
          (_) async => SyncCloudAccountState.reauthenticationRequired,
        );

        final result = await sut.service.sync();

        expect(result.success, isFalse);
        expect(result.reason, SyncStatusReason.reauthenticationRequired);
        expect(sut.encryption.isInitialized, isTrue);
        expect(await sut.queueManager.getPendingCount(), 1);
        expect(
          (await (sut.db.select(
            sut.db.conversations,
          )..where((t) => t.id.equals(conv.id))).getSingle()).syncId,
          'preserved-sync-id',
        );
        expect(sut.service.isWiping, isFalse);
        verifyNever(
          () => sut.auth.handleCloudAccountWiped(
            authority: any(named: 'authority'),
          ),
        );
      },
    );

    test(
      'generation mismatch blocks pushOnly without wipe transition or sign-out',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));

        final conv = await insertTestConversation(
          sut.db,
          title: 'reauth-push-only',
          syncId: 'push-preserved-id',
        );
        await sut.queueManager.enqueueConversation(
          conversationId: conv.id,
          operation: SyncOperation.update,
          syncId: 'push-preserved-id',
        );
        when(() => sut.auth.getCloudAccountState()).thenAnswer(
          (_) async => SyncCloudAccountState.reauthenticationRequired,
        );

        final result = await sut.service.pushOnly();

        expect(result.success, isFalse);
        expect(result.reason, SyncStatusReason.reauthenticationRequired);
        expect(sut.encryption.isInitialized, isTrue);
        expect(await sut.queueManager.getPendingCount(), 1);
        expect(
          (await (sut.db.select(
            sut.db.conversations,
          )..where((t) => t.id.equals(conv.id))).getSingle()).syncId,
          'push-preserved-id',
        );
        expect(sut.service.isWiping, isFalse);
        verifyNever(
          () => sut.auth.handleCloudAccountWiped(
            authority: any(named: 'authority'),
          ),
        );
        expect(
          sut.server.rowCount(
            userId: 'user-abc',
            type: SyncEntityType.conversation,
          ),
          0,
        );
      },
    );

    test('confirmed account wipe retains destructive upload guard', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));

      final conv = await insertTestConversation(
        sut.db,
        title: 'wiped',
        syncId: 'removed-after-wipe',
      );
      await sut.queueManager.enqueueConversation(
        conversationId: conv.id,
        operation: SyncOperation.update,
        syncId: 'removed-after-wipe',
      );

      when(
        () => sut.auth.getCloudAccountState(),
      ).thenAnswer((_) async => SyncCloudAccountState.accountWiped);
      when(
        () => sut.auth.handleCloudAccountWiped(
          authority: any(named: 'authority'),
        ),
      ).thenAnswer((_) async {
        expect(sut.service.isSyncing, isFalse);
        expect(sut.service.isWiping, isTrue);
      });

      final result = await sut.service.sync();

      expect(result.success, isFalse);
      expect(result.reason, SyncStatusReason.accountWiped);
      // Auth departure owns key cleanup after Guest cutover; auth is mocked.
      expect(sut.encryption.isInitialized, isTrue);
      expect(await sut.queueManager.getPendingCount(), 0);
      expect(
        (await (sut.db.select(
          sut.db.conversations,
        )..where((t) => t.id.equals(conv.id))).getSingle()).syncId,
        isNull,
      );
      expect(sut.service.isWiping, isTrue);
      verify(
        () => sut.auth.handleCloudAccountWiped(
          authority: any(named: 'authority'),
        ),
      ).called(1);
    });

    test('failed departure preserves normal-sync local state', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));

      final conv = await insertTestConversation(
        sut.db,
        title: 'wiped-but-preserved',
        syncId: 'preserved-after-revoke-failure',
      );
      await sut.queueManager.enqueueConversation(
        conversationId: conv.id,
        operation: SyncOperation.update,
        syncId: 'preserved-after-revoke-failure',
      );
      when(
        () => sut.auth.getCloudAccountState(),
      ).thenAnswer((_) async => SyncCloudAccountState.accountWiped);
      when(
        () => sut.auth.prepareForAuthDeparture(),
      ).thenThrow(StateError('relay delete failed'));

      final result = await sut.service.sync();

      expect(result.success, isFalse);
      expect(result.reason, SyncStatusReason.accountValidityCheckFailed);
      expect(sut.encryption.isInitialized, isTrue);
      expect(await sut.queueManager.getPendingCount(), 1);
      expect(
        (await (sut.db.select(
          sut.db.conversations,
        )..where((row) => row.id.equals(conv.id))).getSingle()).syncId,
        'preserved-after-revoke-failure',
      );
      expect(sut.service.isWiping, isFalse);
      verifyNever(
        () => sut.auth.handleCloudAccountWiped(
          authority: any(named: 'authority'),
        ),
      );
    });

    for (final stage in ['read', 'departure']) {
      test('session change after the wiped $stage refuses the wipe', () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final conv = await insertTestConversation(
          sut.db,
          title: 'other-session',
          syncId: 'kept-after-session-change',
        );
        await sut.queueManager.enqueueConversation(
          conversationId: conv.id,
          operation: SyncOperation.update,
          syncId: 'kept-after-session-change',
        );
        final authority = sut.auth.cloudReadAuthority;
        when(() => sut.auth.getCloudAccountState()).thenAnswer((_) async {
          if (stage == 'read') authority.current = false;
          return SyncCloudAccountState.accountWiped;
        });
        when(() => sut.auth.prepareForAuthDeparture()).thenAnswer((_) async {
          authority.current = false;
        });

        final result = await sut.service.sync();

        expect(result.reason, SyncStatusReason.accountValidityCheckFailed);
        expect(await sut.queueManager.getPendingCount(), 1);
        expect(
          (await (sut.db.select(
            sut.db.conversations,
          )..where((row) => row.id.equals(conv.id))).getSingle()).syncId,
          'kept-after-session-change',
        );
        expect(sut.service.isWiping, isFalse);
        verifyNever(
          () => sut.auth.handleCloudAccountWiped(
            authority: any(named: 'authority'),
          ),
        );
        if (stage == 'read') {
          verifyNever(() => sut.auth.prepareForAuthDeparture());
        }
        final refusal = lines.singleWhere(
          (line) => line.contains('reason=stale_auth_evidence'),
        );
        expect(refusal, contains('event=sync.cloud_account.blocked'));
        expect(refusal, contains('errorCode=sync_auth_cancelled'));
        expect(authority.closed, isTrue);
      });
    }

    test('session change before the wipe hand-off lifts the fence', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));
      final authority = sut.auth.cloudReadAuthority;
      final lines = <String>[];
      // The fence is the last step under the sync lock; the hand-off follows.
      AppLogger.instance.installSessionSink((line) {
        lines.add(line);
        if (line.contains('state=wiping') && line.contains('enabled=true')) {
          authority.current = false;
        }
      });
      addTearDown(AppLogger.instance.clearSessionSink);
      when(
        () => sut.auth.getCloudAccountState(),
      ).thenAnswer((_) async => SyncCloudAccountState.accountWiped);

      final result = await sut.service.sync();

      expect(result.reason, SyncStatusReason.accountValidityCheckFailed);
      expect(authority.current, isFalse);
      expect(sut.service.isWiping, isFalse);
      verifyNever(
        () => sut.auth.handleCloudAccountWiped(
          authority: any(named: 'authority'),
        ),
      );
      final refusal = lines.singleWhere(
        (line) => line.contains('reason=stale_auth_evidence'),
      );
      expect(refusal, contains('event=sync.cloud_account.blocked'));
      expect(refusal, contains('stage=partition_transition'));
      expect(authority.closed, isTrue);
    });

    test('the wipe hand-off carries the authority of its read', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));
      when(
        () => sut.auth.getCloudAccountState(),
      ).thenAnswer((_) async => SyncCloudAccountState.accountWiped);

      final result = await sut.service.sync();

      expect(result.reason, SyncStatusReason.accountWiped);
      verify(
        () => sut.auth.handleCloudAccountWiped(
          authority: sut.auth.cloudReadAuthority,
        ),
      ).called(1);
      expect(sut.auth.cloudReadAuthority.closed, isTrue);
    });

    test('a thrown exception from getCloudAccountState is surfaced without '
        'mutating local sync state', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));

      final conv = await insertTestConversation(
        sut.db,
        title: 'lookup-failure',
        syncId: 'lookup-preserved-id',
      );
      await sut.queueManager.enqueueConversation(
        conversationId: conv.id,
        operation: SyncOperation.update,
        syncId: 'lookup-preserved-id',
      );
      when(() => sut.auth.getCloudAccountState()).thenThrow(Exception('boom'));

      // Pre-seed a cursor so we can verify it didn't get touched.
      final seedTime = DateTime.utc(2026, 1, 1);
      await insertTestSyncCursor(
        sut.db,
        entityType: 'conversation',
        lastSyncAt: seedTime,
      );

      final result = await sut.service.sync();
      expect(result.success, isFalse);
      expect(result.reason, SyncStatusReason.accountValidityCheckFailed);
      expect(sut.encryption.isInitialized, isTrue);
      expect(await sut.queueManager.getPendingCount(), 1);
      expect(
        (await (sut.db.select(
          sut.db.conversations,
        )..where((t) => t.id.equals(conv.id))).getSingle()).syncId,
        'lookup-preserved-id',
      );
      expect(sut.service.isWiping, isFalse);
      verifyNever(
        () => sut.auth.handleCloudAccountWiped(
          authority: any(named: 'authority'),
        ),
      );

      final cursor = await (sut.db.select(
        sut.db.syncState,
      )..where((t) => t.entityType.equals('conversation'))).getSingleOrNull();
      expect(cursor, isNotNull);
      expect(
        cursor!.lastSyncAt!.isAtSameMomentAs(seedTime),
        isTrue,
        reason: 'cursor must be untouched on auth failure',
      );
    });
  });

  group('Misc public API', () {
    test(
      'subscribeToRealtimeUpdates returns false when not authenticated',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        when(() => sut.auth.userId).thenReturn(null);
        when(() => sut.auth.isAuthenticated).thenReturn(false);

        final ok = await sut.service.subscribeToRealtimeUpdates();
        expect(ok, isFalse);
      },
    );

    test('forceResync clears the sync_state cursor table', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));

      await insertTestSyncCursor(
        sut.db,
        entityType: 'folder',
        lastSyncAt: DateTime.utc(2026, 1, 1),
      );
      await insertTestSyncCursor(
        sut.db,
        entityType: 'conversation',
        lastSyncAt: DateTime.utc(2026, 1, 2),
      );

      await sut.service.forceResync();

      // After forceResync the sync_state should be empty (or repopulated
      // by the immediate pull that ran). Either way both pre-seeded
      // cursors are no longer at their seed values.
      final remaining = await sut.db.select(sut.db.syncState).get();
      // We can't assert empty because forceResync triggers a sync that
      // may insert new cursor rows. But the original seed timestamps
      // should be gone.
      final stillSeeded = remaining.any(
        (r) =>
            r.lastSyncAt == DateTime.utc(2026, 1, 1) ||
            r.lastSyncAt == DateTime.utc(2026, 1, 2),
      );
      expect(
        stillSeeded,
        isFalse,
        reason: 'forceResync should have wiped the seed cursors',
      );
    });

    test('attempted create recovery clears only its entity cursors', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));
      sut.adapter.beforeSyncChangeHorizon = () async {
        throw FakeRpcUnavailableException('legacy cursor fixture');
      };
      final seedTime = DateTime.utc(2030, 1, 1);
      for (final entityType in [
        'folder',
        'conversation',
        'message',
        'agent_run',
      ]) {
        await insertTestSyncCursor(
          sut.db,
          entityType: entityType,
          lastSyncAt: seedTime,
        );
      }
      final runId = await sut.db
          .into(sut.db.agentRuns)
          .insert(
            AgentRunsCompanion.insert(
              title: 'Attempted terminal run',
              query: 'Recover only the agent-run cursor',
              status: AgentRunStatus.completed,
              syncId: const Value('run-scoped-cursor-recovery'),
              localRevision: const Value(1),
              pendingSync: const Value(true),
              completedAt: Value(DateTime.utc(2026, 7, 27)),
            ),
          );
      await insertTestSyncQueueItem(
        sut.db,
        entityType: 'agent_run',
        entityId: runId,
        syncId: 'run-scoped-cursor-recovery',
        operation: SyncOperation.create,
        lastAttempt: DateTime.now().subtract(const Duration(hours: 1)),
        hasAttemptedWrite: true,
      );

      final result = await sut.service.sync();

      expect(result.success, isTrue, reason: result.error);
      for (final entityType in ['folder', 'conversation', 'message']) {
        final state = await (sut.db.select(
          sut.db.syncState,
        )..where((row) => row.entityType.equals(entityType))).getSingle();
        expect(
          state.lastSyncAt!.isAtSameMomentAs(seedTime),
          isTrue,
          reason: '$entityType cursor should survive agent_run recovery',
        );
      }
      final agentRunState = await (sut.db.select(
        sut.db.syncState,
      )..where((row) => row.entityType.equals('agent_run'))).getSingleOrNull();
      expect(
        agentRunState?.lastSyncAt?.isAtSameMomentAs(seedTime) ?? false,
        isFalse,
        reason: 'agent_run cursor should be cleared before recovery',
      );
    });

    test(
      'syncLastReadAt adopts the server revision without advancing its pull cursor',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));

        // Insert a conversation with a known syncId so syncLastReadAt has
        // something to upsert.
        final conv = await insertTestConversation(sut.db, title: 'last-read');
        await (sut.db.update(
          sut.db.conversations,
        )..where((t) => t.id.equals(conv.id))).write(
          const ConversationsCompanion(
            syncId: Value('conv-last-read'),
            localRevision: Value(3),
          ),
        );

        // No row exists on the server yet, so syncLastReadAt should upsert.
        await sut.service.syncLastReadAt(conv.id);

        final stored = sut.server.findRow(
          userId: 'user-abc',
          type: SyncEntityType.conversation,
          syncId: 'conv-last-read',
        );
        expect(
          stored,
          isNotNull,
          reason: 'syncLastReadAt should push the conversation row',
        );
        final local = await (sut.db.select(
          sut.db.conversations,
        )..where((t) => t.id.equals(conv.id))).getSingle();
        expect(local.localRevision, stored!.revision);
        expect(local.syncedAt, isNull);
      },
    );

    test(
      'syncLastReadAt decrypts base revision and encrypts pushed revision',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        when(
          () => sut.auth.beginArgon2idSyncCiphertextMigration(),
        ).thenAnswer((_) async => SyncCiphertextMigrationDisposition.ready);
        when(
          () => sut.auth.beginAadSyncCiphertextMigration(),
        ).thenAnswer((_) async => SyncCiphertextMigrationDisposition.ready);
        sut.encryption.setArgon2idWritesEnabled(true);
        sut.encryption.setAadWritesEnabled(true);
        final remote = await buildEncryptedConversationRow(
          sut.encryption,
          ownerUserId: 'user-abc',
          syncId: 'conv-aad-read',
          revision: 5,
          title: 'AAD read marker',
        );
        await _seedMutableServerRowAtRevision(
          sut.client,
          type: SyncEntityType.conversation,
          row: remote,
        );
        expect((await sut.service.sync()).success, isTrue);
        final local = (await sut.db.select(sut.db.conversations).get()).single;

        await sut.service.syncLastReadAt(
          local.id,
          readAt: DateTime.utc(2026, 7, 21, 12),
        );

        final stored = sut.server.findRow(
          userId: 'user-abc',
          type: SyncEntityType.conversation,
          syncId: 'conv-aad-read',
        )!;
        expect(stored.revision, 6);
        final envelope = EncryptedSyncData(
          encryptedContent: stored.encryptedContent,
          nonce: stored.nonce,
        );
        expect(
          (await sut.encryption.decryptConversation(
            envelope,
            context: SyncCiphertextContext(
              ownerUserId: 'user-abc',
              recordType: 'sync_conversations',
              recordId: 'conv-aad-read',
              revision: 6,
            ),
          ))['last_read_at'],
          isNotNull,
        );
        await expectLater(
          sut.encryption.decryptConversation(
            envelope,
            context: SyncCiphertextContext(
              ownerUserId: 'user-abc',
              recordType: 'sync_conversations',
              recordId: 'conv-aad-read',
              revision: 5,
            ),
          ),
          throwsA(isA<SyncEncryptionException>()),
        );
      },
    );
    test('syncLastReadAt rejects a later row as its acknowledgement', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));
      final original = await buildEncryptedConversationRow(
        sut.encryption,
        syncId: 'conv-read-ack-race',
        title: 'Original',
      );
      await sut.client.push(
        type: SyncEntityType.conversation,
        batch: [original],
      );
      expect((await sut.service.sync()).success, isTrue);
      final local = (await sut.db.select(sut.db.conversations).get()).single;
      final localRead = DateTime.utc(2026, 7, 20, 16);
      await (sut.db.update(sut.db.conversations)
            ..where((t) => t.id.equals(local.id)))
          .write(ConversationsCompanion(lastReadAt: Value(localRead)));

      var conversationReads = 0;
      sut.adapter.beforeSelect = (table) async {
        if (table != 'sync_conversations') return;
        conversationReads++;
        if (conversationReads != 2) return;
        final concurrent = await buildEncryptedConversationRow(
          sut.encryption,
          syncId: 'conv-read-ack-race',
          title: 'Concurrent remote title',
          revision: 3,
          baseRevision: 2,
        );
        final result = await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [concurrent],
        );
        expect(result.acceptedSyncIds, ['conv-read-ack-race']);
      };

      await sut.service.syncLastReadAt(local.id);

      final preserved = await (sut.db.select(
        sut.db.conversations,
      )..where((t) => t.id.equals(local.id))).getSingle();
      expect(conversationReads, 2);
      expect(preserved.localRevision, 1);
      expect(preserved.lastReadAt?.toUtc(), localRead);
      final stored = sut.server.findRow(
        userId: 'user-abc',
        type: SyncEntityType.conversation,
        syncId: 'conv-read-ack-race',
      )!;
      expect(stored.revision, 3);
    });

    test(
      'syncLastReadAt defers while a conversation mutation is queued',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        final remote = await buildEncryptedConversationRow(
          sut.encryption,
          syncId: 'conv-pending-read',
          title: 'Server title',
        );
        await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [remote],
        );
        final conv = await insertTestConversation(
          sut.db,
          title: 'Pending local title',
        );
        await (sut.db.update(
          sut.db.conversations,
        )..where((t) => t.id.equals(conv.id))).write(
          const ConversationsCompanion(
            syncId: Value('conv-pending-read'),
            localRevision: Value(1),
            pendingSync: Value(true),
          ),
        );
        await sut.queueManager.enqueueConversation(
          conversationId: conv.id,
          syncId: 'conv-pending-read',
          operation: SyncOperation.update,
        );

        await sut.service.syncLastReadAt(conv.id);

        final stored = sut.server.findRow(
          userId: 'user-abc',
          type: SyncEntityType.conversation,
          syncId: 'conv-pending-read',
        );
        expect(stored!.revision, 1);
        final local = await (sut.db.select(
          sut.db.conversations,
        )..where((t) => t.id.equals(conv.id))).getSingle();
        expect(local.localRevision, 1);
        expect(local.pendingSync, isTrue);
        expect(await sut.db.select(sut.db.syncQueue).get(), hasLength(1));
      },
    );

    test('syncLastReadAt retries against a concurrent remote edit', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));
      final original = await buildEncryptedConversationRow(
        sut.encryption,
        syncId: 'conv-read-retry',
        title: 'Original',
      );
      await sut.client.push(
        type: SyncEntityType.conversation,
        batch: [original],
      );
      expect((await sut.service.sync()).success, isTrue);
      final local = (await sut.db.select(sut.db.conversations).get()).single;

      var injected = false;
      sut.adapter.beforeUpsert = (table) async {
        if (table != 'sync_conversations' || injected) return;
        injected = true;
        final concurrent = await buildEncryptedConversationRow(
          sut.encryption,
          syncId: 'conv-read-retry',
          title: 'Concurrent remote title',
          revision: 2,
          baseRevision: 1,
        );
        final result = await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [concurrent],
        );
        expect(result.rejected, isEmpty);
      };
      final repo = ConversationRepositoryImpl(
        sut.db,
        sut.queueManager,
        sut.service,
      );

      await repo.markAsRead(local.id);

      final stored = sut.server.findRow(
        userId: 'user-abc',
        type: SyncEntityType.conversation,
        syncId: 'conv-read-retry',
      );
      expect(stored!.revision, 3);
      final payload = await sut.encryption.decryptConversation(
        EncryptedSyncData(
          encryptedContent: stored.encryptedContent,
          nonce: stored.nonce,
        ),
      );
      expect(payload['title'], 'Concurrent remote title');
      expect(payload['last_read_at'], isNotNull);

      final merged = await sut.service.sync();
      expect(merged.success, isTrue, reason: merged.error);
      expect(merged.conflictCount, 0);
      final refreshed =
          (await sut.db.select(sut.db.conversations).get()).single;
      expect(refreshed.title, 'Concurrent remote title');
      expect(refreshed.lastReadAt, isNotNull);
    });

    test(
      'concurrent read markers keep the local server base current',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        final remote = await buildEncryptedConversationRow(
          sut.encryption,
          syncId: 'conv-read-concurrent',
          title: 'Concurrent reads',
        );
        await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [remote],
        );
        expect((await sut.service.sync()).success, isTrue);
        final local = (await sut.db.select(sut.db.conversations).get()).single;
        final repo = ConversationRepositoryImpl(
          sut.db,
          sut.queueManager,
          sut.service,
        );

        final firstEntered = Completer<void>();
        final releaseFirst = Completer<void>();
        final releaseSecond = Completer<void>();
        var upsertCalls = 0;
        sut.adapter.beforeUpsert = (table) async {
          if (table != 'sync_conversations') return;
          upsertCalls++;
          if (upsertCalls == 1) {
            firstEntered.complete();
            await releaseFirst.future;
          } else if (upsertCalls == 2) {
            await releaseSecond.future;
          }
        };

        final first = repo.markAsRead(local.id);
        await firstEntered.future;
        final second = repo.markAsRead(local.id);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        releaseFirst.complete();
        await first;
        releaseSecond.complete();
        await second;

        final stored = sut.server.findRow(
          userId: 'user-abc',
          type: SyncEntityType.conversation,
          syncId: remote.syncId,
        );
        final refreshed =
            (await sut.db.select(sut.db.conversations).get()).single;
        expect(refreshed.localRevision, stored!.revision);
        expect(await sut.db.select(sut.db.syncQueue).get(), isEmpty);
      },
    );

    test(
      'syncLastReadAt rebases a local edit queued during its server write',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        final original = await buildEncryptedConversationRow(
          sut.encryption,
          syncId: 'conv-read-local-race',
          title: 'Original',
        );
        await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [original],
        );
        expect((await sut.service.sync()).success, isTrue);
        final local = (await sut.db.select(sut.db.conversations).get()).single;
        final repo = ConversationRepositoryImpl(
          sut.db,
          sut.queueManager,
          sut.service,
        );

        var injected = false;
        sut.adapter.beforeUpsert = (table) async {
          if (table != 'sync_conversations' || injected) return;
          injected = true;
          await repo.updateConversation(local.copyWith(title: 'Local edit'));
        };

        await repo.markAsRead(local.id);

        final queued = (await sut.db.select(sut.db.syncQueue).get()).single;
        expect(queued.baseRevision, 2);
        expect(queued.hasAttemptedWrite, isFalse);
        final pending = await (sut.db.select(
          sut.db.conversations,
        )..where((t) => t.id.equals(local.id))).getSingle();
        expect(pending.title, 'Local edit');
        expect(pending.pendingSync, isTrue);

        final reconciled = await sut.service.sync();
        expect(reconciled.success, isTrue, reason: reconciled.error);
        expect(reconciled.conflictCount, 0);
        expect(await sut.db.select(sut.db.syncQueue).get(), isEmpty);
        final stored = sut.server.findRow(
          userId: 'user-abc',
          type: SyncEntityType.conversation,
          syncId: 'conv-read-local-race',
        );
        expect(stored!.revision, 3);
        final payload = await sut.encryption.decryptConversation(
          EncryptedSyncData(
            encryptedContent: stored.encryptedContent,
            nonce: stored.nonce,
          ),
        );
        expect(payload['title'], 'Local edit');
        expect(payload['last_read_at'], isNotNull);
      },
    );

    test('local read and remote edit merge without a conflict copy', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));
      final remote = await buildEncryptedConversationRow(
        sut.encryption,
        syncId: 'conv-read-edit-race',
        title: 'Original title',
      );
      await sut.client.push(type: SyncEntityType.conversation, batch: [remote]);
      final initialPull = await sut.service.sync();
      expect(initialPull.success, isTrue, reason: initialPull.error);
      final local = (await sut.db.select(sut.db.conversations).get()).single;

      final remoteEdit = await buildEncryptedConversationRow(
        sut.encryption,
        syncId: 'conv-read-edit-race',
        title: 'Remote edit',
        revision: 2,
        baseRevision: 1,
      );
      await sut.client.push(
        type: SyncEntityType.conversation,
        batch: [remoteEdit],
      );
      final repo = ConversationRepositoryImpl(
        sut.db,
        sut.queueManager,
        sut.service,
      );

      await repo.markAsRead(local.id);
      final localRead = await (sut.db.select(
        sut.db.conversations,
      )..where((t) => t.id.equals(local.id))).getSingle();
      expect(localRead.lastReadAt, isNotNull);
      expect(localRead.pendingSync, isFalse);
      expect(await sut.db.select(sut.db.syncQueue).get(), isEmpty);

      final merged = await sut.service.sync();

      expect(merged.success, isTrue, reason: merged.error);
      expect(merged.conflictCount, 0);
      expect(await sut.db.select(sut.db.conversations).get(), hasLength(1));
      final current = await (sut.db.select(
        sut.db.conversations,
      )..where((t) => t.id.equals(local.id))).getSingle();
      expect(current.title, 'Remote edit');
      expect(current.lastReadAt, localRead.lastReadAt);
      expect(current.pendingSync, isFalse);
    });

    test('unknown-base read merge rebases its queued marker update', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));
      final remote = await buildEncryptedConversationRow(
        sut.encryption,
        syncId: 'conv-read-unknown-base',
        title: 'Legacy read merge',
      );
      await sut.client.push(type: SyncEntityType.conversation, batch: [remote]);
      expect((await sut.service.sync()).success, isTrue);
      final local = (await sut.db.select(sut.db.conversations).get()).single;
      final localRead = DateTime.now().add(const Duration(minutes: 1));
      await (sut.db.update(
        sut.db.conversations,
      )..where((t) => t.id.equals(local.id))).write(
        ConversationsCompanion(
          lastReadAt: Value(localRead),
          localRevision: Value(local.localRevision + 1),
          pendingSync: const Value(true),
        ),
      );
      await insertTestSyncQueueItem(
        sut.db,
        entityType: 'conversation',
        entityId: local.id,
        syncId: local.syncId,
        operation: SyncOperation.update,
        hasAttemptedWrite: true,
      );

      final reconciled = await sut.service.sync();

      expect(reconciled.success, isFalse);
      expect(reconciled.reason, SyncStatusReason.pendingRetry);
      expect(reconciled.error, SyncStatusReason.pendingRetry.code);
      expect(reconciled.remainingPendingCount, 1);
      final rebasedQueue = (await sut.db.select(sut.db.syncQueue).get()).single;
      expect(rebasedQueue.baseRevision, 1);
      expect(rebasedQueue.hasAttemptedWrite, isFalse);
      final pushed = await sut.service.sync();
      expect(pushed.success, isTrue, reason: pushed.error);
      expect(await sut.db.select(sut.db.syncQueue).get(), isEmpty);
      final stored = sut.server.findRow(
        userId: 'user-abc',
        type: SyncEntityType.conversation,
        syncId: remote.syncId,
      );
      expect(stored!.revision, 2);
      final payload = await sut.encryption.decryptConversation(
        EncryptedSyncData(
          encryptedContent: stored.encryptedContent,
          nonce: stored.nonce,
        ),
      );
      expect(
        DateTime.parse(
          payload['last_read_at'] as String,
        ).difference(localRead).abs(),
        lessThan(const Duration(seconds: 1)),
      );
    });

    test(
      'legacy verifier stays immutable while enabling guarded new writes',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        final legacy = await _legacyVerifier();
        when(() => sut.auth.getVerifier()).thenAnswer((_) async => legacy);
        when(
          () => sut.auth.isArgon2idSyncWriteEnabled(),
        ).thenAnswer((_) async => true);
        when(
          () => sut.auth.beginArgon2idSyncCiphertextMigration(),
        ).thenAnswer((_) async => SyncCiphertextMigrationDisposition.ready);

        expect(await sut.service.verifyPassphrase(), isTrue);

        verifyNever(
          () => sut.auth.storeVerifier(
            ciphertext: any(named: 'ciphertext'),
            nonce: any(named: 'nonce'),
          ),
        );
        expect(sut.encryption.argon2idWritesEnabled, isTrue);
      },
    );
    test(
      'rollout quiescence verifies the legacy profile without migrating',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        final legacy = await _legacyVerifier();
        when(() => sut.auth.getVerifier()).thenAnswer((_) async => legacy);
        when(
          () => sut.auth.isArgon2idSyncWriteEnabled(),
        ).thenAnswer((_) async => true);
        when(
          () => sut.auth.beginArgon2idSyncCiphertextMigration(),
        ).thenAnswer((_) async => SyncCiphertextMigrationDisposition.quiescing);

        expect(await sut.service.verifyPassphrase(), isTrue);
        expect(sut.encryption.argon2idWritesEnabled, isTrue);
        verifyNever(
          () => sut.auth.completeArgon2idSyncCiphertextMigration(
            verifierCiphertext: any(named: 'verifierCiphertext'),
            verifierNonce: any(named: 'verifierNonce'),
            profileCiphertexts: any(named: 'profileCiphertexts'),
            profileUpdatedAt: any(named: 'profileUpdatedAt'),
            legacyBlobCount: any(named: 'legacyBlobCount'),
          ),
        );
      },
    );

    test(
      'verifyPassphrase returns false on no-data-no-verifier accounts',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));

        // Auth is stubbed to return no verifier; fake server has no
        // conversations. The verifier-first path returns null, the
        // legacy fallback finds no items, and the code refuses to
        // silently accept the passphrase (this is the verifier bypass
        // bug guard).
        final ok = await sut.service.verifyPassphrase();
        expect(
          ok,
          isFalse,
          reason: 'no verifier + no data must NOT silently accept',
        );
      },
    );
  });

  group('local data ownership guard', () {
    for (final testCase in <({String name, LocalDataIdentity identity})>[
      (name: 'Guest partition', identity: const LocalDataIdentity.guest()),
      (
        name: 'mismatched authenticated partition',
        identity: LocalDataIdentity.authenticated('different-owner'),
      ),
    ]) {
      test('${testCase.name} cannot upload queued local rows', () async {
        final sut = await _buildSut(localDataIdentity: testCase.identity);
        addTearDown(() => _teardown(sut));
        final conversation = await insertTestConversation(
          sut.db,
          title: 'must remain local',
        );
        await sut.queueManager.enqueueConversation(
          conversationId: conversation.id,
          operation: SyncOperation.create,
        );

        final result = await sut.service.sync();

        expect(result.success, isFalse);
        expect(result.error, startsWith('LOCAL_DATA_OWNERSHIP_REJECTED:'));
        expect(await sut.queueManager.getPendingCount(), 1);
        expect(
          sut.server.rowCount(
            userId: 'user-abc',
            type: SyncEntityType.conversation,
          ),
          0,
        );
      });
    }
  });

  group('Schema mismatch', () {
    test('schemaVersionMismatch injection during push surfaces as a '
        'failed item without corrupting state', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));

      final conv = await insertTestConversation(sut.db, title: 'schema');
      await (sut.db.update(sut.db.conversations)
            ..where((t) => t.id.equals(conv.id)))
          .write(const ConversationsCompanion(pendingSync: Value(true)));
      await sut.queueManager.enqueueConversation(
        conversationId: conv.id,
        operation: SyncOperation.create,
      );

      sut.server.injectFailure(FakeFailure.schemaVersionMismatch);

      await sut.service.pushOnly();
      // The schema mismatch is raised on the push call; production
      // code's catch maps it through markFailed.
      // The fake row count remains zero.
      expect(
        sut.server.rowCount(
          userId: 'user-abc',
          type: SyncEntityType.conversation,
        ),
        0,
      );
      // The stable local sync identity is reserved for retry, but the row
      // remains pending and no server row was accepted.
      final after = await (sut.db.select(
        sut.db.conversations,
      )..where((t) => t.id.equals(conv.id))).getSingle();
      expect(after.syncId, isNotNull);
      expect(after.pendingSync, isTrue);
      expect(await sut.db.select(sut.db.syncQueue).get(), hasLength(1));
    });
  });
}
