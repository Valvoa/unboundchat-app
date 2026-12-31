// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../../helpers/controlled_deadline_clock.dart';

import 'package:drift/drift.dart' show Value;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/chat/data/providers/web_search_settings_provider.dart';
import 'package:unboundchat/features/models/data/providers/model_settings_provider.dart';
import 'package:unboundchat/features/models/domain/model_settings.dart';
import 'package:unboundchat/features/settings/data/repositories/system_prompt_repository.dart';
import 'package:unboundchat/services/helpers/helper_model_notifier.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/retention/chat_retention_provider.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/sync/api_key_sync_service.dart';
import 'package:unboundchat/services/sync/attachment_sync_service.dart';
import 'package:unboundchat/services/sync/bounded_postgrest.dart';
import 'package:unboundchat/services/sync/remote_blob_store.dart';
import 'package:unboundchat/services/sync/settings_sync_service.dart';
import 'package:unboundchat/services/sync/supabase_storage_blob_store.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../../helpers/fake_supabase_adapter.dart';
import '../../helpers/fake_sync_server.dart';
import '../../helpers/mock_services.dart';
import '../../helpers/sync_fixtures.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_database.dart';

const _userId = 'bounded-attachment-settings-user';
const _timeouts = SyncTimeouts(
  read: Duration(milliseconds: 5),
  write: Duration(milliseconds: 5),
);

class _TestPathProvider extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _TestPathProvider(this.root);

  final String root;

  String _directory(String name) {
    final directory = Directory(path.join(root, name));
    directory.createSync(recursive: true);
    return directory.path;
  }

  @override
  Future<String?> getApplicationSupportPath() async => _directory('support');

  @override
  Future<String?> getApplicationDocumentsPath() async => _directory('docs');

  @override
  Future<String?> getApplicationCachePath() async => _directory('cache');

  @override
  Future<String?> getTemporaryPath() async => _directory('tmp');

  @override
  Future<String?> getDownloadsPath() async => _directory('downloads');

  @override
  Future<String?> getLibraryPath() async => _directory('library');

  @override
  Future<String?> getExternalStoragePath() async => _directory('external');

  @override
  Future<List<String>?> getExternalCachePaths() async => [
    _directory('external-cache'),
  ];

  @override
  Future<List<String>?> getExternalStoragePaths({
    StorageDirectory? type,
  }) async => [_directory('external-storage')];
}

class _DeleteCountingBlobStore
    implements RemoteBlobStore, GenerationRemoteBlobStore {
  _DeleteCountingBlobStore(this.delegate);

  final RemoteBlobStore delegate;
  int deleteCalls = 0;

  GenerationRemoteBlobStore get generationDelegate =>
      delegate as GenerationRemoteBlobStore;

  @override
  Future<String> putGenerationObject(
    String key,
    Uint8List bytes, {
    required int resetGeneration,
    String contentType = 'application/octet-stream',
  }) => generationDelegate.putGenerationObject(
    key,
    bytes,
    resetGeneration: resetGeneration,
    contentType: contentType,
  );

  @override
  Future<RemoteBlobCleanupReceipt> forgetWorkspaceHistory(String syncId) =>
      generationDelegate.forgetWorkspaceHistory(syncId);

  @override
  Future<int> getCleanupPendingCount() =>
      generationDelegate.getCleanupPendingCount();

  @override
  Future<bool> ensureAvailable() => delegate.ensureAvailable();

  @override
  Future<Uint8List> getObject(String key, {int? expectedSize}) {
    return delegate.getObject(key, expectedSize: expectedSize);
  }

  @override
  Future<List<String>> listObjectKeys({required String prefix}) {
    return delegate.listObjectKeys(prefix: prefix);
  }

  @override
  Future<void> putObject(
    String key,
    Uint8List bytes, {
    String contentType = 'application/octet-stream',
  }) {
    return delegate.putObject(key, bytes, contentType: contentType);
  }

  @override
  Future<void> deleteObjects(List<String> keys) {
    deleteCalls++;
    return delegate.deleteObjects(keys);
  }
}

class _MockSettingsSyncService extends Mock implements SettingsSyncService {}

class _MockApiKeySyncService extends Mock implements ApiKeySyncService {}

({MockSyncAuthService auth, SyncIdentityGuard guard}) _authFixtures() {
  final auth = MockSyncAuthService();
  when(() => auth.userId).thenReturn(_userId);
  when(() => auth.isAuthenticated).thenReturn(true);
  when(() => auth.ensureCurrentResetGeneration()).thenAnswer((_) async => true);
  when(() => auth.getStoredResetGeneration()).thenAnswer((_) async => 0);
  return (
    auth: auth,
    guard: SyncIdentityGuard(
      identity: LocalDataIdentity.authenticated(_userId),
      currentSupabaseUserId: () => _userId,
    ),
  );
}

class _RemoteAttachmentFixture {
  const _RemoteAttachmentFixture({
    required this.db,
    required this.server,
    required this.client,
    required this.adapter,
    required this.blobStore,
    required this.service,
    required this.tempRoot,
  });

  final AppDatabase db;
  final FakeSyncServer server;
  final FakeSyncServerClient client;
  final FakeSupabaseAdapter adapter;
  final _DeleteCountingBlobStore blobStore;
  final AttachmentSyncService service;
  final Directory tempRoot;

  Future<void> dispose() async {
    await db.close();
    if (tempRoot.existsSync()) tempRoot.deleteSync(recursive: true);
  }
}

Future<_RemoteAttachmentFixture> _buildRemoteAttachmentFixture({
  required bool parentDeleted,
}) async {
  final tempRoot = Directory.systemTemp.createTempSync(
    'bounded_remote_attachment_',
  );
  PathProviderPlatform.instance = _TestPathProvider(tempRoot.path);
  AppDirectories.clearCache();
  final db = createTestDatabase();
  final encryption = await initTestEncryption();
  final server = FakeSyncServer.entitled();
  final client = server.newClient(userId: _userId);
  final adapter = FakeSupabaseAdapter(
    client,
    userEmail: 'bounded@test.invalid',
  );
  final authFixtures = _authFixtures();
  final blobStore = _DeleteCountingBlobStore(
    adapter.createPresignedS3BlobStore(),
  );
  final legacyBlobStore = SupabaseStorageBlobStore(adapter);
  final service = AttachmentSyncService(
    db: db,
    encryption: encryption,
    auth: authFixtures.auth,
    supabase: adapter,
    blobStore: blobStore,
    legacyBlobStore: legacyBlobStore,
    ownershipGuard: authFixtures.guard,
    timeouts: _timeouts,
  );

  const conversationSyncId = 'remote-orphan-conversation';
  const messageSyncId = 'remote-orphan-message';
  const attachmentSyncId = 'remote-orphan-attachment';
  await client.push(
    type: SyncEntityType.conversation,
    batch: [buildEncryptedRow(syncId: conversationSyncId)],
  );
  await client.push(
    type: SyncEntityType.message,
    batch: [
      buildEncryptedRow(
        syncId: messageSyncId,
        parentSyncId: conversationSyncId,
      ),
    ],
  );
  final encryptedMetadata = await encryption.encryptAttachmentMetadata(
    fileName: 'remote.bin',
    type: AttachmentType.document.name,
    fileSize: 16,
    mimeType: 'application/octet-stream',
  );
  const storagePath = '$_userId/$attachmentSyncId/file.bin';
  await client.uploadAttachment(
    storagePath,
    Uint8List.fromList(List.filled(16, 1)),
  );
  await adapter.from('sync_attachments').upsert({
    'user_id': _userId,
    'message_sync_id': messageSyncId,
    'sync_id': attachmentSyncId,
    'encrypted_metadata': encryptedMetadata.encryptedContent,
    'nonce': encryptedMetadata.nonce,
    'storage_path': storagePath,
    'file_size': 16,
    'is_deleted': false,
    'revision': 1,
  });
  if (parentDeleted) {
    server.forceLegacyTombstoneWithoutCascade(
      userId: _userId,
      type: SyncEntityType.message,
      syncId: messageSyncId,
    );
  }

  return _RemoteAttachmentFixture(
    db: db,
    server: server,
    client: client,
    adapter: adapter,
    blobStore: blobStore,
    service: service,
    tempRoot: tempRoot,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late List<String> logLines;

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    FlutterSecureStorage.setMockInitialValues({});
    logLines = [];
    AppLogger.instance.installSessionSink(logLines.add);
  });

  tearDown(() {
    AppLogger.instance.clearSessionSink();
    AppDirectories.clearCache();
  });

  test(
    'timed-out attachment metadata upsert never deletes its blob and reports failure',
    () async {
      final tempRoot = Directory.systemTemp.createTempSync(
        'bounded_attachment_sync_',
      );
      addTearDown(() {
        if (tempRoot.existsSync()) tempRoot.deleteSync(recursive: true);
      });
      PathProviderPlatform.instance = _TestPathProvider(tempRoot.path);
      AppDirectories.clearCache();

      final db = createTestDatabase();
      addTearDown(db.close);
      final encryption = await initTestEncryption();
      final server = FakeSyncServer.entitled();
      final client = server.newClient(userId: _userId);
      final adapter = FakeSupabaseAdapter(
        client,
        userEmail: 'bounded@test.invalid',
      );
      final authFixtures = _authFixtures();
      final blobStore = _DeleteCountingBlobStore(
        adapter.createPresignedS3BlobStore(),
      );
      final legacyBlobStore = SupabaseStorageBlobStore(adapter);
      final service = AttachmentSyncService(
        db: db,
        encryption: encryption,
        auth: authFixtures.auth,
        supabase: adapter,
        blobStore: blobStore,
        legacyBlobStore: legacyBlobStore,
        ownershipGuard: authFixtures.guard,
        timeouts: _timeouts,
      );

      const conversationSyncId = 'bounded-conversation';
      const messageSyncId = 'bounded-message';
      final conversation = await insertTestConversation(
        db,
        syncId: conversationSyncId,
      );
      final message = await insertTestMessage(
        db,
        conversationId: conversation.id,
        syncId: messageSyncId,
      );
      await client.push(
        type: SyncEntityType.conversation,
        batch: [buildEncryptedRow(syncId: conversationSyncId)],
      );
      await client.push(
        type: SyncEntityType.message,
        batch: [
          buildEncryptedRow(
            syncId: messageSyncId,
            parentSyncId: conversationSyncId,
          ),
        ],
      );

      final file = File(path.join(tempRoot.path, 'pending.bin'));
      await file.writeAsBytes(List<int>.generate(32, (index) => index));
      await db
          .into(db.attachments)
          .insert(
            AttachmentsCompanion.insert(
              messageId: message.id,
              filePath: file.path,
              fileName: 'pending.bin',
              type: AttachmentType.document,
              fileSize: 32,
              mimeType: const Value('application/octet-stream'),
            ),
          );

      final neverReturns = Completer<void>();
      final metadataCommitted = Completer<void>();
      adapter.afterUpsert = (table) {
        if (table == 'sync_attachments') {
          metadataCommitted.complete();
          return neverReturns.future;
        }
      };

      final clock = ControlledDeadlineClock();
      final syncing = clock.run(service.syncAttachments);
      await metadataCommitted.future.timeout(const Duration(seconds: 60));
      clock.elapse(_timeouts.write);
      final result = await syncing.timeout(const Duration(seconds: 60));

      expect(result.success, isFalse);
      expect(result.failedCount, 1);
      expect(blobStore.deleteCalls, 0);
      expect(
        server.rowCount(userId: _userId, type: SyncEntityType.attachment),
        1,
        reason: 'the fake stalls after the metadata commit',
      );
      final timeoutLines = logLines
          .where(
            (line) =>
                line.contains(LogEvents.syncPushTimedOut.id) &&
                line.contains('operation=metadata_upsert'),
          )
          .toList();
      expect(timeoutLines, hasLength(1));
      expect(timeoutLines.single, contains('.timed_out'));
      expect(timeoutLines.single, isNot(contains('.failed')));
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test(
    'timed-out orphan tombstone CAS skips blob cleanup',
    () async {
      final fixture = await _buildRemoteAttachmentFixture(parentDeleted: true);
      addTearDown(fixture.dispose);
      final neverReturns = Completer<void>();
      fixture.adapter.beforeUpdate = (table) {
        if (table == 'sync_attachments') return neverReturns.future;
      };

      await fixture.service
          .syncAttachments(allowUploads: false)
          .timeout(const Duration(seconds: 2));

      final attachment = fixture.server.findRow(
        userId: _userId,
        type: SyncEntityType.attachment,
        syncId: 'remote-orphan-attachment',
      );
      expect(attachment, isNotNull);
      expect(attachment!.isDeleted, isFalse);
      expect(fixture.blobStore.deleteCalls, 0);
      expect(
        await fixture.client.listAttachments(
          '$_userId/remote-orphan-attachment/',
        ),
        isNotEmpty,
      );
      final timeoutLines = logLines
          .where(
            (line) =>
                line.contains(LogEvents.syncPushTimedOut.id) &&
                line.contains('operation=orphan_tombstone_cas'),
          )
          .toList();
      expect(timeoutLines, hasLength(1));
      expect(timeoutLines.single, contains('.timed_out'));
      expect(timeoutLines.single, isNot(contains('.failed')));
      expect(
        logLines.any(
          (line) =>
              line.contains(LogEvents.syncPushTimedOut.id) &&
              line.contains('entity=attachment_tombstone'),
        ),
        isTrue,
      );
    },
    timeout: const Timeout(Duration(seconds: 3)),
  );

  test(
    'timed-out cloud parent lookup stays active and avoids tombstoning',
    () async {
      final fixture = await _buildRemoteAttachmentFixture(parentDeleted: false);
      addTearDown(fixture.dispose);
      var attachmentUpdateCalls = 0;
      fixture.adapter.beforeUpdate = (table) {
        if (table == 'sync_attachments') attachmentUpdateCalls++;
      };
      final neverReturns = Completer<void>();
      fixture.adapter.beforeSelect = (table) {
        if (table == 'sync_messages') return neverReturns.future;
      };

      await fixture.service
          .syncAttachments(allowUploads: false)
          .timeout(const Duration(seconds: 2));

      final attachment = fixture.server.findRow(
        userId: _userId,
        type: SyncEntityType.attachment,
        syncId: 'remote-orphan-attachment',
      );
      expect(attachment, isNotNull);
      expect(attachment!.isDeleted, isFalse);
      expect(attachmentUpdateCalls, 0);
      expect(fixture.blobStore.deleteCalls, 0);
      final timeoutLines = logLines
          .where(
            (line) =>
                line.contains(LogEvents.syncPullTimedOut.id) &&
                line.contains('operation=parent_message_active_check'),
          )
          .toList();
      expect(timeoutLines, hasLength(1));
      expect(timeoutLines.single, contains('.timed_out'));
      expect(timeoutLines.single, isNot(contains('.failed')));
    },
    timeout: const Timeout(Duration(seconds: 3)),
  );

  test(
    'timed-out settings pull neither pushes nor changes timestamp or hash',
    () async {
      final encryption = await initTestEncryption();
      final server = FakeSyncServer.entitled();
      final client = server.newClient(userId: _userId);
      await client.writeProfile({'id': _userId});
      final adapter = FakeSupabaseAdapter(
        client,
        userEmail: 'bounded@test.invalid',
      );
      final authFixtures = _authFixtures();
      final actualSync = SettingsSyncService(
        encryption: encryption,
        auth: authFixtures.auth,
        supabase: adapter,
        ownershipGuard: authFixtures.guard,
        timeouts: _timeouts,
      );
      final mockSync = _MockSettingsSyncService();
      final mockApi = _MockApiKeySyncService();
      when(
        () => mockApi.pushApiKeysWithResult(),
      ).thenAnswer((_) async => ApiKeyPushResult.unchanged);
      when(
        () => mockSync.pullModelSettings(),
      ).thenAnswer((_) => actualSync.pullModelSettings());
      when(
        () => mockSync.pushModelSettings(any()),
      ).thenAnswer((_) async => true);
      SettingsPullUnknownException syntheticUnknown(String settingsType) {
        return SettingsPullUnknownException(
          settingsType,
          BoundedRemoteTimeout(
            eventId: 'test.synthetic_pull.timed_out',
            budget: _timeouts.read,
            cause: TimeoutException('synthetic later-type timeout'),
          ),
        );
      }

      when(
        () => mockSync.pullWebSearchSettings(),
      ).thenThrow(syntheticUnknown('web_search_settings'));
      when(
        () => mockSync.pullHelperModelSettings(),
      ).thenThrow(syntheticUnknown('title_gen_settings'));
      when(
        () => mockSync.pullSystemPrompts(),
      ).thenThrow(syntheticUnknown('system_prompts'));
      when(
        () => mockSync.pullChatRetentionSettings(),
      ).thenThrow(syntheticUnknown('chat_retention_settings'));
      when(
        () => mockSync.pushWebSearchSettings(any()),
      ).thenAnswer((_) async => true);
      when(
        () => mockSync.pushHelperModelSettings(any()),
      ).thenAnswer((_) async => true);
      when(
        () => mockSync.pushSystemPrompts(any()),
      ).thenAnswer((_) async => true);
      when(
        () => mockSync.pushChatRetentionSettings(any()),
      ).thenAnswer((_) async => true);

      final db = createTestDatabase();
      addTearDown(db.close);
      final container = ProviderContainer(
        overrides: [
          settingsSyncServiceProvider.overrideWithValue(mockSync),
          apiKeySyncServiceProvider.overrideWithValue(mockApi),
          systemPromptRepositoryProvider.overrideWithValue(
            SystemPromptRepository(db),
          ),
          syncAccessProvider.overrideWithValue(true),
          syncIdentityGuardProvider.overrideWithValue(authFixtures.guard),
        ],
      );
      addTearDown(container.dispose);
      final modelNotifier = container.read(modelSettingsProvider.notifier);
      await modelNotifier.waitForResolution();
      await modelNotifier.updateSettings(
        'openai:test-model',
        ModelSettings.defaultsForModel('test-model'),
      );
      final timestampBefore = await modelNotifier.getLastSyncedAt();
      final preferences = await LocalDataPreferences.getInstance(
        authFixtures.guard.identity,
      );
      const hashKey = 'settings_last_pushed_hash_model_settings';
      await preferences.setString(hashKey, 'sentinel-hash-before-timeout');
      final hashBefore = preferences.getString(hashKey);

      final neverReturns = Completer<void>();
      adapter.beforeSelect = (table) {
        if (table == 'user_sync_profiles') return neverReturns.future;
      };

      final result = await container
          .read(settingsSyncOrchestratorProvider)
          .syncAllSettings()
          .timeout(const Duration(seconds: 2));

      expect(result.success, isFalse);
      expect(result.settingsPushed, 0);
      expect(result.settingsPulled, 0);
      expect(
        logLines.any(
          (line) =>
              line.contains(LogEvents.syncCycleDegraded.id) &&
              line.contains('pushedCount=0') &&
              line.contains(AppErrorCode.settingsModelPullOutcomeUnknown),
        ),
        isTrue,
      );
      verifyNever(() => mockSync.pushModelSettings(any()));
      verifyNever(() => mockSync.pushWebSearchSettings(any()));
      verifyNever(() => mockSync.pushHelperModelSettings(any()));
      verifyNever(() => mockSync.pushSystemPrompts(any()));
      verifyNever(() => mockSync.pushChatRetentionSettings(any()));
      expect(await modelNotifier.getLastSyncedAt(), timestampBefore);
      expect(preferences.getString(hashKey), hashBefore);
      final timeoutLines = logLines
          .where(
            (line) =>
                line.contains(LogEvents.syncPullTimedOut.id) &&
                line.contains('settingsType=model_settings'),
          )
          .toList();
      expect(timeoutLines, hasLength(1));
      expect(timeoutLines.single, contains('.timed_out'));
      expect(timeoutLines.single, isNot(contains('.failed')));
    },
    timeout: const Timeout(Duration(seconds: 3)),
  );

  test(
    AppErrorCode.settingsModelPullOutcomeUnknown,
    () async {
      final encryption = await initTestEncryption();
      final server = FakeSyncServer.entitled();
      final client = server.newClient(userId: _userId);
      await client.writeProfile({'id': _userId});
      final adapter = FakeSupabaseAdapter(
        client,
        userEmail: 'bounded@test.invalid',
      );
      final authFixtures = _authFixtures();
      final actualSync = SettingsSyncService(
        encryption: encryption,
        auth: authFixtures.auth,
        supabase: adapter,
        ownershipGuard: authFixtures.guard,
        timeouts: _timeouts,
      );
      final mockSync = _MockSettingsSyncService();
      final mockApi = _MockApiKeySyncService();
      when(
        () => mockApi.pushApiKeysWithResult(),
      ).thenAnswer((_) async => ApiKeyPushResult.unchanged);

      SettingsPullUnknownException? modelTimeout;
      when(() => mockSync.pullModelSettings()).thenAnswer((_) async {
        try {
          return await actualSync.pullModelSettings();
        } on SettingsPullUnknownException catch (error) {
          if (error.errorCode == AppErrorCode.settingsModelPullOutcomeUnknown &&
              error.cause is BoundedRemoteTimeout) {
            modelTimeout = error;
          }
          rethrow;
        }
      });
      when(
        () => mockSync.pullWebSearchSettings(),
      ).thenAnswer((_) async => null);
      when(
        () => mockSync.pullHelperModelSettings(),
      ).thenAnswer((_) async => null);
      when(
        () => mockSync.pullSystemPromptsSnapshot(),
      ).thenAnswer((_) async => null);
      when(
        () => mockSync.pullChatRetentionSettings(),
      ).thenAnswer((_) async => null);

      final db = createTestDatabase();
      addTearDown(db.close);
      final prompts = SystemPromptRepository(db);
      final container = ProviderContainer(
        overrides: [
          settingsSyncServiceProvider.overrideWithValue(mockSync),
          apiKeySyncServiceProvider.overrideWithValue(mockApi),
          systemPromptRepositoryProvider.overrideWithValue(prompts),
          syncAccessProvider.overrideWithValue(true),
          syncIdentityGuardProvider.overrideWithValue(authFixtures.guard),
        ],
      );
      addTearDown(container.dispose);

      await container.read(modelSettingsProvider.notifier).waitForResolution();
      final webSearch = container.read(webSearchSettingsProvider.notifier);
      await webSearch.resetToDefaults();
      final helperModels = container.read(helperModelSettingsProvider.notifier);
      await helperModels.waitForLoad();
      final retention = container.read(chatRetentionSettingsProvider.notifier);
      await retention.waitForLoad();

      final unchangedSettings = {
        'web_search_settings': webSearch.exportToJson(),
        'title_gen_settings': helperModels.toJson(),
        'system_prompts': await prompts.exportPromptsDocument(),
        'chat_retention_settings': retention.toJson(),
      };
      final preferences = await LocalDataPreferences.getInstance(
        authFixtures.guard.identity,
      );
      for (final entry in unchangedSettings.entries) {
        await preferences.setString(
          'settings_last_pushed_hash_${entry.key}',
          SettingsSyncOrchestrator.computeContentHash(entry.value),
        );
      }

      final neverReturns = Completer<void>();
      adapter.beforeSelect = (table) {
        if (table == 'user_sync_profiles') return neverReturns.future;
      };

      final result = await container
          .read(settingsSyncOrchestratorProvider)
          .syncAllSettings()
          .timeout(const Duration(seconds: 2));
      expect(result.success, isFalse);
      expect(
        modelTimeout != null && result.error == modelTimeout.toString(),
        isTrue,
      );
      final failedCycles = logLines.where(
        (line) =>
            line.contains(LogEvents.syncCycleDegraded.id) ||
            line.contains(LogEvents.syncCycleFailed.id) ||
            line.contains(LogEvents.syncCycleTimedOut.id),
      );
      expect(
        failedCycles
            .where(
              (line) =>
                  line.contains(LogEvents.syncCycleDegraded.id) &&
                  line.contains('pushedCount=0') &&
                  line.contains(AppErrorCode.settingsModelPullOutcomeUnknown),
            )
            .length,
        1,
      );
      expect(
        failedCycles.every(
          (line) => line.contains(AppErrorCode.settingsModelPullOutcomeUnknown),
        ),
        isTrue,
      );
      expect(result.settingsPushed == 0 && result.settingsPulled == 0, isTrue);
      expect(result.apiKeyResult == ApiKeyPushResult.unchanged, isTrue);
      expect(verify(mockSync.pullWebSearchSettings).callCount, 1);
      expect(verify(mockSync.pullHelperModelSettings).callCount, 1);
      expect(verify(mockSync.pullSystemPromptsSnapshot).callCount, 1);
      expect(verify(mockSync.pullChatRetentionSettings).callCount, 1);
    },
    timeout: const Timeout(Duration(seconds: 3)),
  );

  test(
    'timed-out version increment RPC performs no manual fallback write',
    () async {
      final encryption = await initTestEncryption();
      final server = FakeSyncServer.entitled();
      final client = server.newClient(userId: _userId);
      await client.writeProfile({'id': _userId});
      final adapter = FakeSupabaseAdapter(
        client,
        userEmail: 'bounded@test.invalid',
      );
      final authFixtures = _authFixtures();
      final service = SettingsSyncService(
        encryption: encryption,
        auth: authFixtures.auth,
        supabase: adapter,
        ownershipGuard: authFixtures.guard,
        timeouts: _timeouts,
      );
      var manualWriteCalls = 0;
      adapter.beforeUpdate = (table) {
        if (table == 'user_sync_profiles') manualWriteCalls++;
      };
      final neverReturns = Completer<void>();
      adapter.afterRpc = (functionName) {
        if (functionName == 'increment_sync_version') {
          return neverReturns.future;
        }
      };

      await service.incrementSyncVersionForSettings().timeout(
        const Duration(seconds: 2),
      );

      expect(server.syncVersion(_userId), 1);
      expect(manualWriteCalls, 0);
      final timeoutLines = logLines
          .where(
            (line) =>
                line.contains(LogEvents.syncPushTimedOut.id) &&
                line.contains('operation=version_increment_rpc'),
          )
          .toList();
      expect(timeoutLines, hasLength(1));
      expect(timeoutLines.single, contains('.timed_out'));
      expect(timeoutLines.single, isNot(contains('.failed')));
    },
    timeout: const Timeout(Duration(seconds: 3)),
  );

  test(
    'timed-out debounced push remains pending for the next queued drain',
    () async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        'chat_retention_policy',
        jsonEncode({
          'version': 1,
          'enabled': true,
          'periodIndex': 2,
          'excludeBookmarked': false,
        }),
      );
      final encryption = await initTestEncryption();
      final server = FakeSyncServer.entitled();
      final client = server.newClient(userId: _userId);
      await client.writeProfile({'id': _userId});
      final adapter = FakeSupabaseAdapter(
        client,
        userEmail: 'bounded@test.invalid',
      );
      final authFixtures = _authFixtures();
      final service = SettingsSyncService(
        encryption: encryption,
        auth: authFixtures.auth,
        supabase: adapter,
        ownershipGuard: authFixtures.guard,
        timeouts: _timeouts,
      );
      late DebouncedSettingsPushService builtDebouncer;
      final debouncerProvider = Provider<DebouncedSettingsPushService>((ref) {
        builtDebouncer = DebouncedSettingsPushService(
          syncService: service,
          ref: ref,
        );
        return builtDebouncer;
      });
      final consentStorage = MockSecureStorageService();
      when(
        () => consentStorage.read('sync_enabled'),
      ).thenAnswer((_) async => 'true');
      final container = ProviderContainer(
        overrides: [
          secureStorageProvider.overrideWithValue(consentStorage),
          settingsSyncServiceProvider.overrideWithValue(service),
          syncAccessProvider.overrideWithValue(true),
          syncIdentityGuardProvider.overrideWithValue(authFixtures.guard),
        ],
      );
      addTearDown(container.dispose);
      final debouncer = container.read(debouncerProvider);
      addTearDown(debouncer.dispose);

      final neverReturns = Completer<void>();
      var stallWrites = true;
      var writes = 0;
      adapter.beforeUpdate = (table) {
        if (table == 'user_sync_profiles') {
          writes++;
          if (stallWrites) return neverReturns.future;
        }
      };
      final requeued = Completer<void>();
      final published = Completer<void>();
      AppLogger.instance.installSessionSink((line) {
        logLines.add(line);
        if (!requeued.isCompleted &&
            line.contains(LogEvents.settingsDebouncedPushTimedOut.id)) {
          requeued.complete();
        }
        if (!published.isCompleted &&
            line.contains(LogEvents.syncVersionObserved.id) &&
            line.contains('debounced_push')) {
          published.complete();
        }
      });

      Future<void> drain(String type, Future<void> settled) async {
        const debounce = Duration(milliseconds: 800);
        final clock = ControlledDeadlineClock();
        await clock.runWithDeadline(debounce, () async {
          final before = writes;
          debouncer.queuePush(type);
          expect(clock.hasPendingTimer, isTrue);
          const tick = Duration(milliseconds: 1);
          clock.elapse(debounce - tick);
          await Future<void>.delayed(Duration.zero);
          expect(writes, before);
          clock.elapse(tick);
          await settled;
        });
      }

      await drain('web_search_settings', requeued.future);
      stallWrites = false;
      final dispatchStartedAt = DateTime.now().toUtc();
      await drain('chat_retention_settings', published.future);

      final profile = (await client.readProfile())!;
      final dispatchSettledAt = DateTime.now().toUtc();
      expect(profile['web_search_settings_revision'], 1);
      expect(profile['chat_retention_settings_revision'], 1);
      final retention = (await service.pullChatRetentionSettings())!;
      expect(
        retention.keys,
        unorderedEquals([
          'enabled',
          'periodIndex',
          'excludeBookmarked',
          'synced_at',
        ]),
      );
      expect(retention['enabled'], true);
      expect(retention['periodIndex'], 2);
      expect(retention['excludeBookmarked'], false);
      expect(retention['synced_at'], isA<String>());
      final syncedAt = DateTime.parse(retention['synced_at'] as String);
      expect(syncedAt.isUtc, isTrue);
      expect(syncedAt.isBefore(dispatchStartedAt), isFalse);
      expect(syncedAt.isAfter(dispatchSettledAt), isFalse);
      final requeueLines = logLines
          .where(
            (line) => line.contains(LogEvents.settingsDebouncedPushTimedOut.id),
          )
          .toList();
      expect(requeueLines, hasLength(1));
      expect(requeueLines.single, contains('requeuedCount=1'));
      expect(requeueLines.single, contains('.timed_out'));
      expect(requeueLines.single, isNot(contains('.failed')));
      expect(
        logLines.any(
          (line) => line.contains(LogEvents.settingsDebouncedPushFailed.id),
        ),
        isFalse,
      );
    },
    timeout: const Timeout(Duration(seconds: 4)),
  );
}
