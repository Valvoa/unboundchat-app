// SPDX-License-Identifier: MIT
// Tests for BackupService orchestration. The encryption layer has its
// own test file (backup_encryption_service_test.dart) — this file covers
// gathering data, framing the archive, restore validation, and cloud
// upload. createBackup() reaches into several platform plugins
// (path_provider, shared_preferences, flutter_secure_storage,
// package_info) so the setUp installs lightweight mocks for each. The
// production Drift database is replaced by an in-memory test DB. Restore
// success paths use a real file-backed Drift fixture so destructive database
// replacement is validated rather than treating arbitrary bytes as SQLite.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:drift/drift.dart'
    show Variable, Value, QueryExecutor, QueryInterceptor, ApplyInterceptor;
import 'package:drift/native.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart' hide test;
import 'package:flutter_test/flutter_test.dart' as test_api show test;
import 'package:mocktail/mocktail.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/config/theme_preference_format.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_encryption.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/services/hermes/hermes_media_vault.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/restore_open_guard.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_prompt.dart';
import 'package:unboundchat/features/hermes/hermes_recovery.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';
import 'package:unboundchat/services/backup/backup_encryption_service.dart';
import 'package:unboundchat/services/backup/backup_file_service.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/backup/backup_blob.dart';
import 'package:unboundchat/services/backup/backup_run_ledger.dart';
import 'package:unboundchat/services/backup/backup_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/sync/crypto_isolate.dart'
    as crypto_isolate;
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/sync/sync_service.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/data/workspace_providers.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';

import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/battery/battery_service.dart';
import 'package:unboundchat/services/sync/sync_health_monitor.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/shared/providers/open_source_news_provider.dart';
import '../../../helpers/mock_cloud_provider.dart';
import '../../../helpers/mock_services.dart' show MockSyncEncryptionService;

import '../e2e/device_key_backup_canary.dart';
import '../../../helpers/native_file_delegate.dart';
import '../../../helpers/test_data_builders.dart';
import '../../../helpers/joined_test_body.dart';
import '../../../helpers/test_database.dart';

part 'backup_sweep_regression_fixtures.dart';
part 'backup_legacy_source_fixtures.dart';
part 'backup_workspace_portability_fixtures.dart';
part 'backup_workspace_disk_full_fixture.dart';
part 'backup_workspace_publication_fixtures.dart';
part 'backup_restore_ownership_fixtures.dart';
part 'backup_install_plaintext_fault_fixtures.dart';
part 'backup_stream_public_fixtures.dart';
part 'backup_restore_recovery_lifecycle_fixtures.dart';

// Frozen 1.5.141 theme reader. Only theme entries changed, so keep this
// independent of the current codec and the unrelated preference key table.
bool _v141IsValid(Object? value) => value == 'light' || value == 'dark';

bool _v141SupportsThemeEntry(MapEntry<String, dynamic> entry) =>
    switch (entry.key) {
      'theme_mode_v3' => entry.value is String && _v141IsValid(entry.value),
      'theme_mode' => entry.value is int,
      'theme_mode_migrated_v2' => entry.value is bool,
      _ => false,
    };

String? _v141ThemeFromBackup(Map<String, dynamic> preferences) {
  final value = preferences['theme_mode_v3'];
  if (value != null) {
    if (!_v141IsValid(value)) throw const FormatException('Invalid theme');
    return value as String;
  }
  if (!preferences.containsKey('theme_mode') ||
      !preferences.containsKey('theme_mode_migrated_v2')) {
    return null;
  }
  final index = preferences['theme_mode'];
  final migrated = preferences['theme_mode_migrated_v2'];
  if (index is! int || migrated is! bool) {
    throw const FormatException('Invalid legacy theme');
  }
  return migrated
      ? (index <= 0 ? 'light' : 'dark')
      : (index == 1 ? 'light' : 'dark');
}

class _FakePathProviderPlatform extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _FakePathProviderPlatform(this.root);

  final String root;

  String _ensure(String name) {
    final d = Directory(p.join(root, name));
    if (!d.existsSync()) d.createSync(recursive: true);
    return d.path;
  }

  @override
  Future<String?> getTemporaryPath() async => _ensure('tmp');

  @override
  Future<String?> getApplicationSupportPath() async => _ensure('support');

  @override
  Future<String?> getApplicationDocumentsPath() async => _ensure('docs');

  @override
  Future<String?> getApplicationCachePath() async => _ensure('cache');

  @override
  Future<String?> getDownloadsPath() async => _ensure('downloads');

  @override
  Future<String?> getLibraryPath() async => _ensure('lib');

  @override
  Future<String?> getExternalStoragePath() async => _ensure('external');

  @override
  Future<List<String>?> getExternalCachePaths() async => [_ensure('extcache')];

  @override
  Future<List<String>?> getExternalStoragePaths({
    StorageDirectory? type,
  }) async => [_ensure('extstorage')];
}

class _CoordinatedSnapshotDatabase extends AppDatabase {
  _CoordinatedSnapshotDatabase() : super.forTesting(NativeDatabase.memory());

  final firstSnapshotReady = Completer<void>();
  final releaseFirstSnapshot = Completer<void>();
  var _snapshotCount = 0;
  int get snapshotCount => _snapshotCount;

  @override
  Future<void> createConsistentSnapshot(File destination) async {
    final snapshotNumber = ++_snapshotCount;
    await super.createConsistentSnapshot(destination);
    if (snapshotNumber == 1) {
      firstSnapshotReady.complete();
      await releaseFirstSnapshot.future;
    } else if (snapshotNumber == 2 && !releaseFirstSnapshot.isCompleted) {
      releaseFirstSnapshot.complete();
    }
  }
}

class _MockSyncAuthService extends Mock implements SyncAuthService {}

class _MockSyncService extends Mock implements SyncService {}

HermesPrompt _backupPrompt() => HermesPrompt(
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
);

Future<void> _seedBackupPendingPrompt(AppDatabase fixture) async {
  final repository = DriftHermesMessengerRepository(
    fixture,
    promptAnswerIdGenerator: () => '22222222-2222-4222-8222-222222222222',
  );
  await repository.bindChannel(
    gatewayId: 'restored-gateway',
    localDeviceId: '11111111-1111-4111-8111-111111111111',
    channelId: 'restored-channel',
    displayName: 'Restored helper',
  );
  await repository.applyTopologySnapshot(
    const HermesTopologySnapshot(
      localDeviceId: '11111111-1111-4111-8111-111111111111',
      gateways: [
        HermesTopologyGateway(
          gatewayId: 'restored-gateway',
          channels: [
            HermesTopologyChannel(
              channelId: 'restored-channel',
              displayName: 'Restored helper',
              archived: false,
              parent: HermesTopologyParent.child('restored-root'),
            ),
            HermesTopologyChannel(
              channelId: 'restored-root',
              displayName: 'Restored root',
              archived: false,
              parent: HermesTopologyParent.root(),
            ),
          ],
        ),
      ],
    ),
  );
  await repository.adoptRecipient(
    const HermesRecipientAdoption(
      gatewayId: 'restored-gateway',
      registeredRecipientId: '11111111-1111-4111-8111-111111111111',
      registeredDeviceGeneration: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
      protocol: HermesRecipientProtocol.version2,
      expectedStoredEpoch: HermesStoredRecipientEpoch(
        recipientId: '11111111-1111-4111-8111-111111111111',
        deviceGeneration: null,
      ),
    ),
  );
  await repository.applyRemoteEventBatch(
    gatewayId: 'restored-gateway',
    nextCursor: 1,
    events: [
      HermesRemoteEvent(
        kind: HermesRemoteEventKind.message,
        channelId: 'restored-channel',
        eventId: 'restored-prompt-event',
        relayMessageId: 'restored-prompt-message',
        sequence: 1,
        direction: HermesMessageDirection.inbound,
        text: 'Allow this action?',
        createdAt: DateTime.utc(2026, 9, 9),
        prompt: _backupPrompt(),
      ),
    ],
  );
  final message = await fixture.select(fixture.messages).getSingle();
  await repository.preparePromptAnswer(
    target: await repository.loadPromptAnswerTarget(message.id),
    optionId: 'once',
    deviceId: '11111111-1111-4111-8111-111111111111',
    deviceGeneration: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
  );
}

class _FailingBackupPreferenceStore implements BackupPreferenceStore {
  _FailingBackupPreferenceStore(
    this.failingKey, {
    Map<String, Object?> initialValues = const {},
  }) : values = Map<String, Object?>.from(initialValues);

  final String failingKey;
  final Map<String, Object?> values;
  var _hasFailed = false;

  Future<bool> _set(String key, Object value) async {
    if (key == failingKey && !_hasFailed) {
      _hasFailed = true;
      return false;
    }
    values[key] = value;
    return true;
  }

  @override
  Object? get(String key) => values[key];

  @override
  Future<bool> remove(String key) async {
    values.remove(key);
    return true;
  }

  @override
  Future<bool> setBool(String key, bool value) => _set(key, value);

  @override
  Future<bool> setDouble(String key, double value) => _set(key, value);

  @override
  Future<bool> setInt(String key, int value) => _set(key, value);

  @override
  Future<bool> setString(String key, String value) => _set(key, value);

  @override
  Future<bool> setStringList(String key, List<String> value) =>
      _set(key, List<String>.of(value));
}

/// A destination whose unacknowledged-yes guard cannot be removed.
class _GuardKeepingPreferenceStore extends _FailingBackupPreferenceStore {
  _GuardKeepingPreferenceStore({super.initialValues}) : super('unused');

  @override
  Future<bool> remove(String key) async =>
      key == 'analytics_enabled_unconfirmed' ? false : super.remove(key);
}

class _TestPartitionHooks implements LocalDataPartitionHooks {
  _TestPartitionHooks({required this.syncService});

  final _MockSyncService syncService;
  Future<void> Function()? onInvalidateAndRebuild;
  Future<void> Function()? onClose;
  Future<void> Function()? onQuiesce;

  @override
  Future<void> cancelAgentRunsIfActive() async {}

  @override
  Future<void> cancelChatStreamingIfActive() async {}

  @override
  Future<void> closeDatabaseIfActive() async {
    await onClose?.call();
  }

  @override
  Future<void> eraseActiveAccountData(LocalDataIdentity identity) async {}

  @override
  Future<void> eraseClosedAccountDatabase(LocalDataIdentity identity) async {}

  @override
  Future<void> invalidateAndRebuild(LocalDataIdentity targetIdentity) async {
    syncService.endDatabaseRestore();
    await onInvalidateAndRebuild?.call();
  }

  @override
  Future<void> quiesceBackupsIfActive() async {
    await onQuiesce?.call();
  }

  @override
  Future<void> quiesceSyncIfActive() => syncService.beginDatabaseRestore();
}

class _EstimateQueryCapture extends QueryInterceptor {
  final statements = <String>[];

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    statements.add(statement);
    return executor.runSelect(statement, args);
  }
}

class _FakeByteStream extends Fake implements Stream<List<int>> {}

late JoinedTestBody _bodyOwner;

void test(
  String description,
  FutureOr<void> Function() body, {
  Timeout? timeout,
}) {
  test_api.test(description, () => _bodyOwner.run(body), timeout: timeout);
}

void main() {
  setUpAll(() {
    registerFallbackValue(_FakeByteStream());
    registerFallbackValue(File('fallback.unboundbackup'));
  });

  late Directory tempRoot;
  late ProviderContainer container;
  late AppDatabase db;
  late BackupService service;
  late Map<String, String> secureStore;
  late List<String> consentMutations;
  late String? failSecureReadKey;
  late int? failPendingRestoreWriteAt;
  late int pendingRestoreWriteCount;
  Future<void> Function()? pendingRestoreReadBarrier;
  late _MockSyncAuthService syncAuth;
  late _MockSyncService syncService;
  late _TestPartitionHooks partitionHooks;

  setUp(() async {
    _bodyOwner = JoinedTestBody();
    TestWidgetsFlutterBinding.ensureInitialized();
    tempRoot = (Directory(
      'build/test-tmp',
    )..createSync(recursive: true)).absolute.createTempSync('backup_test_');

    AppDirectories.clearCache();
    PathProviderPlatform.instance = _FakePathProviderPlatform(tempRoot.path);

    SharedPreferences.setMockInitialValues(<String, Object>{});
    PackageInfo.setMockInitialValues(
      appName: 'UnboundChat',
      packageName: 'com.unboundchat.test',
      version: '1.0.0',
      buildNumber: '1',
      buildSignature: '',
    );

    // In-memory backing store for flutter_secure_storage. The plugin
    // talks to a MethodChannel; intercept it and route to this map.
    secureStore = <String, String>{};
    consentMutations = [];
    failSecureReadKey = null;
    failPendingRestoreWriteAt = null;
    pendingRestoreWriteCount = 0;
    pendingRestoreReadBarrier = null;
    const channel = MethodChannel(
      'plugins.it_nomads.com/flutter_secure_storage',
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          final args =
              (call.arguments as Map?)?.cast<String, dynamic>() ?? const {};
          switch (call.method) {
            case 'read':
              final key = args['key'] as String?;
              if (key == 'pending_backup_restore_transaction_v1') {
                await pendingRestoreReadBarrier?.call();
              }
              if (key == failSecureReadKey) {
                throw PlatformException(
                  code: 'read_failed',
                  message: 'forced secure-storage read failure',
                );
              }
              return secureStore[key];
            case 'write':
              final k = args['key'] as String;
              final v = args['value'] as String;
              if (k == 'pending_backup_restore_transaction_v1') {
                pendingRestoreWriteCount++;
                if (pendingRestoreWriteCount == failPendingRestoreWriteAt) {
                  throw PlatformException(
                    code: 'write_failed',
                    message: 'forced restore journal write failure',
                  );
                }
              }
              if (k == 'sync_enabled') consentMutations.add('write');
              secureStore[k] = v;
              return null;
            case 'delete':
              if (args['key'] == 'sync_enabled') consentMutations.add('delete');
              secureStore.remove(args['key'] as String);
              return null;
            case 'readAll':
              return Map<String, String>.from(secureStore);
            case 'deleteAll':
              secureStore.clear();
              return null;
            case 'containsKey':
              return secureStore.containsKey(args['key'] as String);
            default:
              return null;
          }
        });

    syncAuth = _MockSyncAuthService();
    when(() => syncAuth.isSyncEnabled()).thenAnswer((_) async => false);
    syncService = _MockSyncService();
    when(() => syncService.beginDatabaseRestore()).thenAnswer((_) async {});
    when(() => syncService.endDatabaseRestore()).thenReturn(null);
    partitionHooks = _TestPartitionHooks(syncService: syncService);

    db = createTestDatabase();
    container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        syncAuthProvider.overrideWithValue(syncAuth),
        syncServiceProvider.overrideWithValue(syncService),
        localDataPartitionHooksProvider.overrideWithValue(partitionHooks),
      ],
    );
    service = container.read(backupServiceProvider);
  });

  tearDown(() async {
    await _bodyOwner.join();
    container.dispose();
    await db.close();
    await HermesMediaVault.releaseClosedPartition(db.localDataIdentity);
    AppDirectories.clearCache();
    const channel = MethodChannel(
      'plugins.it_nomads.com/flutter_secure_storage',
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    if (AppDatabase.hasRestoreNativeCloseDebtWithinForTesting(tempRoot)) {
      fail('Native restore owner did not settle; fixture files retained');
    }
    await tempRoot.delete(recursive: true);
  });

  test(
    'restore fixture joins its original body after an observer timeout',
    () async {
      final owner = JoinedTestBody();
      final release = Completer<void>();
      var finished = false;
      var cleaned = false;
      final work = owner.run(() async {
        await release.future;
        finished = true;
      });
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        await work;
      });
      await expectLater(
        work.timeout(Duration.zero),
        throwsA(isA<TimeoutException>()),
      );
      final cleanup = owner.join().then((_) => cleaned = true);
      await Future<void>.delayed(Duration.zero);
      expect(finished, isFalse);
      expect(cleaned, isFalse);
      release.complete();
      await cleanup;
      expect(finished, isTrue);
      expect(cleaned, isTrue);
    },
  );

  // Writes a fake SQLite file at AppDatabase.getDatabaseFile() so the
  // backup path that reads raw database bytes has something to grab.
  Future<File> seedDatabaseFile([Uint8List? bytes]) async {
    final f = await AppDatabase.getDatabaseFile();
    if (!await f.parent.exists()) {
      await f.parent.create(recursive: true);
    }
    final payload =
        bytes ?? Uint8List.fromList(List.generate(256, (i) => i % 256));
    await f.writeAsBytes(payload);
    return f;
  }

  Future<void> workspaceDestination(
    Directory device,
    LocalDataIdentity identity,
    void Function(BackupRestoreCrashPoint)? crash,
  ) async {
    container.dispose();
    await db.close();
    AppDirectories.clearCache();
    PathProviderPlatform.instance = _FakePathProviderPlatform(device.path);
    secureStore[SecureDatabaseEncryptionKeyStore().physicalKeyForTesting(
          identity,
        )] =
        '34' * 32;
    db = AppDatabase(identity: identity);
    container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        syncAuthProvider.overrideWithValue(syncAuth),
        syncServiceProvider.overrideWithValue(syncService),
        localDataPartitionHooksProvider.overrideWithValue(partitionHooks),
      ],
    );
    container.read(localDataIdentityProvider.notifier).setForTesting(identity);
    service = crash == null
        ? container.read(backupServiceProvider)
        : container.read(
            Provider(
              (ref) => BackupService(
                ref,
                secureStorage: ref.read(secureStorageProvider),
                afterRestoreCrashPoint: crash,
              ),
            ),
          );
  }

  _registerLegacySourceTests(
    database: () => db,
    backup: () => service,
    temporaryRoot: () => tempRoot,
    destination: workspaceDestination,
  );

  _registerBackupSweepTests(
    database: () => db,
    backup: () => service,
    temporaryRoot: () => tempRoot,
  );

  _registerLargePublicBackupTests(
    database: () => db,
    backup: () => service,
    temporaryRoot: () => tempRoot,
    destination: workspaceDestination,
  );

  _registerPublicationRestoreTests(
    database: () => db,
    backup: () => service,
    temporaryRoot: () => tempRoot,
    container: () => container,
    destination: workspaceDestination,
    hooks: (rebuild) => partitionHooks.onInvalidateAndRebuild = rebuild,
  );
  _registerWorkspaceBackupTests(
    database: () => db,
    backup: () => service,
    temporaryRoot: () => tempRoot,
    destination: workspaceDestination,
    rehydratedWorkspace: () =>
        container.read(workspaceFileStoreProvider.future),
  );
  _registerRestoreOwnershipTests(
    database: () => db,
    backup: () => service,
    temporaryRoot: () => tempRoot,
    destination: workspaceDestination,
    secure: () => container.read(secureStorageProvider),
    configure: (crash, deleter) {
      service = container.read(
        Provider(
          (ref) => BackupService(
            ref,
            secureStorage: ref.read(secureStorageProvider),
            afterRestoreCrashPoint: crash,
            temporaryDirectoryDeleter: deleter,
          ),
        ),
      );
    },
    setIdentity: (identity) => container
        .read(localDataIdentityProvider.notifier)
        .setForTesting(identity),
    holdJournalRead: (barrier) {
      pendingRestoreReadBarrier = barrier;
    },
    hooks: (close, rebuild, quiesce) {
      partitionHooks.onClose = close;
      partitionHooks.onInvalidateAndRebuild = rebuild;
      partitionHooks.onQuiesce = quiesce;
    },
    failJournalWrite: () {
      failPendingRestoreWriteAt = pendingRestoreWriteCount + 1;
    },
  );

  Future<BackupEncryptionKeyMaterial> keyMaterial(String password) async {
    final enc = BackupEncryptionService();
    final salt = enc.generateSalt();
    final passphraseKey = await crypto_isolate.deriveArgon2idKeyInBackground(
      secret: Uint8List.fromList(utf8.encode(password)),
      salt: salt,
      parameters: enc.argon2idParameters,
    );
    final deviceSalt = enc.generateSalt();
    final deviceKey = await enc.deriveKey('device-local-secret', deviceSalt);
    return BackupEncryptionKeyMaterial(
      passphraseKdfSalt: base64Encode(salt),
      passphraseWrappingKey: base64Encode(passphraseKey),
      deviceWrappingKey: base64Encode(await deviceKey.extractBytes()),
      passphraseKdf: BackupPassphraseKdf.argon2id,
      argon2idParameters: enc.argon2idParameters,
      argon2idProfileVersion: enc.currentArgon2idProfileVersion,
    );
  }

  registerDeviceKeyBackupCanary(
    createBackup: () => service.createBackup(customPath: tempRoot.path),
    readSecureStorage: () => secureStore,
  );

  group('backup operation leases', () {
    Future<bool> isIdle() => container
        .read(localDataExportOperationBarrierProvider)
        .waitForIdle()
        .then((_) => true)
        .timeout(const Duration(milliseconds: 100), onTimeout: () => false);

    test(
      'provider failure before context creation does not leak a lease',
      () async {
        container.updateOverrides([
          databaseProvider.overrideWithValue(db),
          syncAuthProvider.overrideWith(
            (ref) => throw StateError('synthetic_provider_failure'),
          ),
          syncServiceProvider.overrideWithValue(syncService),
          localDataPartitionHooksProvider.overrideWithValue(partitionHooks),
        ]);
        final result = await service.createBackup(securityKey: null);
        expect(result.success, isFalse);
        expect(await isIdle(), isTrue);
      },
    );

    test('share creation failure releases its outer lease', () async {
      await expectLater(
        service.shareBackup(
          securityKey: '',
          onProgress: (progress) {
            if (progress.stage == BackupStage.preparing) {
              throw StateError('synthetic_capture_failure');
            }
          },
        ),
        throwsA(isA<BackupException>()),
      );
      expect(await isIdle(), isTrue);
    });

    for (final fail in [false, true]) {
      test(
        'share holds its lease until the share settles, failure=$fail',
        () async {
          const channel = MethodChannel('dev.fluttercommunity.plus/share');
          final entered = Completer<void>();
          final release = Completer<void>();
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(channel, (call) async {
                entered.complete();
                await release.future;
                if (fail) {
                  throw PlatformException(code: 'synthetic_share_failure');
                }
                return 'synthetic-target';
              });
          final sharing = service.shareBackup(securityKey: '');
          final completed = expectLater(
            sharing,
            fail ? throwsA(isA<PlatformException>()) : completes,
          );
          try {
            await entered.future.timeout(const Duration(seconds: 15));
            expect(await isIdle(), isFalse);
          } finally {
            release.complete();
          }
          await completed;
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(channel, null);
          expect(await isIdle(), isTrue);
        },
      );
    }
  });

  group('isBackupEncrypted', () {
    test('reports false for an unencrypted backup payload', () {
      final enc = BackupEncryptionService();
      final data = enc.createUnencryptedBackup(archiveData: Uint8List(64));
      expect(service.isBackupEncrypted(data), isFalse);
    });

    test('reports true for an encrypted backup payload', () async {
      final enc = BackupEncryptionService();
      final data = await enc.createLegacyEncryptedBackupForTesting(
        archiveData: Uint8List(64),
        securityKey: 'k',
      );
      expect(service.isBackupEncrypted(data), isTrue);
    });
  });
  test('legacy manifests remain settings-inclusive', () {
    final manifest = BackupManifest.fromJson({
      'version': 1,
      'app_version': 'legacy',
      'created_at': DateTime.utc(2025).toIso8601String(),
      'platform': 'windows',
      'schema_version': 7,
      'statistics': <String, dynamic>{
        'folders_count': 0,
        'system_prompts_count': 0,
        'conversations_count': 0,
        'messages_count': 0,
        'attachments_count': 0,
        'attachments_size_bytes': 0,
      },
      'checksums': <String, String>{},
    });

    expect(manifest.settingsIncluded, isTrue);
  });

  group('createBackup', () {
    test(
      'portable archive strips authority while live and recovery copies retain it',
      () async {
        const original =
            '{"hermesTransferBinding":{"grant":"device-only"},"ordinary":null,"nested":{"hermesTransferBinding":7}}';
        const portable =
            '{"ordinary":null,"nested":{"hermesTransferBinding":7}}';
        final conversation = await insertTestConversation(db);
        final message = await insertTestMessage(
          db,
          conversationId: conversation.id,
          content: 'retained history',
          syncId: 'portable-message',
          requestMetadata: original,
        );
        final recovery = File(p.join(tempRoot.path, 'local-recovery.sqlite'));
        await db.createAtRestRecoverySnapshot(recovery);
        final result = await service.createBackup(customPath: tempRoot.path);
        expect(result.success, isTrue, reason: result.error);
        final archive = await BackupEncryptionService().extractBackupData(
          fileData: await File(result.filePath!).readAsBytes(),
        );
        final extracted = await BackupFileService().extractArchive(archive);
        final snapshot = File(
          p.join(tempRoot.path, 'portable-metadata.sqlite'),
        );
        await snapshot.writeAsBytes(extracted.databaseData);
        await AppDatabase.editBackupSnapshot(snapshot, (candidate) async {
          final row = await candidate
              .customSelect(
                'SELECT id,content,sync_id,request_metadata FROM messages WHERE id = ?',
                variables: [Variable<int>(message.id)],
              )
              .getSingle();
          expect(row.data, {
            'id': message.id,
            'content': 'retained history',
            'sync_id': 'portable-message',
            'request_metadata': portable,
          });
        });
        final live = await (db.select(
          db.messages,
        )..where((row) => row.id.equals(message.id))).getSingle();
        expect(live.requestMetadata, original);
        await AppDatabase.editBackupSnapshot(recovery, (candidate) async {
          final row = await candidate
              .customSelect(
                'SELECT request_metadata FROM messages WHERE id = ?',
                variables: [Variable<int>(message.id)],
              )
              .getSingle();
          expect(row.read<String>('request_metadata'), original);
        });
      },
    );

    for (final workspace in [false, true]) {
      test(
        'alias backup includes every ${workspace ? 'workspace revision' : 'project-vault file'}',
        () async {
          final real = await Directory(
            p.join(tempRoot.path, 'real-app'),
          ).create();
          final alias = await Link(
            p.join(tempRoot.path, 'alias-app'),
          ).create(real.path);
          PathProviderPlatform.instance = _FakePathProviderPlatform(alias.path);
          AppDirectories.clearCache();
          final appPath = p.join(alias.path, 'support');
          if (workspace) {
            final blob = File(
              p.join(appPath, 'workspace_v2', 'guest', 'a.blob'),
            );
            await blob.parent.create(recursive: true);
            await blob.writeAsBytes([1, 2, 3]);
            await db.customStatement(
              "INSERT INTO workspace_files (file_uuid,scope,path,name,kind,size_bytes,storage_path,origin) VALUES ('44444444-4444-4444-8444-444444444444','home','a.txt','a.txt','document',3,'a.blob','user')",
            );
            await db.customStatement(
              "INSERT INTO workspace_file_revisions (file_id,revision_number,storage_path,size_bytes,actor) VALUES (1,1,'a.blob',3,'user')",
            );
          } else {
            final project = await db
                .into(db.projects)
                .insert(ProjectsCompanion.insert(name: 'Alias project'));
            for (var i = 0; i < 2; i++) {
              final blob = File(
                p.join(appPath, 'project_vaults', 'owned', 'file-$i.txt'),
              );
              await blob.parent.create(recursive: true);
              await blob.writeAsString('file-$i');
              await db
                  .into(db.projectFiles)
                  .insert(
                    ProjectFilesCompanion.insert(
                      projectId: project,
                      filePath: blob.path,
                      fileName: 'file-$i.txt',
                      kind: ProjectFileKind.document,
                      fileSize: 6,
                    ),
                  );
            }
          }
          final result = await service.createBackup(customPath: tempRoot.path);
          expect(result.success, isTrue, reason: result.error);
          final archive = await BackupEncryptionService().extractBackupData(
            fileData: await File(result.filePath!).readAsBytes(),
          );
          final zip = ZipDecoder().decodeBytes(archive);
          final manifest =
              jsonDecode(
                    utf8.decode(
                      zip.findFile('manifest.json')!.content as List<int>,
                    ),
                  )
                  as Map<String, dynamic>;
          if (workspace) {
            expect(manifest['workspace_files'], hasLength(2));
            expect(
              zip.files.where((f) => f.name.startsWith('workspace_v2/')),
              hasLength(1),
            );
          } else {
            expect((manifest['statistics'] as Map)['project_files_count'], 2);
            expect(
              zip.files.where(
                (f) => f.name.startsWith(
                  '${BackupFileService.projectVaultsFolder}/',
                ),
              ),
              hasLength(2),
            );
            for (var i = 0; i < 2; i++) {
              expect(
                utf8.decode(
                  zip.findFile('project_vaults/owned/file-$i.txt')!.content
                      as List<int>,
                ),
                'file-$i',
              );
            }
          }
        },
      );
    }

    test('runtime v2 backup promises current and revision bytes once', () async {
      final root = await AppDirectories.getAppDataDirectory();
      final file = File(p.join(root.path, 'workspace_v2', 'guest', 'a.blob'));
      await file.parent.create(recursive: true);
      await file.writeAsBytes([1, 2, 3]);
      await db.customStatement(
        'INSERT INTO workspace_files '
        '(file_uuid,scope,path,name,kind,size_bytes,storage_path,origin) '
        "VALUES ('44444444-4444-4444-8444-444444444444','home','a.txt','a.txt','document',3,'a.blob','user')",
      );
      await db.customStatement(
        'INSERT INTO workspace_file_revisions '
        '(file_id,revision_number,storage_path,size_bytes,actor) '
        "VALUES (1,1,'a.blob',3,'user')",
      );
      final result = await service.createBackup(customPath: tempRoot.path);
      expect(result.success, isTrue, reason: result.error);
      final archive = await BackupEncryptionService().extractBackupData(
        fileData: await File(result.filePath!).readAsBytes(),
      );
      final zip = ZipDecoder().decodeBytes(archive);
      final manifest =
          jsonDecode(
                utf8.decode(
                  zip.findFile('manifest.json')!.content as List<int>,
                ),
              )
              as Map<String, dynamic>;
      expect(manifest['workspace_files'], hasLength(2));
      expect(
        zip.files.where((f) => f.name.startsWith('workspace_v2/')),
        hasLength(1),
      );
    });

    test(
      'leaves out only an emptied attachment and keeps other size drift',
      () async {
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final conversation = await insertTestConversation(db);
        final message = await insertTestMessage(
          db,
          conversationId: conversation.id,
        );
        final attachmentRoot = await AppDirectories.getAttachmentsDirectory(
          identity: db.localDataIdentity,
        );
        final emptiedFile = File(p.join(attachmentRoot.path, 'emptied.bin'));
        final driftedFile = File(p.join(attachmentRoot.path, 'drifted.bin'));
        final unmeasuredFile = File(p.join(attachmentRoot.path, 'voice.m4a'));
        await emptiedFile.writeAsBytes(const []);
        await driftedFile.writeAsBytes(List.filled(58, 2));
        await unmeasuredFile.writeAsBytes(List.filled(12, 3));
        for (final (file, size) in [
          (emptiedFile, 59),
          (driftedFile, 59),
          (unmeasuredFile, 0),
        ]) {
          await db.customStatement(
            'INSERT INTO attachments '
            '(message_id, file_path, file_name, type, file_size) '
            "VALUES (?, ?, ?, 'document', ?)",
            [message.id, file.path, p.basename(file.path), size],
          );
        }

        final result = await service.createBackup(customPath: tempRoot.path);
        expect(result.success, isTrue, reason: result.error);
        final archive = await BackupEncryptionService().extractBackupData(
          fileData: await File(result.filePath!).readAsBytes(),
        );
        final extracted = await BackupFileService().extractArchive(archive);
        // The drifted and the unmeasured attachment keep their real bytes.
        expect(extracted.attachments, hasLength(2));
        expect(
          extracted.attachments.values,
          containsAll([List.filled(58, 2), List.filled(12, 3)]),
        );
        expect(result.skippedAttachmentIntegrity, [
          (attachmentId: 1, expectedBytes: 59, actualBytes: 0),
        ]);
        final integrityEvents = lines.where(
          (line) => line.contains('event=backup.attachment_integrity.degraded'),
        );
        expect(integrityEvents, hasLength(1));
        expect(integrityEvents.single, contains('count=1'));
        expect(integrityEvents.single, contains('expectedByteCount=59'));
        expect(integrityEvents.single, contains('actualByteCount=0'));
        expect(integrityEvents.single, isNot(contains(emptiedFile.path)));
      },
    );

    for (final mode in [
      'included',
      'restore-install-cleanup-failure',
      'restore-legacy-v2-journal',
      'restore-passphrase',
      'restore-device',
      'restore-cloud-passphrase',
      'restore-cloud-device',
      'restore-corrupt-installed',
      'restore-different-account',
      'restore-empty',
      for (final point in [
        BackupRestoreCrashPoint.prepared,
        BackupRestoreCrashPoint.mediaOldPreserving,
        BackupRestoreCrashPoint.mediaOldPreserved,
        BackupRestoreCrashPoint.mediaCandidateActivating,
        BackupRestoreCrashPoint.mediaCandidateActive,
        BackupRestoreCrashPoint.databaseInstalled,
        BackupRestoreCrashPoint.mediaCommitted,
        BackupRestoreCrashPoint.mediaRollbackRequested,
        BackupRestoreCrashPoint.mediaRollbackComplete,
      ])
        'restore-crash-${point.name}',
      'excluded-conversations',
      'excluded-files',
      'missing',
      'corrupt',
      'unencrypted',
    ]) {
      test('public backup captures only filtered verified media: $mode', () async {
        container.dispose();
        await db.close();
        var identity = LocalDataIdentity.authenticated(
          'synthetic-backup-media',
        );
        db = mode.startsWith('restore-')
            ? AppDatabase(identity: identity)
            : AppDatabase.forTesting(
                NativeDatabase.memory(),
                localDataIdentity: identity,
              );
        container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(db),
            syncAuthProvider.overrideWithValue(syncAuth),
            syncServiceProvider.overrideWithValue(syncService),
            localDataPartitionHooksProvider.overrideWithValue(partitionHooks),
          ],
        );
        container
            .read(localDataIdentityProvider.notifier)
            .setForTesting(identity);
        secureStore[SecureDatabaseEncryptionKeyStore().physicalKeyForTesting(
              identity,
            )] =
            '12' * 32;
        service = container.read(backupServiceProvider);
        var repository = DriftHermesMessengerRepository(db);
        final binding = await repository.bindChannel(
          gatewayId: 'synthetic-gateway',
          localDeviceId: '11111111-1111-4111-8111-111111111111',
          channelId: 'synthetic-channel',
          displayName: 'Synthetic',
        );
        await repository.queueText(
          conversationId: binding.conversationId,
          text: 'Synthetic caption',
        );
        const version = HermesMediaAssetVersion(
          '22222222-2222-4222-8222-222222222222',
          1,
        );
        var vault = container.read(hermesMediaVaultProvider)!;
        final writing = await vault.beginStore(
          const HermesMediaStoreIntent(
            version: version,
            direction: HermesMessageDirection.outbound,
            kind: HermesMediaKind.document,
            mimeType: 'text/plain',
            displayName: 'Synthetic',
            size: 3,
          ),
        );
        await writing.write(Stream.value([1, 2, 3]));
        final message = await db
            .customSelect(
              'SELECT id,channel_binding_id FROM hermes_message_bindings',
            )
            .getSingle();
        await db.customStatement(
          "INSERT INTO hermes_message_media(role,message_binding_id,asset_id,asset_generation,"
          "channel_binding_id,direction,media_action_id,transfer_state,cancel_state,created_at,updated_at) "
          "VALUES ('upload',?,?,1,?,'outbound','33333333-3333-4333-8333-333333333333','pending','none',1,1)",
          [
            message.read<int>('id'),
            version.assetId,
            message.read<int>('channel_binding_id'),
          ],
        );
        await db.customStatement(
          '''INSERT INTO hermes_message_media(role,message_binding_id,asset_id,asset_generation,
          channel_binding_id,direction,receipt_message_id,relay_media_id,event_id,event_sequence,
          relay_account_generation,relay_gateway_generation,app_device_id,app_device_generation,
          capability_revision_at_event,responsibility,inbound_attempt_count,
          transfer_state,cancel_state,created_at,updated_at)
          SELECT 'receipt',message_binding_id,asset_id,asset_generation,channel_binding_id,direction,'synthetic-message',
            '55555555-5555-4555-8555-555555555555','echo',1,
            '11111111-1111-4111-8111-111111111111','11111111-1111-4111-8111-111111111111',
            '11111111-1111-4111-8111-111111111111','11111111-1111-4111-8111-111111111111',
            1,'mediaRequired',0,'pending','none',1,1 FROM hermes_message_media WHERE role='upload'
      ''',
        );
        await writing.close();
        var root = await AppDirectories.getHermesMediaDirectory(
          identity: identity,
        );
        var mediaFile = File(p.join(root.path, '${version.assetId}.uhm'));
        if (mode == 'missing') await mediaFile.delete();
        if (mode == 'corrupt') {
          await mediaFile.writeAsBytes([9, 8, 7], flush: true);
        }
        BackupEncryptionKeyMaterial? material;
        if (mode.startsWith('restore-')) {
          final storage = container.read(secureStorageProvider);
          await storage.saveBackupEncryptionKey('synthetic-passphrase');
          material = await storage.getBackupEncryptionKeyMaterial();
        }
        final result = await service.createBackup(
          customPath: tempRoot.path,
          securityKey: mode == 'unencrypted' ? null : 'synthetic-passphrase',
          keyMaterial: material,
          options: BackupOptions(
            includeConversations: mode != 'excluded-conversations',
            includeAttachments:
                mode != 'excluded-files' && mode != 'restore-empty',
            includeApiKeys: false,
            includeSettings: false,
          ),
        );
        expect(result.success, isTrue, reason: result.error);
        final archive = await BackupEncryptionService().extractBackupData(
          fileData: await File(result.filePath!).readAsBytes(),
          securityKey: 'synthetic-passphrase',
        );
        final extracted = await BackupFileService().extractArchive(archive);
        expect(
          extracted.hermesMedia.length,
          (mode == 'included' ||
                  (mode.startsWith('restore-') && mode != 'restore-empty'))
              ? 1
              : 0,
        );
        expect(
          extracted.manifest.hermesMedia.length,
          (mode == 'included' ||
                  (mode.startsWith('restore-') && mode != 'restore-empty'))
              ? 1
              : 0,
        );
        final snapshotFile = File(
          p.join(tempRoot.path, 'media-snapshot.sqlite'),
        );
        await snapshotFile.writeAsBytes(extracted.databaseData);
        await AppDatabase.editBackupSnapshot(snapshotFile, (candidate) async {
          final assets = await candidate
              .customSelect('SELECT state FROM hermes_media_assets')
              .get();
          if (mode == 'excluded-conversations') {
            expect(assets, isEmpty);
            expect(
              await candidate
                  .customSelect('SELECT * FROM hermes_message_media')
                  .get(),
              isEmpty,
            );
          } else {
            expect(
              await candidate
                  .customSelect('SELECT role FROM hermes_message_media')
                  .get(),
              hasLength(2),
            );
            expect(
              assets.single.read<String>('state'),
              (mode == 'included' ||
                      (mode.startsWith('restore-') && mode != 'restore-empty'))
                  ? 'ready'
                  : 'unavailable',
            );
          }
        });
        // Capture changes only the consistent snapshot, including corrupt/missing sources.
        expect(
          (await repository.readMediaAsset(version))!.state,
          HermesMediaAssetState.ready,
        );
        File? sourceMedia;
        List<int>? sourceCiphertext;
        if (mode == 'restore-different-account') {
          sourceMedia = mediaFile;
          sourceCiphertext = await sourceMedia.readAsBytes();
          await db.close();
          container.dispose();
          await HermesMediaVault.releaseClosedPartition(identity);
          identity = LocalDataIdentity.authenticated(
            'synthetic-media-destination',
          );
          secureStore[SecureDatabaseEncryptionKeyStore().physicalKeyForTesting(
                identity,
              )] =
              '34' * 32;
          db = AppDatabase(identity: identity);
          container = ProviderContainer(
            overrides: [
              databaseProvider.overrideWithValue(db),
              syncAuthProvider.overrideWithValue(syncAuth),
              syncServiceProvider.overrideWithValue(syncService),
              localDataPartitionHooksProvider.overrideWithValue(partitionHooks),
            ],
          );
          container
              .read(localDataIdentityProvider.notifier)
              .setForTesting(identity);
          service = container.read(backupServiceProvider);
          repository = DriftHermesMessengerRepository(db);
          final targetBinding = await repository.bindChannel(
            gatewayId: 'synthetic-other-gateway',
            localDeviceId: '11111111-1111-4111-8111-111111111111',
            channelId: 'synthetic-other-channel',
            displayName: 'Synthetic target',
          );
          await repository.queueText(
            conversationId: targetBinding.conversationId,
            text: 'Synthetic target',
          );
          vault = container.read(hermesMediaVaultProvider)!;
          final targetWrite = await vault.beginStore(
            const HermesMediaStoreIntent(
              version: version,
              direction: HermesMessageDirection.outbound,
              kind: HermesMediaKind.document,
              mimeType: 'text/plain',
              displayName: 'Synthetic',
              size: 3,
            ),
          );
          await targetWrite.write(Stream.value([1, 2, 3]));
          final targetMessage = await db
              .customSelect(
                'SELECT id,channel_binding_id FROM hermes_message_bindings',
              )
              .getSingle();
          await db.customStatement(
            "INSERT INTO hermes_message_media(role,message_binding_id,asset_id,asset_generation,channel_binding_id,"
            "direction,media_action_id,transfer_state,cancel_state,created_at,updated_at) "
            "VALUES ('upload',?,?,1,?,'outbound','44444444-4444-4444-8444-444444444444','pending','none',1,1)",
            [
              targetMessage.read<int>('id'),
              version.assetId,
              targetMessage.read<int>('channel_binding_id'),
            ],
          );
          await targetWrite.close();
          root = await AppDirectories.getHermesMediaDirectory(
            identity: identity,
          );
          mediaFile = File(p.join(root.path, '${version.assetId}.uhm'));
        }
        if (mode.startsWith('restore-')) {
          // The old account has different bytes under the same UUID/generation.
          final saved = (await repository.readMediaAsset(version))!;
          final changed = HermesStoredMedia(
            version: version,
            direction: saved.direction,
            kind: saved.kind,
            mimeType: saved.mimeType,
            displayName: saved.displayName,
            state: HermesMediaAssetState.ready,
            size: 3,
            sha256: sha256.convert([9, 8, 7]).toString(),
            ciphertextSize: null,
            ciphertextSha256: null,
          );
          const token = '66666666-6666-4666-8666-666666666666';
          final changedFile = await vault.stageRestoredFile(
            operationToken: token,
            asset: changed,
            plaintext: Stream.value([9, 8, 7]),
          );
          final stagedRoot = Directory('${root.path}.stage.$token');
          await File(
            p.join(stagedRoot.path, '${version.assetId}.uhm'),
          ).rename(mediaFile.path);
          await stagedRoot.delete();
          await db.customStatement(
            'UPDATE hermes_media_assets SET plaintext_sha256=?,local_ciphertext_size=?,local_ciphertext_sha256=?',
            [
              changedFile.sha256,
              changedFile.ciphertextSize,
              changedFile.ciphertextSha256,
            ],
          );
          await db.customStatement(
            "UPDATE conversations SET title='Synthetic old state'",
          );
          final oldCiphertext = await mediaFile.readAsBytes();
          final oldLinks =
              (await db
                      .customSelect(
                        'SELECT * FROM hermes_message_media ORDER BY id',
                      )
                      .get())
                  .map((row) => row.data)
                  .toList();
          var crashHit = false;
          var primaryInterrupted = false;
          if (mode.startsWith('restore-crash-') ||
              mode == 'restore-corrupt-installed' ||
              mode == 'restore-legacy-v2-journal') {
            final point = mode == 'restore-legacy-v2-journal'
                ? BackupRestoreCrashPoint.prepared
                : mode == 'restore-corrupt-installed'
                ? BackupRestoreCrashPoint.databaseInstalled
                : BackupRestoreCrashPoint.values.singleWhere(
                    (point) => mode == 'restore-crash-${point.name}',
                  );
            final rollbackInterruption = mode.contains('mediaRollback');
            final injected = Provider(
              (ref) => BackupService(
                ref,
                secureStorage: ref.read(secureStorageProvider),
                afterRestoreCrashPoint: (observed) {
                  if (mode == 'restore-corrupt-installed' &&
                      observed == point &&
                      !crashHit) {
                    crashHit = true;
                    mediaFile.writeAsBytesSync([0, 0, 0], flush: true);
                    return;
                  }
                  if (rollbackInterruption &&
                      !primaryInterrupted &&
                      observed ==
                          BackupRestoreCrashPoint.mediaCandidateActive) {
                    primaryInterrupted = true;
                    throw StateError('Synthetic primary interruption');
                  }
                  if ((!crashHit || rollbackInterruption) &&
                      observed == point) {
                    crashHit = true;
                    throw StateError('Synthetic interruption');
                  }
                },
              ),
            );
            service = container.read(injected);
          }
          if (mode == 'restore-install-cleanup-failure') {
            service = container.read(
              Provider(
                (ref) => BackupService(
                  ref,
                  secureStorage: ref.read(secureStorageProvider),
                  temporaryDirectoryDeleter: (directory) async {
                    if (RegExp(
                      r'^install-[0-9]+-[0-9]+-[0-9]+$',
                    ).hasMatch(p.basename(directory.path))) {
                      throw const FileSystemException(
                        'simulated committed installation cleanup refusal',
                      );
                    }
                    await directory.delete(recursive: true);
                  },
                ),
              ),
            );
          }
          partitionHooks.onQuiesce = () =>
              HermesMediaVault.quiescePartition(identity);
          partitionHooks.onClose = () async {
            await db.close();
            await service.protectCommittedMediaRestore();
          };
          partitionHooks.onInvalidateAndRebuild = () async {
            await service.recoverPendingRestore();
            db = AppDatabase(identity: identity);
            container.updateOverrides([
              databaseProvider.overrideWithValue(db),
              syncAuthProvider.overrideWithValue(syncAuth),
              syncServiceProvider.overrideWithValue(syncService),
              localDataPartitionHooksProvider.overrideWithValue(partitionHooks),
            ]);
            await RestoreGuard.pass(
              () => db.customSelect('SELECT 1').getSingle(),
            );
          };
          final passphrase = mode.contains('device')
              ? null
              : 'synthetic-passphrase';
          late RestoreResult restored;
          if (mode.startsWith('restore-cloud-')) {
            final provider = MockCloudProvider();
            when(
              () => provider.downloadBackupStream(
                fileId: 'synthetic-media',
                onProgress: any(named: 'onProgress'),
              ),
            ).thenAnswer((_) async => File(result.filePath!).openRead());
            restored = await service.restoreFromCloud(
              fileId: 'synthetic-media',
              provider: provider,
              securityKey: passphrase,
            );
          } else {
            restored = await service.restoreFromFile(
              filePath: result.filePath!,
              securityKey: passphrase,
            );
          }
          final interrupted =
              mode.startsWith('restore-crash-') ||
              mode == 'restore-corrupt-installed' ||
              mode == 'restore-legacy-v2-journal';
          final cleanupFailure = mode == 'restore-install-cleanup-failure';
          expect(
            restored.success,
            !interrupted && !cleanupFailure,
            reason: restored.error,
          );
          if (interrupted) expect(crashHit, isTrue);
          if (cleanupFailure || mode == 'restore-legacy-v2-journal') {
            final storage = container.read(secureStorageProvider);
            final encoded = await storage.readPendingBackupRestoreTransaction();
            expect(encoded, isNotNull);
            final journal = jsonDecode(encoded!) as Map<String, dynamic>;
            expect(journal['version'], 4);
            expect((journal['portability'] as Map)['state'], 'freshSanitized');
            expect(
              () => _legacyRestoreJournalHeader(encoded),
              throwsFormatException,
            );
            if (cleanupFailure) {
              expect(journal['mediaPhase'], 'committed');
              final partition = Directory(
                p.join(
                  tempRoot.path,
                  'tmp',
                  'unboundchat_backup',
                  identity.namespace!,
                ),
              );
              expect(
                partition.listSync(recursive: true).whereType<File>(),
                isNotEmpty,
              );
              final blocked = await service.restoreFromFile(
                filePath: result.filePath!,
                securityKey: passphrase,
              );
              expect(blocked.success, isFalse);
              expect(
                await storage.readPendingBackupRestoreTransaction(),
                encoded,
              );
            } else {
              journal['version'] = 2;
              journal.remove('portability');
              for (final asset in journal['assets'] as List) {
                (asset as Map).remove('sourceStage');
                asset.remove('files');
              }
              await storage.writePendingBackupRestoreTransaction(
                jsonEncode(journal),
              );
            }
          }
          // A fresh provider graph and owner exercise durable restart recovery.
          await db.close();
          container.dispose();
          await HermesMediaVault.releaseClosedPartition(identity);
          db = AppDatabase(identity: identity);
          container = ProviderContainer(
            overrides: [
              databaseProvider.overrideWithValue(db),
              syncAuthProvider.overrideWithValue(syncAuth),
              syncServiceProvider.overrideWithValue(syncService),
              localDataPartitionHooksProvider.overrideWithValue(partitionHooks),
            ],
          );
          container
              .read(localDataIdentityProvider.notifier)
              .setForTesting(identity);
          service = container.read(backupServiceProvider);
          if (mode == 'restore-corrupt-installed') {
            await expectLater(
              service.recoverPendingRestore(),
              throwsA(anything),
            );
            final rollbackRoots = (await root.parent.list().toList())
                .where(
                  (entry) => p
                      .basename(entry.path)
                      .startsWith('${identity.namespace}.rollback.'),
                )
                .toList();
            expect(rollbackRoots, hasLength(1));
            expect(
              await File(
                p.join(rollbackRoots.single.path, '${version.assetId}.uhm'),
              ).readAsBytes(),
              oldCiphertext,
            );
            expect(
              await container
                  .read(secureStorageProvider)
                  .readPendingBackupRestoreTransaction(),
              isNotNull,
            );
            return;
          }
          await service.recoverPendingRestore();
          final committed = !interrupted || mode.endsWith('mediaCommitted');
          if (!committed) {
            expect(await mediaFile.readAsBytes(), oldCiphertext);
            expect(
              (await db
                      .customSelect('SELECT title FROM conversations')
                      .getSingle())
                  .read<String>('title'),
              'Synthetic old state',
            );
          }
          final links = await db
              .customSelect(
                'SELECT role,restore_quarantined,transfer_fence FROM hermes_message_media',
              )
              .get();
          expect(links, hasLength(committed ? 2 : oldLinks.length));
          if (!committed) {
            expect(
              (await db
                      .customSelect(
                        'SELECT * FROM hermes_message_media ORDER BY id',
                      )
                      .get())
                  .map((row) => row.data)
                  .toList(),
              oldLinks,
            );
          }
          for (final link in links) {
            expect(link.read<int>('restore_quarantined'), committed ? 1 : 0);
            expect(link.read<int>('transfer_fence'), committed ? 1 : 0);
          }
          if (mode == 'restore-empty') {
            expect(await mediaFile.exists(), isFalse);
            expect(await root.list().toList(), isEmpty);
            await expectLater(
              container
                  .read(hermesMediaVaultProvider)!
                  .openVerifiedRead(version),
              throwsA(isA<HermesMediaUnavailableException>()),
            );
          } else {
            final reader = await container
                .read(hermesMediaVaultProvider)!
                .openVerifiedRead(version);
            expect(
              await reader.plaintext.expand((chunk) => chunk).toList(),
              committed ? [1, 2, 3] : [9, 8, 7],
            );
            await reader.close();
          }
          if (sourceMedia != null) {
            expect(await sourceMedia.readAsBytes(), sourceCiphertext);
          }
          expect(
            await container
                .read(secureStorageProvider)
                .readPendingBackupRestoreTransaction(),
            isNull,
          );
          expect(
            (await root.parent.list().toList()).where(
              (entry) =>
                  p.basename(entry.path).startsWith('${identity.namespace}.'),
            ),
            isEmpty,
          );
        }
      });
    }

    test('password encryption writes only wrapped Argon2id backups', () async {
      await seedDatabaseFile();
      // Seed an API key in the secure storage mock so _exportApiKeys
      // returns a non-empty encrypted payload. Key names match the
      // private constants in SecureStorageService (lines 51-53).
      secureStore['api_key_openrouter'] = 'fake-sk-test';

      final r = await service.createBackup(
        securityKey: 'pass',
        customPath: tempRoot.path,
      );

      expect(r.success, isTrue, reason: r.error);
      expect(r.filePath, isNotNull);
      expect(File(r.filePath!).existsSync(), isTrue);
      expect(r.manifest, isNotNull);
      expect(r.manifest!.encryption, isNotNull);
      expect(r.manifest!.encryption!.algorithm, 'AES-256-GCM');
      expect(r.manifest!.encryption!.kdf, 'ARGON2ID');
      expect(r.manifest!.encryption!.kdfVersion, 1);
      expect(r.manifest!.schemaVersion, 8);
      expect(r.manifest!.version, BackupManifest.currentVersion);

      // Decrypt the file and check the embedded archive contains the
      // API keys section.
      final bytes = await File(r.filePath!).readAsBytes();
      final enc = BackupEncryptionService();
      expect(enc.isBackupEncrypted(bytes), isTrue);
      expect(
        enc.getBackupFileVersion(bytes),
        BackupFileHeader.versionChunkedEncrypted,
      );

      final archiveBytes = await enc.extractBackupData(
        fileData: bytes,
        securityKey: 'pass',
      );
      final extracted = await BackupFileService().extractArchive(archiveBytes);
      expect(extracted.encryptedApiKeys, isNotNull);
      expect(
        extracted.encryptedApiKeys!,
        isNotEmpty,
        reason: 'encrypted backup should embed API-keys payload',
      );

      final keys =
          jsonDecode(extracted.encryptedApiKeys!) as Map<String, dynamic>;
      expect(keys['api_key_openrouter'], 'fake-sk-test');
    });

    test(
      'agent workspace and revision bytes survive capture and restore',
      () async {
        await seedDatabaseFile();
        final workspace = await AppDirectories.getAgentWorkspaceDirectory(
          'run-sync',
          identity: const LocalDataIdentity.guest(),
        );
        final current = File(p.join(workspace.path, 'draft.txt'));
        final revision = File(p.join(workspace.path, 'draft-revision.txt'));
        await current.writeAsBytes([1, 2, 3]);
        await revision.writeAsBytes([4, 5, 6]);
        await db.customStatement(
          "INSERT INTO agent_runs (id, title, query, status, sync_id) "
          "VALUES (1, 'run', 'query', 'completed', 'run-sync')",
        );
        await db.customStatement(
          'INSERT INTO agent_workspace_files '
          '(id, run_id, file_path, file_name, kind, file_size) '
          "VALUES (1, 1, ?, 'draft.txt', 'artifact', 3)",
          [current.path],
        );
        await db.customStatement(
          'INSERT INTO agent_artifact_revisions '
          '(id, workspace_file_id, run_id, revision_number, file_path, file_size) '
          'VALUES (1, 1, 1, 1, ?, 3)',
          [revision.path],
        );

        final backup = await service.createBackup(customPath: tempRoot.path);
        expect(backup.success, isTrue, reason: backup.error);
        expect(
          backup.manifest!.agentFileHashes.keys,
          containsAll(['workspace-1', 'revision-1']),
        );
        final encryption = BackupEncryptionService();
        final archiveBytes = await encryption.extractBackupData(
          fileData: await File(backup.filePath!).readAsBytes(),
        );
        final originalArchive = ZipDecoder().decodeBytes(archiveBytes);
        for (final damage in ['missing', 'corrupt']) {
          final altered = Archive();
          for (final entry in originalArchive.files) {
            if (entry.name !=
                '${BackupFileService.agentFilesFolder}/workspace-1') {
              altered.addFile(entry);
            } else if (damage == 'corrupt') {
              altered.addFile(
                ArchiveFile.noCompress(entry.name, 3, const [9, 2, 3]),
              );
            }
          }
          final damagedFile = File(
            p.join(tempRoot.path, '$damage.unboundbackup'),
          );
          await damagedFile.writeAsBytes(
            encryption.createUnencryptedBackup(
              archiveData: Uint8List.fromList(ZipEncoder().encode(altered)),
            ),
          );
          final failed = await service.restoreFromFile(
            filePath: damagedFile.path,
          );
          expect(failed.success, isFalse);
          expect(failed.errorType, BackupErrorType.checksumMismatch);
        }
        final restored = await service.restoreFromFile(
          filePath: backup.filePath!,
        );
        expect(restored.success, isTrue, reason: restored.error);
        final installed = await AppDatabase.getDatabaseFile();
        await AppDatabase.inspectFileReadOnly(installed, (database) async {
          final row = await database
              .customSelect(
                'SELECT w.file_path AS current_path, r.file_path AS revision_path, '
                'r.workspace_file_id, r.run_id FROM agent_workspace_files w '
                'JOIN agent_artifact_revisions r ON r.workspace_file_id = w.id',
              )
              .getSingle();
          expect(await File(row.read<String>('current_path')).readAsBytes(), [
            1,
            2,
            3,
          ]);
          expect(await File(row.read<String>('revision_path')).readAsBytes(), [
            4,
            5,
            6,
          ]);
          expect(row.read<int>('workspace_file_id'), 1);
          expect(row.read<int>('run_id'), 1);
        });
      },
    );

    test('unencrypted: omits API keys even when includeApiKeys=true', () async {
      await seedDatabaseFile();
      secureStore['api_key_openrouter'] = 'fake-sk-test';

      final r = await service.createBackup(
        securityKey: null, // forces unencrypted path
        customPath: tempRoot.path,
      );

      expect(r.success, isTrue, reason: r.error);
      expect(r.manifest!.encryption, isNull);

      final bytes = await File(r.filePath!).readAsBytes();
      expect(service.isBackupEncrypted(bytes), isFalse);

      final archiveBytes = await BackupEncryptionService().extractBackupData(
        fileData: bytes,
      );
      final extracted = await BackupFileService().extractArchive(archiveBytes);
      // Unencrypted backups deliberately strip API keys (security design
      // — see lib/services/backup/backup_service.dart lines 112-114).
      expect(
        (extracted.encryptedApiKeys ?? '').isEmpty,
        isTrue,
        reason: 'unencrypted backup must not contain API keys',
      );
    });

    for (final authenticated in [false, true]) {
      test(
        'portable live settings round trip account=$authenticated',
        () async {
          final source = authenticated
              ? LocalDataIdentity.authenticated('settings-source')
              : const LocalDataIdentity.guest();
          final destination = LocalDataIdentity.authenticated(
            'settings-destination',
          );
          final other = LocalDataIdentity.authenticated('settings-other');
          Future<void> activate(LocalDataIdentity identity) async {
            container.dispose();
            await db.close();
            db = AppDatabase(identity: identity);
            container = ProviderContainer(
              overrides: [
                databaseProvider.overrideWithValue(db),
                syncAuthProvider.overrideWithValue(syncAuth),
                syncServiceProvider.overrideWithValue(syncService),
                localDataPartitionHooksProvider.overrideWithValue(
                  partitionHooks,
                ),
              ],
            );
            container
                .read(localDataIdentityProvider.notifier)
                .setForTesting(identity);
            secureStore[SecureDatabaseEncryptionKeyStore()
                    .physicalKeyForTesting(identity)] =
                '12' * 32;
            service = container.read(backupServiceProvider);
          }

          await activate(source);
          await insertTestConversation(db, title: 'portable settings source');
          final values = <String, Object>{
            'helper_chat_naming_enabled': true,
            'helper_chat_naming_model_key': 'provider/naming',
            'helper_transcription_enabled': false,
            'helper_transcription_model_key': 'provider/transcription',
            'helper_playback_enabled': true,
            'helper_playback_model_key': 'provider/playback',
            'web_search_settings_v1': jsonEncode({
              'maxResults': 9,
              'searchContextSize': 'high',
              'showSearchImages': false,
              'showCitations': true,
              'engineOverride': 'exa',
              'localizeSearchQueries': false,
            }),
          };
          final prefs = await SharedPreferences.getInstance();
          Future<void> put(String key, Object value) async {
            if (value is String) await prefs.setString(key, value);
            if (value is bool) await prefs.setBool(key, value);
            if (value is int) await prefs.setInt(key, value);
          }

          for (final entry in values.entries) {
            await put(localDataPreferenceKey(source, entry.key), entry.value);
            await put(
              localDataPreferenceKey(other, entry.key),
              entry.value is String
                  ? 'other-value'
                  : entry.value is bool
                  ? !(entry.value as bool)
                  : 1,
            );
          }
          for (final key in [
            'helper_models_last_synced_at',
            'web_search_settings_last_synced_at',
            'chat_retention_last_synced_at',
          ]) {
            await prefs.setString(
              localDataPreferenceKey(source, key),
              '2026-11-06T12:00:00Z',
            );
          }
          await prefs.setInt(
            localDataPreferenceKey(source, 'chat_retention_last_cleanup'),
            123,
          );
          await prefs.setString('analytics_device_id', 'destination-device');
          await prefs.setInt('app_lock_mode', 2);
          await prefs.setString('api_key_openrouter', 'secret-sentinel');
          final backup = await service.createBackup(
            customPath: tempRoot.path,
            options: const BackupOptions(
              includeApiKeys: false,
              includeAttachments: false,
            ),
          );
          expect(backup.success, isTrue, reason: backup.error);
          final archive = await BackupEncryptionService().extractBackupData(
            fileData: await File(backup.filePath!).readAsBytes(),
          );
          final extracted = await BackupFileService().extractArchive(archive);
          expect(
            extracted.preferences,
            containsPair('helper_chat_naming_enabled', true),
          );
          for (final entry in values.entries) {
            expect(
              extracted.preferences[entry.key],
              entry.value,
              reason: entry.key,
            );
          }
          for (final key in [
            'analytics_device_id',
            'app_lock_mode',
            'api_key_openrouter',
            'backup_installation_marker_v1',
            'helper_models_last_synced_at',
            'web_search_settings_last_synced_at',
            'chat_retention_last_synced_at',
            'chat_retention_last_cleanup',
          ]) {
            expect(extracted.preferences, isNot(contains(key)));
          }
          final otherBefore = {
            for (final key in values.keys)
              key: prefs.get(localDataPreferenceKey(other, key)),
          };
          await activate(destination);
          for (final key in values.keys) {
            expect(prefs.get(localDataPreferenceKey(destination, key)), isNull);
          }
          final restored = await service.restoreFromFile(
            filePath: backup.filePath!,
          );
          expect(restored.success, isTrue, reason: restored.error);
          for (final entry in values.entries) {
            expect(
              prefs.get(localDataPreferenceKey(destination, entry.key)),
              entry.value,
              reason: entry.key,
            );
            expect(
              prefs.get(localDataPreferenceKey(other, entry.key)),
              otherBefore[entry.key],
            );
          }
          expect(prefs.getString('analytics_device_id'), 'destination-device');
          expect(prefs.getInt('app_lock_mode'), 2);
          expect(prefs.getString('api_key_openrouter'), 'secret-sentinel');
        },
      );
    }

    test('portable backup excludes the analytics device identity', () async {
      final preferences = await SharedPreferences.getInstance();
      await preferences.setString('analytics_device_id', 'source-device');
      await preferences.setBool('analytics_enabled', false);
      final backup = await service.createBackup(
        customPath: tempRoot.path,
        options: const BackupOptions(
          includeApiKeys: false,
          includeAttachments: false,
          includeSettings: true,
        ),
      );
      expect(backup.success, isTrue, reason: backup.error);
      final archive = await BackupEncryptionService().extractBackupData(
        fileData: await File(backup.filePath!).readAsBytes(),
      );
      final extracted = await BackupFileService().extractArchive(archive);
      expect(extracted.preferences, isNot(contains('analytics_device_id')));
      expect(extracted.preferences['analytics_enabled'], false);
      expect(preferences.getString('analytics_device_id'), 'source-device');
    });

    // The source answers live in SharedPreferences and each destination in a
    // separate store, so only the archive carries a choice between them.
    Future<(Map<String, dynamic>, RestoreResult)> reportingRoundTrip(
      Map<String, Object> source,
      _FailingBackupPreferenceStore destination, {
      bool includeSettings = true,
      BackupProgressCallback? onProgress,
    }) async {
      final preferences = await SharedPreferences.getInstance();
      for (final entry in source.entries) {
        await preferences.setBool(entry.key, entry.value as bool);
      }
      await preferences.setString('analytics_device_id', 'source-device');
      Map<String, Object?> sourceValues() => {
        for (final key in preferences.getKeys()) key: preferences.get(key),
      };
      final backup = await service.createBackup(
        customPath: tempRoot.path,
        options: BackupOptions(
          includeApiKeys: false,
          includeAttachments: false,
          includeSettings: includeSettings,
        ),
      );
      expect(backup.success, isTrue, reason: backup.error);
      final archive = await BackupEncryptionService().extractBackupData(
        fileData: await File(backup.filePath!).readAsBytes(),
      );
      final extracted = await BackupFileService().extractArchive(archive);
      final sourceBefore = sourceValues();
      container.dispose();
      container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          syncAuthProvider.overrideWithValue(syncAuth),
          syncServiceProvider.overrideWithValue(syncService),
          localDataPartitionHooksProvider.overrideWithValue(partitionHooks),
          backupServiceProvider.overrideWith(
            (ref) => BackupService(ref, preferenceStore: destination),
          ),
        ],
      );
      service = container.read(backupServiceProvider);
      final restored = await service.restoreFromFile(
        filePath: backup.filePath!,
        onProgress: onProgress,
      );
      await preferences.reload();
      expect(sourceValues(), sourceBefore);
      for (final entry in source.entries) {
        expect(preferences.get(entry.key), entry.value, reason: entry.key);
      }
      expect(
        extracted.preferences.keys,
        isNot(
          anyOf(
            contains('sentry_crash_reporting_enabled'),
            contains('analytics_enabled_unconfirmed'),
            contains('analytics_enabled_explicit'),
            contains('analytics_device_id'),
          ),
        ),
      );
      return (extracted.preferences, restored);
    }

    const crashOnly = 'sentry_crash_reporting_enabled';
    const absent = #absent;
    for (final (name, source, destination, archived, restored) in [
      (
        'yes into no',
        {'analytics_enabled': true},
        {'analytics_enabled': false},
        true,
        false,
      ),
      (
        'absent into no',
        <String, bool>{},
        {'analytics_enabled': false},
        absent,
        false,
      ),
      (
        'no into yes',
        {'analytics_enabled': false},
        {'analytics_enabled': true},
        false,
        false,
      ),
      (
        'absent into yes',
        <String, bool>{},
        {'analytics_enabled': true},
        absent,
        true,
      ),
      ('both empty', <String, bool>{}, <String, bool>{}, absent, absent),
      (
        'yes into empty',
        {'analytics_enabled': true},
        <String, bool>{},
        true,
        true,
      ),
      (
        'yes into an old crash-only no',
        {'analytics_enabled': true},
        {crashOnly: false},
        true,
        false,
      ),
      ('old no into empty', {crashOnly: false}, <String, bool>{}, false, false),
      (
        'old no into yes',
        {crashOnly: false},
        {'analytics_enabled': true},
        false,
        false,
      ),
      (
        'old no with general yes',
        {'analytics_enabled': true, crashOnly: false},
        <String, bool>{},
        false,
        false,
      ),
      ('crash-only yes', {crashOnly: true}, <String, bool>{}, absent, absent),
    ]) {
      test('portable reporting answer: $name', () async {
        final store = _FailingBackupPreferenceStore(
          'unused',
          initialValues: destination,
        );

        final (exported, result) = await reportingRoundTrip(source, store);

        expect(result.success, isTrue, reason: result.error);
        expect(exported.containsKey('analytics_enabled'), archived != absent);
        if (archived != absent) {
          expect(exported['analytics_enabled'], archived);
        }
        expect(
          store.values.containsKey('analytics_enabled'),
          restored != absent,
        );
        if (restored != absent) {
          expect(store.values['analytics_enabled'], restored);
        }
        expect(store.values[crashOnly], destination[crashOnly]);
      });
    }

    test('a refusal queued before the settings write wins', () async {
      final store = _FailingBackupPreferenceStore(
        'unused',
        initialValues: {'analytics_enabled': true},
      );
      Future<void>? refusal;

      final (exported, result) = await reportingRoundTrip(
        {'analytics_enabled': true},
        store,
        onProgress: (progress) {
          if (progress.stage != BackupStage.restoringPreferences ||
              progress.progress != 0.0) {
            return;
          }
          // An earlier serialized preference operation persists a "no" after
          // the restore has started but before its own write runs.
          refusal = ThemePreferenceFormat.serialize(() async {
            await Future<void>.delayed(Duration.zero);
            await store.setBool('analytics_enabled', false);
          });
        },
      );
      await refusal;

      expect(result.success, isTrue, reason: result.error);
      expect(exported['analytics_enabled'], true);
      expect(refusal, isNotNull);
      expect(store.values['analytics_enabled'], false);
    });

    test('data-only restore keeps both reporting answers', () async {
      const destination = {
        'theme_mode': 1,
        'analytics_enabled': false,
        crashOnly: false,
      };
      final store = _FailingBackupPreferenceStore(
        'unused',
        initialValues: destination,
      );

      final (exported, result) = await reportingRoundTrip(
        {'analytics_enabled': true},
        store,
        includeSettings: false,
      );

      expect(result.success, isTrue, reason: result.error);
      expect(exported, isNot(contains('analytics_enabled')));
      expect(store.values, destination);
    });

    for (final (local, incoming) in [(false, true), (true, false)]) {
      test(
        'failed settings write restores reporting $local, not $incoming',
        () async {
          final destination = {'theme_mode': 1, 'analytics_enabled': local};
          // The archive's answer is written before this later key fails.
          final store = _FailingBackupPreferenceStore(
            'backup_encryption_enabled',
            initialValues: destination,
          );

          final (exported, result) = await reportingRoundTrip({
            'analytics_enabled': incoming,
            'backup_encryption_enabled': true,
          }, store);

          expect(exported['analytics_enabled'], incoming);
          expect(result.success, isFalse);
          expect(result.errorType, BackupErrorType.fileAccessDenied);
          expect(store.values, destination);
        },
      );
    }

    // What a fresh launch reads from the backing store, written out here so
    // the check does not depend on the code under test or an in-memory answer.
    const guard = 'analytics_enabled_unconfirmed';
    const explicit = 'analytics_enabled_explicit';
    bool? launchReportingAnswer(Map<String, Object?> values) {
      final guarded = values[guard];
      if (values['analytics_enabled'] == false ||
          guarded == false ||
          values[crashOnly] == false) {
        return false;
      }
      return guarded == null && values[explicit] == true
          ? values['analytics_enabled'] as bool?
          : null;
    }

    // Combined answer, unacknowledged-yes guard and old crash-only answer, as
    // the consent writer and older builds leave them; the last value is the
    // effective answer.
    final reportingInputs = <(String, Map<String, bool>, bool?)>[
      ('missing', {}, null),
      ('yes', {'analytics_enabled': true, explicit: true}, true),
      ('no', {'analytics_enabled': false}, false),
      ('recorded no', {'analytics_enabled': false, guard: false}, false),
      ('pending over no', {'analytics_enabled': true, guard: false}, false),
      ('pending without stored yes', {guard: true}, null),
      (
        'pending without previous answer',
        {'analytics_enabled': true, guard: true},
        null,
      ),
      ('legacy yes', {crashOnly: true}, null),
      ('legacy no', {'analytics_enabled': true, crashOnly: false}, false),
    ];
    bool? restoredReportingAnswer(bool? source, bool? destination) =>
        source == false || destination == false ? false : destination;

    test('reporting inputs and matrix outcomes match the launch rule', () {
      for (final (name, values, answer) in reportingInputs) {
        expect(launchReportingAnswer(values), answer, reason: name);
      }
      final outcomes = [
        for (final (_, _, source) in reportingInputs)
          for (final (_, _, destination) in reportingInputs)
            restoredReportingAnswer(source, destination),
      ];
      expect(outcomes.where((answer) => answer == false), hasLength(56));
      expect(outcomes.where((answer) => answer == true), hasLength(5));
      expect(outcomes.where((answer) => answer == null), hasLength(20));
    });

    for (final (sourceName, source, sourceAnswer) in reportingInputs) {
      for (final (destinationName, destination, destinationAnswer)
          in reportingInputs) {
        final expected = restoredReportingAnswer(
          sourceAnswer,
          destinationAnswer,
        );
        test(
          'reporting choice $sourceName restored onto $destinationName',
          () async {
            final store = _FailingBackupPreferenceStore(
              'unused',
              initialValues: destination,
            );

            final (exported, result) = await reportingRoundTrip(source, store);

            expect(result.success, isTrue, reason: result.error);
            expect(
              exported.containsKey('analytics_enabled'),
              sourceAnswer != null,
            );
            expect(exported['analytics_enabled'], sourceAnswer);
            expect(launchReportingAnswer(store.values), expected);
            expect(store.values[crashOnly], destination[crashOnly]);
            // The archive carries the compatibility bit, never permission.
            expect(store.values[explicit], destination[explicit]);
            expect(
              store.values[guard],
              sourceAnswer == true && destinationAnswer != false
                  ? isNull
                  : destination[guard],
            );
          },
        );
      }
    }

    test('a pending yes over a refusal saved after staging refuses', () async {
      final store = _FailingBackupPreferenceStore('unused');
      Future<void>? pending;

      final (exported, result) = await reportingRoundTrip(
        {'analytics_enabled': true},
        store,
        onProgress: (progress) {
          if (progress.stage != BackupStage.restoringPreferences ||
              progress.progress != 0.0) {
            return;
          }
          // After staging read no answer, the writer records a refusal in its
          // guard and lands a yes that is never acknowledged.
          pending = ThemePreferenceFormat.serialize(() async {
            await Future<void>.delayed(Duration.zero);
            await store.setBool(guard, false);
            await store.setBool('analytics_enabled', true);
          });
        },
      );
      await pending;

      expect(result.success, isTrue, reason: result.error);
      expect(exported['analytics_enabled'], true);
      expect(pending, isNotNull);
      expect(store.values['analytics_enabled'], false);
      expect(store.values[guard], false);
      expect(launchReportingAnswer(store.values), false);
    });

    test('data-only restore keeps an unacknowledged yes guarded', () async {
      const destination = {'analytics_enabled': true, guard: true};
      final store = _FailingBackupPreferenceStore(
        'unused',
        initialValues: destination,
      );

      final (exported, result) = await reportingRoundTrip(
        {'analytics_enabled': true},
        store,
        includeSettings: false,
      );

      expect(result.success, isTrue, reason: result.error);
      expect(exported, isNot(contains('analytics_enabled')));
      expect(store.values, destination);
      expect(launchReportingAnswer(store.values), isNull);
    });

    for (final (name, guarded, _) in reportingInputs.where(
      (input) => input.$2.containsKey(guard),
    )) {
      test('failed settings write keeps the $name guard', () async {
        final destination = {'theme_mode': 1, ...guarded};
        final store = _FailingBackupPreferenceStore(
          'backup_encryption_enabled',
          initialValues: destination,
        );
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);

        final (exported, result) = await reportingRoundTrip({
          'analytics_enabled': true,
          'backup_encryption_enabled': true,
        }, store);

        expect(exported['analytics_enabled'], true);
        expect(result.success, isFalse);
        expect(result.errorType, BackupErrorType.fileAccessDenied);
        expect(store.values, destination);
        expect(launchReportingAnswer(store.values), isNot(true));
        expect(
          lines.join(),
          contains('event=${LogEvents.backupRestoreFailed.id}'),
        );
      });
    }

    test('a guard that cannot be cleared leaves the yes unanswered', () async {
      final store = _GuardKeepingPreferenceStore(initialValues: {guard: true});
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);

      final (exported, result) = await reportingRoundTrip({
        'analytics_enabled': true,
      }, store);

      expect(result.success, isTrue, reason: result.error);
      expect(exported['analytics_enabled'], true);
      expect(store.values['analytics_enabled'], true);
      expect(store.values[guard], true);
      expect(launchReportingAnswer(store.values), isNull);
      expect(
        lines.join(),
        contains('event=${LogEvents.backupRestoreCleanupDegraded.id}'),
      );
      expect(lines.join(), contains('phase=reporting_guard'));
    });

    test(
      'a restore failing after commit keeps the pending yes guarded',
      () async {
        final store = _FailingBackupPreferenceStore(
          'unused',
          initialValues: {'analytics_enabled': true, guard: true},
        );
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);

        final (exported, result) = await reportingRoundTrip(
          {'analytics_enabled': true},
          store,
          onProgress: (progress) {
            // The last database step after the committed receipt rolls back.
            if (progress.stage == BackupStage.restoringDatabase &&
                progress.progress == 1.0) {
              throw StateError('progress listener failed');
            }
          },
        );

        expect(exported['analytics_enabled'], true);
        expect(result.success, isFalse);
        expect(store.values[guard], true);
        expect(launchReportingAnswer(store.values), isNot(true));
        expect(
          lines.join(),
          contains('event=${LogEvents.backupRestoreFailed.id}'),
        );
      },
    );

    test(
      'portable round trip moves normal settings but keeps destination lock',
      () async {
        final preferences = await SharedPreferences.getInstance();
        await preferences.setInt('theme_mode', 1);
        await preferences.setInt('app_lock_mode', 1);
        await preferences.setString('app_lock_pin_hash', 'source-pin-hash');
        await preferences.setInt('app_lock_pin_length', 4);
        await preferences.setBool('app_lock_on_background', true);
        await preferences.setInt('app_lock_delay', 10);
        await preferences.setBool('app_lock_pin_requires_fresh_setup', false);
        await preferences.setInt(
          'app_lock_pin_setup_activation_previous_mode',
          0,
        );

        final backup = await service.createBackup(
          customPath: tempRoot.path,
          options: const BackupOptions(
            includeApiKeys: false,
            includeAttachments: false,
            includeSettings: true,
          ),
        );
        expect(backup.success, isTrue, reason: backup.error);

        final archive = await BackupEncryptionService().extractBackupData(
          fileData: await File(backup.filePath!).readAsBytes(),
        );
        final extracted = await BackupFileService().extractArchive(archive);
        expect(extracted.preferences['theme_mode_v3'], 'light');
        expect(extracted.preferences.containsKey('theme_mode'), isFalse);
        for (final key in <String>[
          'app_lock_mode',
          'app_lock_pin_hash',
          'app_lock_pin_length',
          'app_lock_on_background',
          'app_lock_delay',
          'app_lock_pin_requires_fresh_setup',
          'app_lock_pin_setup_activation_previous_mode',
        ]) {
          expect(extracted.preferences.containsKey(key), isFalse);
        }

        await preferences.setInt('theme_mode', 2);
        await preferences.setInt('app_lock_mode', 2);
        await preferences.setString(
          'app_lock_pin_hash',
          'destination-pin-hash',
        );
        await preferences.setInt('app_lock_pin_length', 6);
        await preferences.setBool('app_lock_on_background', false);
        await preferences.setInt('app_lock_delay', 60);
        await preferences.setBool('app_lock_pin_requires_fresh_setup', true);
        await preferences.setInt(
          'app_lock_pin_setup_activation_previous_mode',
          2,
        );

        final restored = await service.restoreFromFile(
          filePath: backup.filePath!,
        );

        expect(restored.success, isTrue, reason: restored.error);
        expect(preferences.getString('theme_mode_v3'), 'light');
        expect(preferences.getInt('theme_mode'), 2);
        expect(preferences.getInt('app_lock_mode'), 2);
        expect(
          preferences.getString('app_lock_pin_hash'),
          'destination-pin-hash',
        );
        expect(preferences.getInt('app_lock_pin_length'), 6);
        expect(preferences.getBool('app_lock_on_background'), isFalse);
        expect(preferences.getInt('app_lock_delay'), 60);
        expect(
          preferences.getBool('app_lock_pin_requires_fresh_setup'),
          isTrue,
        );
        expect(
          preferences.getInt('app_lock_pin_setup_activation_previous_mode'),
          2,
        );
      },
    );

    test(
      'v2 encrypted: writes wrapped backup without raw passphrase',
      () async {
        await seedDatabaseFile();
        secureStore['api_key_openrouter'] = 'fake-sk-test';
        final material = await keyMaterial('pass');

        final r = await service.createBackup(
          keyMaterial: material,
          customPath: tempRoot.path,
        );

        expect(r.success, isTrue, reason: r.error);
        expect(r.filePath, isNotNull);
        expect(r.manifest!.encryption, isNotNull);

        final bytes = await File(r.filePath!).readAsBytes();
        final enc = BackupEncryptionService();
        expect(
          enc.getBackupFileVersion(bytes),
          BackupFileHeader.versionChunkedEncrypted,
        );

        final archiveBytes = await enc.extractBackupData(
          fileData: bytes,
          securityKey: 'pass',
        );
        final extracted = await BackupFileService().extractArchive(
          archiveBytes,
        );
        final apiKeys =
            jsonDecode(extracted.encryptedApiKeys!) as Map<String, dynamic>;
        expect(apiKeys['api_key_openrouter'], 'fake-sk-test');
      },
    );

    test('statistics in manifest reflect the seeded database', () async {
      await seedDatabaseFile();
      await insertTestConversation(db, title: 'a');
      await insertTestConversation(db, title: 'b');
      await insertTestConversation(db, title: 'c');
      final c = await insertTestConversation(db, title: 'd');
      await insertTestMessage(db, conversationId: c.id);
      await insertTestMessage(db, conversationId: c.id);

      final r = await service.createBackup(
        securityKey: null,
        customPath: tempRoot.path,
      );

      expect(r.success, isTrue, reason: r.error);
      expect(r.manifest!.statistics.conversationsCount, 4);
      expect(r.manifest!.statistics.messagesCount, 2);
      expect(r.manifest!.statistics.attachmentsCount, 0);
    });

    test('backup leaves device-local private file rows behind', () async {
      await db.customStatement(
        "INSERT INTO private_file_objects (owner_namespace,object_id,revision,logical_length) VALUES ('guest','object',1,3)",
      );
      await db.customStatement(
        "INSERT INTO private_file_references (owner_namespace,reference_id,owner_kind,entity_id,slot,storage_kind,object_id,revision) VALUES ('guest','ref','attachment','ref','original','private','object',1)",
      );
      await db.customStatement(
        "INSERT INTO private_file_operations (owner_namespace,operation_id,process_nonce,graph_generation,kind,target_object_id,target_revision) VALUES ('guest','op',?,0,'put','object',1)",
        ['a' * 64],
      );
      await db.customStatement(
        "INSERT INTO private_file_leases (owner_namespace,lease_id,operation_id,object_id,revision,process_nonce,graph_generation,kind) VALUES ('guest','lease','op','object',1,?,0,'producer')",
        ['a' * 64],
      );

      final result = await service.createBackup(
        securityKey: null,
        customPath: tempRoot.path,
      );
      expect(result.success, isTrue, reason: result.error);
      final archive = await BackupEncryptionService().extractBackupData(
        fileData: await File(result.filePath!).readAsBytes(),
      );
      final extracted = await BackupFileService().extractArchive(archive);
      final snapshot = File(p.join(tempRoot.path, 'private-snapshot.sqlite'));
      await snapshot.writeAsBytes(extracted.databaseData);
      await AppDatabase.editBackupSnapshot(snapshot, (candidate) async {
        for (final table in [
          'private_file_leases',
          'private_file_operations',
          'private_file_references',
          'private_file_objects',
        ]) {
          expect(
            await candidate.customSelect('SELECT * FROM $table').get(),
            isEmpty,
          );
          expect(
            await db.customSelect('SELECT * FROM $table').get(),
            hasLength(1),
          );
        }
      });
    });

    test('runtime v2 snapshot drops local rows and optional chat files', () async {
      await db.customStatement(
        'INSERT INTO agent_trace_records '
        '(run_id,seq,at,elapsed_ms,kind,bytes,json) '
        "VALUES ('private-run',1,1,0,'toolResult',29,?)",
        ['PRIVATE_TRACE_NOT_IN_BACKUPS'],
      );
      await db.customStatement(
        "INSERT INTO conversations (title) VALUES ('chat')",
      );
      await db.customStatement(
        "INSERT INTO agent_sessions (session_uuid,kind,conversation_id) "
        "VALUES ('11111111-1111-4111-8111-111111111111','chat',1)",
      );
      await db.customStatement(
        "INSERT INTO agent_session_messages "
        "(session_id,seq,role,kind,content_json) "
        "VALUES (1,1,'user','normal','[]')",
      );
      await db.customStatement(
        "INSERT INTO agent_learning_jobs (job_uuid,kind,status,conversation_id) "
        "VALUES ('22222222-2222-4222-8222-222222222222','memoryReview','pending',1)",
      );
      await db.customStatement(
        "INSERT INTO agent_schedule_jobs "
        "(job_uuid,prompt,schedule_expr,schedule_kind,time_zone,conversation_id) "
        "VALUES ('33333333-3333-4333-8333-333333333333','prompt','1h','interval','UTC',1)",
      );
      await db.customStatement(
        "INSERT INTO agent_schedule_occurrences (job_id,due_at,status) "
        "VALUES (1,1,'due')",
      );
      await db.customStatement(
        "INSERT INTO workspace_files "
        "(file_uuid,scope,conversation_id,path,name,kind,size_bytes,storage_path,origin) "
        "VALUES ('44444444-4444-4444-8444-444444444444','chat',1,'a.txt','a.txt','document',1,'stored','user')",
      );
      await db.customStatement(
        "INSERT INTO tasks (task_uuid,title,source_conversation_id) "
        "VALUES ('55555555-5555-4555-8555-555555555555','task',1)",
      );
      await db.customStatement(
        "INSERT INTO app_data_migrations (migration_key,status) "
        "VALUES ('seed','completed')",
      );

      for (final includeConversations in [true, false]) {
        final result = await service.createBackup(
          customPath: tempRoot.path,
          options: BackupOptions(
            includeConversations: includeConversations,
            includeAttachments: false,
            includeApiKeys: false,
            includeSettings: false,
          ),
        );
        expect(result.success, isTrue, reason: result.error);
        final archive = await BackupEncryptionService().extractBackupData(
          fileData: await File(result.filePath!).readAsBytes(),
        );
        final extracted = await BackupFileService().extractArchive(archive);
        final snapshot = File(
          p.join(tempRoot.path, 'v2-snapshot-$includeConversations.sqlite'),
        );
        expect(
          latin1
              .decode(extracted.databaseData)
              .contains('PRIVATE_TRACE_NOT_IN_BACKUPS'),
          isFalse,
        );
        expect(await db.select(db.agentTraceRecords).get(), hasLength(1));
        await snapshot.writeAsBytes(extracted.databaseData);
        await AppDatabase.editBackupSnapshot(snapshot, (candidate) async {
          for (final table in [
            'agent_sessions',
            'agent_session_messages',
            'agent_learning_jobs',
            'agent_schedule_occurrences',
            'agent_trace_records',
          ]) {
            expect(
              await candidate.customSelect('SELECT * FROM $table').get(),
              isEmpty,
              reason: table,
            );
          }
          expect(
            await candidate.customSelect('SELECT * FROM workspace_files').get(),
            includeConversations ? hasLength(1) : isEmpty,
          );
          final task = await candidate
              .customSelect('SELECT source_conversation_id FROM tasks')
              .getSingle();
          expect(
            task.read<int?>('source_conversation_id'),
            includeConversations ? 1 : isNull,
          );
          final job = await candidate
              .customSelect(
                'SELECT conversation_id,paused,paused_reason '
                'FROM agent_schedule_jobs',
              )
              .getSingle();
          expect(
            job.read<int?>('conversation_id'),
            includeConversations ? 1 : isNull,
          );
          expect(job.read<int>('paused'), includeConversations ? 0 : 1);
          expect(
            job.read<String?>('paused_reason'),
            includeConversations ? isNull : 'conversation_deleted',
          );
          expect(
            await candidate
                .customSelect('SELECT * FROM app_data_migrations')
                .get(),
            hasLength(1),
          );
          expect(
            await candidate.customSelect('PRAGMA foreign_key_check').get(),
            isEmpty,
          );
        });
      }
    });

    test(
      'privacy selectors redact only the consistent backup snapshot',
      () async {
        final prompt = await insertTestSystemPrompt(
          db,
          name: 'Private persona',
          content: 'private prompt',
        );
        final conversation = await insertTestConversation(
          db,
          title: 'Private conversation',
        );
        await db.customStatement(
          'UPDATE conversations SET system_prompt_id = ? WHERE id = ?',
          [prompt.id, conversation.id],
        );
        final message = await insertTestMessage(
          db,
          conversationId: conversation.id,
          content: 'private message',
          requestMetadata: '{"private":true}',
        );
        await db.customStatement(
          'INSERT INTO attachments '
          '(message_id, file_path, file_name, type, file_size) '
          "VALUES (?, ?, ?, 'document', 3)",
          [message.id, '/foreign/private.txt', 'private.txt'],
        );
        await db.customStatement(
          'INSERT INTO agent_memories '
          '(memory_uuid, type, title, summary, scope, conversation_id) '
          "VALUES ('private-memory', 'preference', 'Private', "
          "'conversation secret', 'conversation', ?)",
          [conversation.id],
        );

        final result = await service.createBackup(
          customPath: tempRoot.path,
          options: const BackupOptions(
            includeConversations: false,
            includeSystemPrompts: false,
            includeApiKeys: false,
            includeSettings: false,
            includeAttachments: false,
          ),
        );
        expect(result.success, isTrue, reason: result.error);
        expect(result.manifest!.settingsIncluded, isFalse);

        final archive = await BackupEncryptionService().extractBackupData(
          fileData: await File(result.filePath!).readAsBytes(),
        );
        final extracted = await BackupFileService().extractArchive(archive);
        final snapshotFile = File(
          p.join(tempRoot.path, 'privacy-snapshot.sqlite'),
        );
        await snapshotFile.writeAsBytes(extracted.databaseData);
        await AppDatabase.inspectFileReadOnly(snapshotFile, (
          snapshotDatabase,
        ) async {
          expect(
            await snapshotDatabase
                .customSelect('SELECT id FROM conversations')
                .get(),
            isEmpty,
          );
          expect(
            await snapshotDatabase
                .customSelect('SELECT id FROM messages')
                .get(),
            isEmpty,
          );
          expect(
            await snapshotDatabase
                .customSelect('SELECT id FROM attachments')
                .get(),
            isEmpty,
          );
          expect(
            await snapshotDatabase
                .customSelect('SELECT id FROM agent_memories')
                .get(),
            isEmpty,
          );
          expect(
            await snapshotDatabase
                .customSelect(
                  'SELECT id FROM system_prompts WHERE is_built_in = 0',
                )
                .get(),
            isEmpty,
          );
          expect(
            await snapshotDatabase
                .customSelect('PRAGMA foreign_key_check')
                .get(),
            isEmpty,
          );
        });

        expect(
          await (db.select(
            db.conversations,
          )..where((row) => row.id.equals(conversation.id))).getSingle(),
          isNotNull,
        );
        expect(
          (await (db.select(
            db.messages,
          )..where((row) => row.id.equals(message.id))).getSingle()).content,
          'private message',
        );
        expect(
          await db
              .customSelect(
                "SELECT id FROM agent_memories "
                "WHERE memory_uuid = 'private-memory'",
              )
              .get(),
          hasLength(1),
        );
        expect(
          await (db.select(
            db.systemPrompts,
          )..where((row) => row.id.equals(prompt.id))).getSingle(),
          isNotNull,
        );
      },
    );

    test(
      'live and read-only snapshots include committed WAL-backed writes',
      () async {
        container.dispose();
        await db.close();
        final sourceFile = File(p.join(tempRoot.path, 'wal-source.sqlite'));
        db = AppDatabase.forTesting(
          NativeDatabase(
            sourceFile,
            setup: (database) {
              database.execute('PRAGMA journal_mode = WAL');
              database.execute('PRAGMA wal_autocheckpoint = 0');
            },
          ),
          databaseFileOverride: sourceFile,
        );
        await db.customSelect('SELECT 1').getSingle();
        await insertTestConversation(db, title: 'WAL-only conversation');
        expect(File('${sourceFile.path}-wal').existsSync(), isTrue);
        container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(db),
            syncAuthProvider.overrideWithValue(syncAuth),
            syncServiceProvider.overrideWithValue(syncService),
            localDataPartitionHooksProvider.overrideWithValue(partitionHooks),
          ],
        );
        service = container.read(backupServiceProvider);

        final result = await service.createBackup(
          customPath: tempRoot.path,
          options: const BackupOptions(
            includeApiKeys: false,
            includeSettings: false,
            includeAttachments: false,
          ),
        );
        expect(result.success, isTrue, reason: result.error);
        final archive = await BackupEncryptionService().extractBackupData(
          fileData: await File(result.filePath!).readAsBytes(),
        );
        final extracted = await BackupFileService().extractArchive(archive);
        final liveSnapshot = File(
          p.join(tempRoot.path, 'wal-live-snapshot.sqlite'),
        );
        await liveSnapshot.writeAsBytes(extracted.databaseData);
        await AppDatabase.inspectFileReadOnly(liveSnapshot, (
          snapshotDatabase,
        ) async {
          final row = await snapshotDatabase
              .customSelect(
                'SELECT title FROM conversations '
                "WHERE title = 'WAL-only conversation'",
              )
              .getSingle();
          expect(row.read<String>('title'), 'WAL-only conversation');
        });

        final readOnlySnapshot = File(
          p.join(tempRoot.path, 'wal-read-only-snapshot.sqlite'),
        );
        await AppDatabase.createReadOnlyConsistentSnapshot(
          sourceFile,
          readOnlySnapshot,
        );
        await AppDatabase.inspectFileReadOnly(readOnlySnapshot, (
          snapshotDatabase,
        ) async {
          expect(
            await snapshotDatabase
                .customSelect(
                  'SELECT id FROM conversations '
                  "WHERE title = 'WAL-only conversation'",
                )
                .get(),
            hasLength(1),
          );
        });
        expect(
          await db.customSelect('SELECT id FROM conversations').get(),
          hasLength(1),
        );
      },
    );
    test('overlapping backups retain each operation snapshot', () async {
      container.dispose();
      await db.close();
      final coordinatedDatabase = _CoordinatedSnapshotDatabase();
      db = coordinatedDatabase;
      await insertTestConversation(db, title: 'concurrent snapshot');
      container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          syncAuthProvider.overrideWithValue(syncAuth),
          syncServiceProvider.overrideWithValue(syncService),
          localDataPartitionHooksProvider.overrideWithValue(partitionHooks),
        ],
      );
      service = container.read(backupServiceProvider);
      const options = BackupOptions(
        includeApiKeys: false,
        includeSettings: false,
        includeAttachments: false,
      );

      // Composite archive work admits both public facade calls under one
      // actual native ledger owner. Independent requests are checked below.
      await BackupRunLedger().runManualExclusive(
        db.localDataIdentity,
        () async {
          final first = service.createBackup(
            customPath: tempRoot.path,
            options: options,
          );
          await coordinatedDatabase.firstSnapshotReady.future;
          await insertTestConversation(
            db,
            title: 'overlapping snapshot addition',
          );
          final second = service.createBackup(
            customPath: tempRoot.path,
            options: options,
          );
          // The second real SQLite snapshot releases the held first snapshot.
          final results = await Future.wait([first, second]);
          expect(coordinatedDatabase.snapshotCount, 2);
          await _expectBackupSnapshotTitles(
            results,
            tempRoot,
            'concurrent snapshot',
            'overlapping snapshot addition',
          );
          expect(
            results.map((result) => result.filePath).toSet(),
            hasLength(2),
          );
          expect(
            results,
            everyElement(
              isA<BackupResult>().having(
                (result) => result.success,
                'success',
                isTrue,
              ),
            ),
          );
        },
      );
    });

    test('independent backup owner refuses busy work then succeeds after '
        'actual settlement', () async {
      container.dispose();
      await db.close();
      final coordinatedDatabase = _CoordinatedSnapshotDatabase();
      db = coordinatedDatabase;
      await insertTestConversation(db, title: 'exclusive snapshot');
      container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          syncAuthProvider.overrideWithValue(syncAuth),
          syncServiceProvider.overrideWithValue(syncService),
          localDataPartitionHooksProvider.overrideWithValue(partitionHooks),
        ],
      );
      service = container.read(backupServiceProvider);
      final output = await Directory(
        p.join(tempRoot.path, 'owned-archives'),
      ).create();
      const options = BackupOptions(
        includeApiKeys: false,
        includeSettings: false,
        includeAttachments: false,
      );
      final first = service.createBackup(
        customPath: output.path,
        options: options,
      );
      await coordinatedDatabase.firstSnapshotReady.future;
      try {
        await expectLater(
          service.createBackup(customPath: output.path, options: options),
          throwsA(isA<BackupRunLockBusy>()),
        );
        expect(coordinatedDatabase._snapshotCount, 1);
        // The busy owner may have an unpublished staging directory, but no
        // completed archive is visible until snapshot capture has settled.
        expect(
          await output.list().where((entry) => entry is File).toList(),
          isEmpty,
        );
        await insertTestConversation(db, title: 'queued snapshot addition');
      } finally {
        if (!coordinatedDatabase.releaseFirstSnapshot.isCompleted) {
          coordinatedDatabase.releaseFirstSnapshot.complete();
        }
      }
      final firstResult = await first;
      expect(firstResult.success, isTrue, reason: firstResult.error);
      final secondResult = await service.createBackup(
        customPath: output.path,
        options: options,
      );
      expect(secondResult.success, isTrue, reason: secondResult.error);
      expect(coordinatedDatabase._snapshotCount, 2);
      expect(firstResult.filePath, isNot(secondResult.filePath));
      expect(await output.list().toList(), hasLength(2));
      await _expectBackupSnapshotTitles(
        [firstResult, secondResult],
        tempRoot,
        'exclusive snapshot',
        'queued snapshot addition',
      );
      // A new native owner can acquire the account lock after both facades
      // settle. The refused request created no archive or retained lock.
      var reacquired = false;
      await BackupRunLedger().runManualExclusive(
        db.localDataIdentity,
        () async {
          reacquired = true;
        },
      );
      expect(reacquired, isTrue);
    });

    test('plaintext snapshot cleanup failure blocks backup success', () async {
      container.dispose();
      container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          syncAuthProvider.overrideWithValue(syncAuth),
          syncServiceProvider.overrideWithValue(syncService),
          localDataPartitionHooksProvider.overrideWithValue(partitionHooks),
          backupServiceProvider.overrideWith(
            (ref) => BackupService(
              ref,
              temporaryDirectoryDeleter: (_) async {
                throw const FileSystemException('injected cleanup failure');
              },
            ),
          ),
        ],
      );
      service = container.read(backupServiceProvider);
      await insertTestConversation(db, title: 'cleanup must fail closed');

      final result = await service.createBackup(
        customPath: tempRoot.path,
        options: const BackupOptions(
          includeApiKeys: false,
          includeSettings: false,
          includeAttachments: false,
        ),
      );

      expect(result.success, isFalse);
      expect(result.errorType, BackupErrorType.fileAccessDenied);
      expect(result.error, contains('could not be removed securely'));
    });

    test(
      'startup recovery removes a plaintext snapshot left by a crash',
      () async {
        final abandonedRoot = Directory(
          p.join(
            tempRoot.path,
            'tmp',
            'unboundchat_backup',
            'guest',
            'snapshot-crashed',
          ),
        );
        await abandonedRoot.create(recursive: true);
        final plaintext = File(p.join(abandonedRoot.path, 'database.sqlite'));
        await plaintext.writeAsString('decrypted user database');

        await service.recoverPendingRestore();

        expect(await abandonedRoot.parent.exists(), isFalse);
      },
    );

    test('identity change after snapshot blocks backup completion', () async {
      await insertTestConversation(db, title: 'account A only');
      var switched = false;
      final result = await service.createBackup(
        customPath: tempRoot.path,
        options: const BackupOptions(
          includeApiKeys: false,
          includeSettings: false,
          includeAttachments: false,
        ),
        onProgress: (progress) {
          if (!switched &&
              progress.stage == BackupStage.exportingDatabase &&
              progress.progress == 1.0) {
            switched = true;
            container
                .read(localDataIdentityProvider.notifier)
                .setForTesting(LocalDataIdentity.authenticated('account-b'));
          }
        },
      );

      expect(switched, isTrue);
      expect(result.success, isFalse);
      expect(result.errorType, BackupErrorType.databaseError);
      expect(
        await db
            .customSelect(
              "SELECT id FROM conversations WHERE title = 'account A only'",
            )
            .get(),
        hasLength(1),
      );
    });
  });

  group('uploadBackup', () {
    test(
      'happy path: returns cloudFileId and deletes the local file by default',
      () async {
        final f = File(p.join(tempRoot.path, 'happy.bak'));
        await f.writeAsBytes(Uint8List.fromList([0, 1, 2, 3, 4, 5, 6, 7]));

        String? uploadedPath;
        final provider = MockCloudProvider();
        when(() => provider.displayName).thenReturn('Test Drive');
        when(() => provider.type).thenReturn(CloudProviderType.googleDrive);
        when(
          () => provider.uploadBackupFile(
            fileName: any(named: 'fileName'),
            file: any(named: 'file'),
            onProgress: any(named: 'onProgress'),
          ),
        ).thenAnswer((invocation) async {
          uploadedPath = (invocation.namedArguments[#file] as File).path;
          expect(File(uploadedPath!).existsSync(), isTrue);
          return 'cloud-file-123';
        });

        final r = await service.uploadBackup(
          filePath: f.path,
          provider: provider,
        );

        expect(r.success, isTrue);
        expect(r.cloudFileId, 'cloud-file-123');
        expect(r.remoteFileIds, {
          CloudProviderType.googleDrive: 'cloud-file-123',
        });
        expect(uploadedPath, f.path);
        expect(r.filePath, isNull);
        expect(f.existsSync(), isFalse);
      },
    );

    test('deleteLocalAfterUpload=false preserves the local file', () async {
      final f = File(p.join(tempRoot.path, 'preserve.bak'));
      await f.writeAsBytes(Uint8List.fromList([0, 1, 2, 3]));

      final provider = MockCloudProvider();
      when(() => provider.displayName).thenReturn('Test Drive');
      when(() => provider.type).thenReturn(CloudProviderType.googleDrive);
      when(
        () => provider.uploadBackupFile(
          fileName: any(named: 'fileName'),
          file: any(named: 'file'),
          onProgress: any(named: 'onProgress'),
        ),
      ).thenAnswer((_) async => 'cloud-file-456');

      final r = await service.uploadBackup(
        filePath: f.path,
        provider: provider,
        deleteLocalAfterUpload: false,
      );

      expect(r.success, isTrue);
      expect(r.cloudFileId, 'cloud-file-456');
      expect(r.filePath, f.path);
      expect(f.existsSync(), isTrue);
    });

    test(
      'cancellation before dispatch is clean and writes no reconciliation',
      () async {
        final f = File(p.join(tempRoot.path, 'cancel-before-dispatch.bak'));
        await f.writeAsBytes(Uint8List.fromList([1, 2, 3]));
        final provider = MockCloudProvider();
        final cancellationToken = BackupCancellationToken();
        when(() => provider.displayName).thenReturn('Test Drive');
        when(() => provider.type).thenReturn(CloudProviderType.googleDrive);

        final result = await Future.sync(
          () => service.uploadBackup(
            filePath: f.path,
            provider: provider,
            cancellationToken: cancellationToken,
            onProgress: (progress) {
              if (progress.stage == BackupStage.uploading) {
                cancellationToken.cancel();
              }
            },
          ),
        );

        expect(result.success, isFalse);
        expect(result.errorType, BackupErrorType.cancelled);
        expect(
          await service.readUnknownUploadReconciliation(
            CloudProviderType.googleDrive,
          ),
          isNull,
        );
        verifyNever(
          () => provider.uploadBackupFile(
            fileName: any(named: 'fileName'),
            file: any(named: 'file'),
            onProgress: any(named: 'onProgress'),
          ),
        );
      },
    );

    test(
      'cancellation after dispatch is unknown and writes reconciliation',
      () async {
        final f = File(p.join(tempRoot.path, 'cancel-after-dispatch.bak'));
        await f.writeAsBytes(Uint8List.fromList([4, 5, 6, 7]));
        final provider = MockCloudProvider();
        final cancellationToken = BackupCancellationToken();
        final uploadDispatched = Completer<void>();
        final providerResult = Completer<String>();
        when(() => provider.displayName).thenReturn('Test Drive');
        when(() => provider.type).thenReturn(CloudProviderType.googleDrive);
        when(
          () => provider.uploadBackupFile(
            fileName: any(named: 'fileName'),
            file: any(named: 'file'),
            onProgress: any(named: 'onProgress'),
          ),
        ).thenAnswer((_) {
          uploadDispatched.complete();
          return providerResult.future;
        });

        final resultFuture = Future.sync(
          () => service.uploadBackup(
            filePath: f.path,
            provider: provider,
            cancellationToken: cancellationToken,
          ),
        );
        await uploadDispatched.future;
        cancellationToken.cancel();
        providerResult.complete('late-provider-success');
        final result = await resultFuture;

        expect(result.success, isFalse);
        expect(result.errorType, BackupErrorType.cloudUploadOutcomeUnknown);
        expect(result.filePath, f.path);
        expect(f.existsSync(), isTrue);
        final record = await service.readUnknownUploadReconciliation(
          CloudProviderType.googleDrive,
        );
        expect(record, isNotNull);
        expect(record!.fileName, p.basename(f.path));
        expect(record.expectedSizeBytes, 4);
        expect(record.attemptedAt.isUtc, isTrue);
      },
    );

    test(
      'raw provider exception persists reconciliation and keeps local file',
      () async {
        final f = File(p.join(tempRoot.path, 'broken.bak'));
        await f.writeAsBytes(Uint8List.fromList([9]));

        final provider = MockCloudProvider();
        when(() => provider.displayName).thenReturn('Test Drive');
        when(() => provider.type).thenReturn(CloudProviderType.googleDrive);
        when(
          () => provider.uploadBackupFile(
            fileName: any(named: 'fileName'),
            file: any(named: 'file'),
            onProgress: any(named: 'onProgress'),
          ),
        ).thenThrow(Exception('network down'));

        final r = await service.uploadBackup(
          filePath: f.path,
          provider: provider,
        );

        expect(r.success, isFalse);
        expect(r.errorType, BackupErrorType.cloudUploadOutcomeUnknown);
        expect(r.filePath, f.path);
        expect(f.existsSync(), isTrue);
        final record = await service.readUnknownUploadReconciliation(
          CloudProviderType.googleDrive,
        );
        expect(record, isNotNull);
        expect(record!.provider, CloudProviderType.googleDrive);
        expect(record.fileName, p.basename(f.path));
        expect(record.expectedSizeBytes, 1);
        expect(record.attemptedAt.isUtc, isTrue);
        final prefs = await SharedPreferences.getInstance();
        final key = BackupService.unknownUploadReconciliationPreferenceKey(
          const LocalDataIdentity.guest(),
          CloudProviderType.googleDrive,
        );
        final stored =
            jsonDecode(prefs.getString(key)!) as Map<String, dynamic>;
        expect(stored.keys, {
          'provider_type',
          'file_name',
          'expected_size_bytes',
          'attempted_at',
          'sourceSha256',
        });
        expect(stored['sourceSha256'], sha256.convert([9]).toString());
        expect(
          key,
          isNot(
            BackupService.unknownUploadReconciliationPreferenceKey(
              LocalDataIdentity.authenticated('other-account'),
              CloudProviderType.googleDrive,
            ),
          ),
        );
      },
    );

    test('confirmed provider rejection stays cloudUploadFailed', () async {
      final f = File(p.join(tempRoot.path, 'rejected.bak'));
      await f.writeAsBytes(Uint8List.fromList([9]));

      final provider = MockCloudProvider();
      when(() => provider.displayName).thenReturn('Test Drive');
      when(() => provider.type).thenReturn(CloudProviderType.googleDrive);
      when(
        () => provider.uploadBackupFile(
          fileName: any(named: 'fileName'),
          file: any(named: 'file'),
          onProgress: any(named: 'onProgress'),
        ),
      ).thenThrow(
        const BackupException(
          'Upload request was rejected before acceptance',
          BackupErrorType.cloudUploadFailed,
        ),
      );

      final r = await service.uploadBackup(
        filePath: f.path,
        provider: provider,
      );

      expect(r.success, isFalse);
      expect(r.errorType, BackupErrorType.cloudUploadFailed);
      expect(r.filePath, f.path);
      expect(f.existsSync(), isTrue);
    });

    test(
      'missing local file → fileAccessDenied, provider not invoked',
      () async {
        final provider = MockCloudProvider();
        when(() => provider.displayName).thenReturn('Test Drive');

        final r = await service.uploadBackup(
          filePath: p.join(tempRoot.path, 'does-not-exist.bak'),
          provider: provider,
        );

        expect(r.success, isFalse);
        expect(r.errorType, BackupErrorType.fileAccessDenied);
        verifyNever(
          () => provider.uploadBackupFile(
            fileName: any(named: 'fileName'),
            file: any(named: 'file'),
            onProgress: any(named: 'onProgress'),
          ),
        );
      },
    );

    test('multi-remote upload returns a file ID per provider', () async {
      await seedDatabaseFile();
      final material = await keyMaterial('pass');

      final s3 = MockCloudProvider();
      when(() => s3.displayName).thenReturn('S3');
      when(() => s3.type).thenReturn(CloudProviderType.s3);
      when(
        () => s3.uploadBackupFile(
          fileName: any(named: 'fileName'),
          file: any(named: 'file'),
          onProgress: any(named: 'onProgress'),
        ),
      ).thenAnswer((_) async => 's3/key');

      final share = MockCloudProvider();
      when(() => share.displayName).thenReturn('Network Share');
      when(() => share.type).thenReturn(CloudProviderType.networkShare);
      when(
        () => share.uploadBackupFile(
          fileName: any(named: 'fileName'),
          file: any(named: 'file'),
          onProgress: any(named: 'onProgress'),
        ),
      ).thenAnswer((_) async => 'share/path');

      final r = await service.createAndUploadBackupToProviders(
        keyMaterial: material,
        providers: [s3, share],
        customPath: tempRoot.path,
        keepLocal: true,
      );

      expect(r.success, isTrue, reason: r.error);
      expect(r.remoteFileIds, {
        CloudProviderType.s3: 's3/key',
        CloudProviderType.networkShare: 'share/path',
      });
      expect(r.filePath, isNotNull);
      expect(File(r.filePath!).existsSync(), isTrue);
    });

    test(
      'later unknown dominates first confirmed failure and remains typed',
      () async {
        await seedDatabaseFile();
        final material = await keyMaterial('pass');

        final confirmed = MockCloudProvider();
        when(() => confirmed.displayName).thenReturn('Confirmed S3');
        when(() => confirmed.type).thenReturn(CloudProviderType.s3);
        when(
          () => confirmed.uploadBackupFile(
            fileName: any(named: 'fileName'),
            file: any(named: 'file'),
            onProgress: any(named: 'onProgress'),
          ),
        ).thenThrow(
          const BackupException(
            'Upload request was rejected',
            BackupErrorType.cloudUploadFailed,
          ),
        );

        final uncertain = MockCloudProvider();
        when(() => uncertain.displayName).thenReturn('Uncertain Drive');
        when(() => uncertain.type).thenReturn(CloudProviderType.googleDrive);
        when(
          () => uncertain.uploadBackupFile(
            fileName: any(named: 'fileName'),
            file: any(named: 'file'),
            onProgress: any(named: 'onProgress'),
          ),
        ).thenThrow(
          const BackupException(
            'Upload response was not observed',
            BackupErrorType.cloudUploadOutcomeUnknown,
          ),
        );

        final r = await service.createAndUploadBackupToProviders(
          keyMaterial: material,
          providers: [confirmed, uncertain],
          customPath: tempRoot.path,
          keepLocal: true,
        );

        expect(r.success, isFalse);
        expect(r.errorType, BackupErrorType.cloudUploadOutcomeUnknown);
        expect(r.remoteFileIds, isEmpty);
        expect(r.perProviderFailures, hasLength(2));
        expect(
          r.perProviderFailures.map(
            (failure) => (failure.provider, failure.errorType),
          ),
          [
            (CloudProviderType.s3, BackupErrorType.cloudUploadFailed),
            (
              CloudProviderType.googleDrive,
              BackupErrorType.cloudUploadOutcomeUnknown,
            ),
          ],
        );
        expect(
          await service.readUnknownUploadReconciliation(
            CloudProviderType.googleDrive,
          ),
          isNotNull,
        );
        expect(
          await service.readUnknownUploadReconciliation(CloudProviderType.s3),
          isNull,
        );
      },
    );

    group('reconcileUnknownUpload', () {
      const fileName =
          'unboundchat_backup_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa_'
          '20260730_120000_a1b2c3d4.unboundbackup';

      test('lands the one exact-name exact-size remote backup', () async {
        final provider = MockCloudProvider();
        when(() => provider.listBackups()).thenAnswer(
          (_) async => [
            CloudBackupInfo(
              id: 'remote-id',
              fileName: fileName,
              createdAt: DateTime.utc(2026, 7, 30),
              fileSize: 42,
            ),
          ],
        );

        final outcome = await service.reconcileUnknownUpload(
          provider: provider,
          fileName: fileName,
          expectedSizeBytes: 42,
        );

        expect(
          outcome,
          isA<BackupReconcileLanded>().having(
            (result) => result.remoteFileId,
            'remoteFileId',
            'remote-id',
          ),
        );
      });

      test('confirms absence only after a complete empty match', () async {
        final provider = MockCloudProvider();
        when(() => provider.listBackups()).thenAnswer(
          (_) async => [
            CloudBackupInfo(
              id: 'different-id',
              fileName: 'different.unboundbackup',
              createdAt: DateTime.utc(2026, 7, 30),
              fileSize: 42,
            ),
          ],
        );

        final outcome = await service.reconcileUnknownUpload(
          provider: provider,
          fileName: fileName,
          expectedSizeBytes: 42,
        );

        expect(outcome, isA<BackupReconcileConfirmedAbsent>());
      });

      test('listing failure is inconclusive', () async {
        final provider = MockCloudProvider();
        when(() => provider.listBackups()).thenThrow(
          const BackupException(
            'Listing failed',
            BackupErrorType.remoteListOutcomeUnknown,
          ),
        );

        final outcome = await service.reconcileUnknownUpload(
          provider: provider,
          fileName: fileName,
          expectedSizeBytes: 42,
        );

        expect(outcome, isA<BackupReconcileInconclusive>());
      });

      test('pagination-bound listing is bite-proof inconclusive', () async {
        final provider = MockCloudProvider();
        when(() => provider.listBackups()).thenThrow(
          const BackupException(
            'S3 backup listing exceeded the page bound',
            BackupErrorType.remoteListOutcomeUnknown,
          ),
        );

        final outcome = await service.reconcileUnknownUpload(
          provider: provider,
          fileName: fileName,
          expectedSizeBytes: 42,
        );

        expect(
          outcome,
          isA<BackupReconcileInconclusive>(),
          reason: 'a bounded partial listing must never confirm absence',
        );
        expect(outcome, isNot(isA<BackupReconcileConfirmedAbsent>()));
      });

      test('same name with a different size is inconclusive', () async {
        final provider = MockCloudProvider();
        when(() => provider.listBackups()).thenAnswer(
          (_) async => [
            CloudBackupInfo(
              id: 'wrong-size-id',
              fileName: fileName,
              createdAt: DateTime.utc(2026, 7, 30),
              fileSize: 41,
            ),
          ],
        );

        final outcome = await service.reconcileUnknownUpload(
          provider: provider,
          fileName: fileName,
          expectedSizeBytes: 42,
        );

        expect(
          outcome,
          isA<BackupReconcileInconclusive>().having(
            (result) => result.reason,
            'reason',
            contains('size'),
          ),
        );
      });
    });

    group('reconcile-first upload orchestration', () {
      Future<File> leaveUnknownUpload(MockCloudProvider provider) async {
        final file = File(p.join(tempRoot.path, 'unknown-upload.bak'));
        await file.writeAsBytes(Uint8List.fromList([1, 2, 3, 4]));
        when(() => provider.displayName).thenReturn('Test Drive');
        when(() => provider.type).thenReturn(CloudProviderType.googleDrive);
        when(
          () => provider.uploadBackupFile(
            fileName: any(named: 'fileName'),
            file: any(named: 'file'),
            onProgress: any(named: 'onProgress'),
          ),
        ).thenThrow(Exception('response lost'));

        final result = await service.uploadBackup(
          filePath: file.path,
          provider: provider,
        );
        expect(result.errorType, BackupErrorType.cloudUploadOutcomeUnknown);
        expect(file.existsSync(), isTrue);
        return file;
      }

      test(
        'landed is adopted, clears record, and dispatches no new upload',
        () async {
          final provider = MockCloudProvider();
          final file = await leaveUnknownUpload(provider);
          clearInteractions(provider);
          when(() => provider.displayName).thenReturn('Test Drive');
          when(() => provider.type).thenReturn(CloudProviderType.googleDrive);
          when(() => provider.listBackups()).thenAnswer(
            (_) async => [
              CloudBackupInfo(
                id: 'landed-id',
                fileName: p.basename(file.path),
                createdAt: DateTime.utc(2026, 7, 30),
                fileSize: 4,
              ),
            ],
          );
          when(
            () => provider.uploadBackupFile(
              fileName: any(named: 'fileName'),
              file: any(named: 'file'),
              onProgress: any(named: 'onProgress'),
            ),
          ).thenThrow(StateError('a landed upload must not be dispatched'));

          final result = await service.createAndUploadBackupToProviders(
            providers: [provider],
          );

          expect(result.success, isTrue, reason: result.error);
          expect(result.remoteFileIds, {
            CloudProviderType.googleDrive: 'landed-id',
          });
          expect(
            await service.readUnknownUploadReconciliation(
              CloudProviderType.googleDrive,
            ),
            isNull,
          );
          verify(() => provider.listBackups()).called(1);
          verifyNever(
            () => provider.uploadBackupFile(
              fileName: any(named: 'fileName'),
              file: any(named: 'file'),
              onProgress: any(named: 'onProgress'),
            ),
          );
          expect(
            file.existsSync(),
            isTrue,
            reason:
                'the unknown-attempt file stays durable through reconciliation',
          );
        },
      );

      test(
        'adopted success carries the persisted backup content time',
        () async {
          final provider = MockCloudProvider();
          when(() => provider.displayName).thenReturn('Test Drive');
          when(() => provider.type).thenReturn(CloudProviderType.googleDrive);
          final contentCreatedAt = DateTime.utc(2026, 7, 30, 18, 24);
          const fileName = 'adopted-attempt.unboundbackup';
          const expectedSizeBytes = 42;
          final record = BackupUploadReconciliationRecord(
            provider: CloudProviderType.googleDrive,
            fileName: fileName,
            expectedSizeBytes: expectedSizeBytes,
            attemptedAt: contentCreatedAt,
          );
          final preferences = await SharedPreferences.getInstance();
          await preferences.setString(
            BackupService.unknownUploadReconciliationPreferenceKey(
              const LocalDataIdentity.guest(),
              CloudProviderType.googleDrive,
            ),
            jsonEncode(record.toJson()),
          );
          when(() => provider.listBackups()).thenAnswer(
            (_) async => [
              CloudBackupInfo(
                id: 'landed-id',
                fileName: fileName,
                createdAt: contentCreatedAt,
                fileSize: expectedSizeBytes,
              ),
            ],
          );

          final result = await service.createAndUploadBackupToProviders(
            providers: [provider],
          );

          expect(result.success, isTrue, reason: result.error);
          expect(result.filePath, isNull);
          expect(result.backupContentCreatedAt, contentCreatedAt);
          expect(result.remoteFileIds, {
            CloudProviderType.googleDrive: 'landed-id',
          });
        },
      );

      test('confirmed absent clears record and proceeds with upload', () async {
        final provider = MockCloudProvider();
        await leaveUnknownUpload(provider);
        clearInteractions(provider);
        when(() => provider.displayName).thenReturn('Test Drive');
        when(() => provider.type).thenReturn(CloudProviderType.googleDrive);
        when(() => provider.listBackups()).thenAnswer((_) async => const []);
        when(
          () => provider.uploadBackupFile(
            fileName: any(named: 'fileName'),
            file: any(named: 'file'),
            onProgress: any(named: 'onProgress'),
          ),
        ).thenAnswer((_) async => 'new-upload-id');
        await seedDatabaseFile();
        final material = await keyMaterial('pass');

        final result = await service.createAndUploadBackupToProviders(
          keyMaterial: material,
          providers: [provider],
          customPath: tempRoot.path,
          keepLocal: true,
        );

        expect(result.success, isTrue, reason: result.error);
        expect(result.remoteFileIds, {
          CloudProviderType.googleDrive: 'new-upload-id',
        });
        expect(
          await service.readUnknownUploadReconciliation(
            CloudProviderType.googleDrive,
          ),
          isNull,
        );
        verify(() => provider.listBackups()).called(1);
        verify(
          () => provider.uploadBackupFile(
            fileName: any(named: 'fileName'),
            file: any(named: 'file'),
            onProgress: any(named: 'onProgress'),
          ),
        ).called(1);
      });

      test(
        'desktop minute-cycle regression: two inconclusive cycles dispatch zero uploads',
        () async {
          final provider = MockCloudProvider();
          await leaveUnknownUpload(provider);
          clearInteractions(provider);
          when(() => provider.displayName).thenReturn('Test Drive');
          when(() => provider.type).thenReturn(CloudProviderType.googleDrive);
          when(
            () => provider.listBackups(),
          ).thenThrow(Exception('listing unavailable'));
          final emittedLines = <String>[];
          AppLogger.instance.installSessionSink(emittedLines.add);
          addTearDown(AppLogger.instance.clearSessionSink);

          final first = await service.createAndUploadBackupToProviders(
            providers: [provider],
          );
          final second = await service.createAndUploadBackupToProviders(
            providers: [provider],
          );

          expect(first.errorType, BackupErrorType.cloudUploadOutcomeUnknown);
          expect(second.errorType, BackupErrorType.cloudUploadOutcomeUnknown);
          expect(
            await service.readUnknownUploadReconciliation(
              CloudProviderType.googleDrive,
            ),
            isNotNull,
          );
          verify(() => provider.listBackups()).called(2);
          verifyNever(
            () => provider.uploadBackupFile(
              fileName: any(named: 'fileName'),
              file: any(named: 'file'),
              onProgress: any(named: 'onProgress'),
            ),
          );
          expect(
            emittedLines.where(
              (line) => line.contains(
                'event=${LogEvents.backupUploadReconciliationBlocked.id}',
              ),
            ),
            hasLength(2),
          );
        },
      );
    });

    test(
      'multi-remote remote-only upload deletes local file after all uploads',
      () async {
        await seedDatabaseFile();
        final material = await keyMaterial('pass');

        String? localPath;
        final s3 = MockCloudProvider();
        when(() => s3.displayName).thenReturn('S3');
        when(() => s3.type).thenReturn(CloudProviderType.s3);
        when(
          () => s3.uploadBackupFile(
            fileName: any(named: 'fileName'),
            file: any(named: 'file'),
            onProgress: any(named: 'onProgress'),
          ),
        ).thenAnswer((invocation) async {
          final file = invocation.namedArguments[#file] as File;
          localPath = file.path;
          expect(file.existsSync(), isTrue);
          return 's3/key';
        });

        final share = MockCloudProvider();
        when(() => share.displayName).thenReturn('Network Share');
        when(() => share.type).thenReturn(CloudProviderType.networkShare);
        when(
          () => share.uploadBackupFile(
            fileName: any(named: 'fileName'),
            file: any(named: 'file'),
            onProgress: any(named: 'onProgress'),
          ),
        ).thenAnswer((invocation) async {
          final file = invocation.namedArguments[#file] as File;
          expect(file.path, localPath);
          expect(file.existsSync(), isTrue);
          return 'share/path';
        });

        final r = await service.createAndUploadBackupToProviders(
          keyMaterial: material,
          providers: [s3, share],
          customPath: tempRoot.path,
        );

        expect(r.success, isTrue, reason: r.error);
        expect(r.remoteFileIds, {
          CloudProviderType.s3: 's3/key',
          CloudProviderType.networkShare: 'share/path',
        });
        expect(localPath, isNotNull);
        expect(r.filePath, isNull);
        expect(File(localPath!).existsSync(), isFalse);
      },
    );
  });

  group('restoreFromFile', () {
    test('untyped cloud download error stays outcome unknown', () async {
      final provider = MockCloudProvider();
      when(
        () => provider.downloadBackupStream(
          fileId: 'lost-response',
          onProgress: any(named: 'onProgress'),
        ),
      ).thenThrow(StateError('response lost'));

      final result = await service.restoreFromCloud(
        fileId: 'lost-response',
        provider: provider,
      );

      expect(result.success, isFalse);
      expect(result.errorType, BackupErrorType.cloudDownloadOutcomeUnknown);
    });
    // Build a backup archive directly via the file/encryption services
    // so we can exercise restore validation without going through
    // createBackup (which has heavier platform requirements).
    Future<File> buildBackupFile({
      required int schemaVersion,
      int archiveVersion = BackupManifest.currentVersion,
      String? fileName,
      String? securityKey,
      BackupEncryptionKeyMaterial? keyMaterial,
      String encryptedApiKeys = '',
      bool tamperDatabaseChecksum = false,
      Map<String, dynamic> preferences = const {},
      Future<void> Function(AppDatabase database)? seed,
      Map<String, Uint8List> attachments = const {},
      Map<String, Uint8List> projectVaultFiles = const {},
      bool settingsIncluded = true,
    }) async {
      final encService = BackupEncryptionService();
      final fileService = BackupFileService();

      final fixtureFile = File(
        p.join(
          tempRoot.path,
          'restore_fixture_${DateTime.now().microsecondsSinceEpoch}.sqlite',
        ),
      );
      final fixtureDatabase = AppDatabase.forTesting(
        NativeDatabase(fixtureFile),
      );
      await fixtureDatabase.customSelect('SELECT 1').get();
      if (seed != null) await seed(fixtureDatabase);
      await fixtureDatabase.close();
      final dbBytes = await fixtureFile.readAsBytes();
      final realDbChecksum = await fileService.calculateChecksum(dbBytes);

      final manifest = BackupManifest(
        version: archiveVersion,
        appVersion: '1.0.0',
        createdAt: DateTime.now(),
        platform: Platform.operatingSystem,
        schemaVersion: schemaVersion,
        statistics: const BackupStatistics(
          foldersCount: 0,
          systemPromptsCount: 0,
          conversationsCount: 0,
          messagesCount: 0,
          attachmentsCount: 0,
          attachmentsSizeBytes: 0,
        ),
        encryption: keyMaterial != null
            ? encService.createWrappedEncryptionInfo(keyMaterial)
            : securityKey != null
            ? encService.createEncryptionInfo(encService.generateSalt())
            : null,
        checksums: {
          'database': tamperDatabaseChecksum
              ? 'sha256:0000000000000000000000000000000000000000000000000000000000000000'
              : realDbChecksum,
        },
        settingsIncluded: settingsIncluded,
      );
      for (final entry in attachments.entries) {
        manifest.checksums['attachments/${entry.key}'] = await fileService
            .calculateChecksum(entry.value);
      }
      for (final entry in projectVaultFiles.entries) {
        manifest.checksums['project_vaults/${entry.key}'] = await fileService
            .calculateChecksum(entry.value);
      }

      final archive = await fileService.createArchive(
        manifest: manifest,
        databaseData: dbBytes,
        encryptedApiKeys: encryptedApiKeys,
        preferences: preferences,
        attachments: attachments,
        projectVaultFiles: projectVaultFiles,
      );

      final finalBytes = securityKey != null
          ? await encService.createLegacyEncryptedBackupForTesting(
              archiveData: archive,
              securityKey: securityKey,
            )
          : keyMaterial != null
          ? await encService.createWrappedEncryptedBackup(
              archiveData: archive,
              keyMaterial: keyMaterial,
            )
          : encService.createUnencryptedBackup(archiveData: archive);

      final file = File(
        p.join(tempRoot.path, fileName ?? 'restore_v$schemaVersion.bak'),
      );
      await file.writeAsBytes(finalBytes);
      return file;
    }

    group('attachment promises', () {
      const sourceName = 'note.txt';
      const sourcePath = '/old/note.txt';
      const sentinel = 'SENTINEL-DHUHJ';
      final bytes = Uint8List.fromList(utf8.encode(sentinel));

      Future<void> insertAttachment(
        AppDatabase database, {
        required int id,
        required int messageId,
        required String path,
        int? fileSize,
      }) => database.customStatement(
        'INSERT INTO attachments '
        '(id, message_id, file_path, file_name, type, file_size) '
        "VALUES (?, ?, ?, ?, 'document', ?)",
        [id, messageId, path, p.basename(path), fileSize ?? bytes.length],
      );

      Future<File> buildAttachmentBackup(
        int version, {
        bool excluded = false,
        bool includeOrphan = false,
        String? secondPath,
      }) => buildBackupFile(
        schemaVersion: 7,
        archiveVersion: version,
        attachments: {
          if (!excluded) (version == 1 ? sourceName : 'by-id-1'): bytes,
          if (includeOrphan) 'by-id-2': bytes,
        },
        seed: (snapshot) async {
          final conversation = await insertTestConversation(
            snapshot,
            title: 'Source conversation',
          );
          final message = await insertTestMessage(
            snapshot,
            conversationId: conversation.id,
          );
          await insertAttachment(
            snapshot,
            id: 1,
            messageId: message.id,
            path: sourcePath,
          );
          if (secondPath != null) {
            await insertAttachment(
              snapshot,
              id: 2,
              messageId: message.id,
              path: secondPath,
            );
          }
        },
      );

      Future<File> removeAttachmentEntry(
        File intact,
        String key, {
        Uint8List? fallback,
      }) async {
        final encryption = BackupEncryptionService();
        final archive = await encryption.extractBackupData(
          fileData: await intact.readAsBytes(),
        );
        final fileService = BackupFileService();
        final extracted = await fileService.extractArchive(archive);
        await fileService.verifyChecksums(extracted);
        expect(extracted.attachments[key], bytes);

        final zip = ZipDecoder().decodeBytes(archive);
        final altered = Archive();
        for (final entry in zip.files) {
          if (entry.name != 'attachments/$key') altered.addFile(entry);
        }
        if (fallback != null) {
          altered.addFile(
            ArchiveFile('attachments/$sourceName', fallback.length, fallback),
          );
        }
        final damaged = File(p.join(tempRoot.path, 'missing-entry.bak'));
        return damaged.writeAsBytes(
          encryption.createUnencryptedBackup(
            archiveData: Uint8List.fromList(ZipEncoder().encode(altered)),
          ),
        );
      }

      Future<void> expectRejected(
        File backup, {
        bool requireOperationId = true,
      }) async {
        final liveFile = await AppDatabase.getDatabaseFile();
        final localFile = File(p.join(tempRoot.path, 'destination.bin'));
        final localBytes = utf8.encode('$sentinel destination');
        await localFile.writeAsBytes(localBytes);
        final localDb = AppDatabase.forTesting(NativeDatabase(liveFile));
        try {
          final conversation = await insertTestConversation(
            localDb,
            title: 'Destination conversation',
          );
          final message = await insertTestMessage(
            localDb,
            conversationId: conversation.id,
          );
          await insertAttachment(
            localDb,
            id: 9,
            messageId: message.id,
            path: localFile.path,
            fileSize: localBytes.length,
          );
        } finally {
          await localDb.close();
        }
        final appRoot = await AppDirectories.getAppDataDirectory();
        final roots = [
          for (final name in [
            'attachments',
            'project_vaults',
            'agent_workspaces',
          ])
            Directory(p.join(appRoot.path, name)),
        ];
        for (final root in roots) {
          expect(await root.exists(), isFalse);
        }
        final observed = <BackupRestoreCrashPoint>[];
        final restore = container.read(
          Provider(
            (ref) => BackupService(
              ref,
              secureStorage: ref.read(secureStorageProvider),
              afterRestoreCrashPoint: observed.add,
            ),
          ),
        );
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);

        final result = await restore.restoreFromFile(filePath: backup.path);

        expect(result.success, isFalse);
        expect(result.errorType, BackupErrorType.checksumMismatch);
        await AppDatabase.inspectFileReadOnly(liveFile, (destination) async {
          final conversation = await destination
              .customSelect('SELECT title FROM conversations')
              .getSingle();
          expect(
            conversation.read<String>('title'),
            'Destination conversation',
          );
          final attachment = await destination
              .customSelect('SELECT id, file_path, file_name FROM attachments')
              .getSingle();
          expect(attachment.read<int>('id'), 9);
          expect(attachment.read<String>('file_path'), localFile.path);
          expect(attachment.read<String>('file_name'), 'destination.bin');
        });
        expect(await localFile.readAsBytes(), localBytes);
        expect(secureStore['pending_backup_restore_transaction_v1'], isNull);
        expect(pendingRestoreWriteCount, 0);
        expect(observed, isNot(contains(BackupRestoreCrashPoint.prepared)));
        for (final root in roots) {
          expect(await root.exists(), isFalse);
        }

        expect(result.error, 'Backup archive promise mismatch');
        final failure = lines.singleWhere(
          (line) => line.contains('event=backup.restore.failed '),
        );
        final refusalFields = {
          for (final field in RegExp(
            r'\b(event|errorCode|backupErrorType|phase)=([^\s]+)',
          ).allMatches(failure))
            field.group(1): field.group(2),
        };
        expect(refusalFields, {
          'event': 'backup.restore.failed',
          'errorCode': 'backup_checksum_mismatch',
          'backupErrorType': 'checksum_mismatch',
          'phase': 'apply',
        });
        final start = lines.singleWhere(
          (line) =>
              line.contains('event=backup.restore.progress ') &&
              line.contains('phase=started'),
        );
        final operationIdField = RegExp(r'\boperationId=(\d+)\b');
        final operationId = operationIdField.firstMatch(start)?.group(1);
        if (requireOperationId || operationId != null) {
          expect(operationId, isNotNull);
          expect(failure, matches(RegExp(r'\belapsedMs=\d+\b')));
        }
        expect(operationIdField.firstMatch(failure)?.group(1), operationId);
        final captured = lines.join('\n');
        for (final privateValue in [
          sourceName,
          sourcePath,
          p.basename(backup.path),
          p.basename(localFile.path),
          backup.path,
          localFile.path,
          tempRoot.path,
          sentinel,
        ]) {
          expect(captured, isNot(contains(privateValue)));
        }
      }

      Future<void> expectRestored(File backup, {required bool hasBytes}) async {
        final result = await service.restoreFromFile(filePath: backup.path);
        expect(result.success, isTrue, reason: result.error);
        final liveFile = await AppDatabase.getDatabaseFile();
        await AppDatabase.inspectFileReadOnly(liveFile, (restored) async {
          final conversation = await restored
              .customSelect('SELECT title FROM conversations')
              .getSingle();
          expect(conversation.read<String>('title'), 'Source conversation');
          final rows = await restored
              .customSelect('SELECT id, file_path FROM attachments')
              .get();
          expect(rows, hasLength(hasBytes ? 1 : 0));
          if (hasBytes) {
            expect(rows.single.read<int>('id'), 1);
            final attachment = File(rows.single.read<String>('file_path'));
            expect(await attachment.readAsBytes(), bytes);
          }
        });
      }

      for (final version in [2, 3, 4]) {
        test('v$version rejects a missing promised attachment', () async {
          final intact = await buildAttachmentBackup(version);
          await expectRejected(await removeAttachmentEntry(intact, 'by-id-1'));
        });

        test(
          'v$version restores despite an orphan attachment promise',
          () async {
            final intact = await buildAttachmentBackup(
              version,
              includeOrphan: true,
            );
            final backup = await removeAttachmentEntry(intact, 'by-id-2');
            await expectRestored(backup, hasBytes: true);
          },
        );
      }

      test('v5 logs the existing missing attachment refusal', () async {
        final intact = await buildAttachmentBackup(5);
        final backup = await removeAttachmentEntry(intact, 'by-id-1');
        // Master already refuses v5, before operation IDs were added.
        await expectRejected(backup, requireOperationId: false);
      });

      test('v4 rejects a mismatched legacy attachment fallback', () async {
        final intact = await buildAttachmentBackup(4);
        final damaged = await removeAttachmentEntry(
          intact,
          'by-id-1',
          fallback: Uint8List.fromList(utf8.encode('$sentinel different')),
        );
        await expectRejected(damaged);
      });

      test('v4 restores a matching legacy attachment fallback', () async {
        final intact = await buildAttachmentBackup(4);
        final backup = await removeAttachmentEntry(
          intact,
          'by-id-1',
          fallback: bytes,
        );
        await expectRestored(backup, hasBytes: true);
      });

      for (final version in [0]) {
        test('v$version drops a row whose promised entry is missing', () async {
          final intact = await buildAttachmentBackup(version);
          final backup = await removeAttachmentEntry(
            intact,
            version == 1 ? sourceName : 'by-id-1',
          );
          await expectRestored(backup, hasBytes: false);
        });
      }

      test('v1 requires consent to omit a missing promised entry', () async {
        final intact = await buildAttachmentBackup(1);
        final backup = await removeAttachmentEntry(intact, sourceName);
        final liveFile = await AppDatabase.getDatabaseFile();
        final destination = AppDatabase.forTesting(NativeDatabase(liveFile));
        try {
          await insertTestConversation(destination, title: 'Destination chat');
        } finally {
          await destination.close();
        }

        final refused = await service.restoreFromFile(filePath: backup.path);
        expect(refused.success, isFalse);
        expect(refused.errorType, BackupErrorType.corruptedBackup);
        await AppDatabase.inspectFileReadOnly(liveFile, (db) async {
          final row = await db
              .customSelect('SELECT title FROM conversations')
              .getSingle();
          expect(row.read<String>('title'), 'Destination chat');
        });

        final previews = <RestorePartialPreview>[];
        final restored = await service.restoreFromFile(
          filePath: backup.path,
          confirmPartialRestore: (preview) async {
            previews.add(preview);
            return true;
          },
        );
        expect(previews.single.omissions.single.fileName, sourceName);
        expect(restored.success, isTrue, reason: restored.error);
        expect(restored.partialSummary?.omittedAttachmentCount, 1);
        expect(restored.partialSummary?.omittedMissingPayloadCount, 1);
        expect(restored.partialSummary?.restoredAttachmentCount, 0);
        await AppDatabase.inspectFileReadOnly(liveFile, (db) async {
          final chat = await db
              .customSelect('SELECT title FROM conversations')
              .getSingle();
          expect(chat.read<String>('title'), 'Source conversation');
          expect(
            await db.customSelect('SELECT id FROM attachments').get(),
            isEmpty,
          );
        });
      });

      test('v4 restores an intact promised attachment', () async {
        await expectRestored(await buildAttachmentBackup(4), hasBytes: true);
      });

      test('v4 restores when attachments were excluded from capture', () async {
        final backup = await buildAttachmentBackup(4, excluded: true);
        await expectRestored(backup, hasBytes: false);
      });

      test(
        'v4 keeps promised bytes when an unpromised file is absent',
        () async {
          final backup = await buildAttachmentBackup(
            4,
            secondPath: '/old/unavailable.txt',
          );
          await expectRestored(backup, hasBytes: true);
        },
      );
    });

    for (final archiveVersion in [4, BackupManifest.currentVersion]) {
      test(
        'restore v$archiveVersion strips original authority from installed history',
        () async {
          const original =
              '{"hermesTransferBinding":{"grant":"old-install"},"keep":{"x":null},"hermesTransferBinding":null}';
          late int messageId;
          final backup = await buildBackupFile(
            schemaVersion: 7,
            archiveVersion: archiveVersion,
            seed: (fixture) async {
              final conversation = await insertTestConversation(fixture);
              final message = await insertTestMessage(
                fixture,
                conversationId: conversation.id,
                content: 'old portable history',
                syncId: 'old-portable-id',
                requestMetadata: original,
              );
              messageId = message.id;
              final hermes = DriftHermesMessengerRepository(fixture);
              final chat = await hermes.bindChannel(
                gatewayId: 'old-gateway',
                localDeviceId: 'old-device',
                channelId: 'old-channel',
                displayName: 'Old Hermes',
              );
              await hermes.queueText(
                conversationId: chat.conversationId,
                text: 'Hermes retained',
              );
              await fixture.customStatement(
                'INSERT INTO hermes_media_assets (asset_id,generation,direction,kind,mime_type,display_name,local_name,state,created_at,updated_at) '
                "VALUES ('11111111-1111-4111-8111-111111111111',1,'outbound','document','text/plain','old.txt','11111111-1111-4111-8111-111111111111.uhm','staging',1,1)",
              );
              final channel = await fixture
                  .select(fixture.hermesChannelBindings)
                  .getSingle();
              final binding = await fixture
                  .select(fixture.hermesMessageBindings)
                  .getSingle();
              await fixture
                  .into(fixture.hermesMessageMedia)
                  .insert(
                    HermesMessageMediaCompanion.insert(
                      assetId: '11111111-1111-4111-8111-111111111111',
                      assetGeneration: 1,
                      role: HermesMediaLinkRole.upload,
                      direction: HermesMessageDirection.outbound,
                      channelBindingId: channel.id,
                      messageBindingId: Value(binding.id),
                      mediaActionId: const Value(
                        '22222222-2222-4222-8222-222222222222',
                      ),
                      transferState: HermesMediaTransferState.pending,
                      transferFence: const Value(7),
                      cancelState: HermesMediaCancelState.none,
                      createdAt: DateTime.utc(2026),
                      updatedAt: DateTime.utc(2026),
                    ),
                  );
              await fixture.customStatement(
                'ALTER TABLE hermes_message_media ADD COLUMN original_transfer_authority TEXT',
              );
              await fixture.customStatement(
                "UPDATE hermes_message_media SET original_transfer_authority='old-device'",
              );
              await fixture.customStatement('PRAGMA user_version=62');
            },
          );
          final before = await backup.readAsBytes();
          final result = await service.restoreFromFile(filePath: backup.path);
          expect(result.success, isTrue, reason: result.error);
          expect(await backup.readAsBytes(), before);
          final installed = await AppDatabase.getDatabaseFile();
          await AppDatabase.inspectFileReadOnly(installed, (candidate) async {
            final row = await candidate
                .customSelect(
                  'SELECT id,content,sync_id,request_metadata FROM messages WHERE id = ?',
                  variables: [Variable<int>(messageId)],
                )
                .getSingle();
            expect(row.data, {
              'id': messageId,
              'content': 'old portable history',
              'sync_id': null,
              'request_metadata': '{"keep":{"x":null}}',
            });
            expect(
              await candidate.columnExists(
                'hermes_message_media',
                'original_transfer_authority',
              ),
              isFalse,
            );
            final media = await candidate
                .customSelect(
                  'SELECT transfer_fence,asset_id FROM hermes_message_media',
                )
                .getSingle();
            // Restore quarantines old remote debt and advances its existing fence.
            expect(media.read<int>('transfer_fence'), 8);
            expect(
              media.read<String>('asset_id'),
              '11111111-1111-4111-8111-111111111111',
            );
          });
        },
      );
    }

    test('legacy timestamp-only backup filename remains restorable', () async {
      final backup = await buildBackupFile(
        schemaVersion: 7,
        fileName:
            'unboundchat_backup_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa_'
            '20260724_120000.unboundbackup',
      );

      final result = await service.restoreFromFile(filePath: backup.path);

      expect(result.success, isTrue, reason: result.error);
    });

    test('v39 database backup migrates to current schema during '
        'installation', () async {
      final backup = await buildBackupFile(
        schemaVersion: 7,
        seed: (fixture) async {
          await insertTestConversation(
            fixture,
            title: 'older schema conversation',
          );
          await fixture.customStatement('PRAGMA user_version = 39');
        },
      );

      final result = await service.restoreFromFile(filePath: backup.path);

      expect(result.success, isTrue, reason: result.error);
      final installedFile = await AppDatabase.getDatabaseFile();
      await AppDatabase.inspectFileReadOnly(installedFile, (
        restoredDatabase,
      ) async {
        final version = await restoredDatabase
            .customSelect('PRAGMA user_version')
            .getSingle();
        expect(
          version.read<int>('user_version'),
          AppDatabase.currentSchemaVersion,
        );
        final conversation = await restoredDatabase
            .customSelect(
              "SELECT title FROM conversations "
              "WHERE title = 'older schema conversation'",
            )
            .getSingle();
        expect(conversation.read<String>('title'), 'older schema conversation');
      });
    });

    test('restore quarantines existing Hermes outbox work', () async {
      secureStore['hermes_relay_installation_identity_v1'] =
          '0123456789abcdef0123456789abcdef';
      final material = await keyMaterial('right');
      final backup = await buildBackupFile(
        schemaVersion: 7,
        keyMaterial: material,
        seed: (fixture) async {
          var client = 0;
          final repository = DriftHermesMessengerRepository(
            fixture,
            clientMessageIdGenerator: () => 'restored-client-${++client}',
          );
          final binding = await repository.bindChannel(
            gatewayId: 'restored-gateway',
            localDeviceId: '11111111-1111-4111-8111-111111111111',
            channelId: 'restored-channel',
            displayName: 'Restored helper',
          );
          await repository.applyTopologySnapshot(
            const HermesTopologySnapshot(
              localDeviceId: '11111111-1111-4111-8111-111111111111',
              gateways: [
                HermesTopologyGateway(
                  gatewayId: 'restored-gateway',
                  channels: [
                    HermesTopologyChannel(
                      channelId: 'restored-channel',
                      displayName: 'Restored helper',
                      archived: false,
                      parent: HermesTopologyParent.child('restored-root'),
                    ),
                    HermesTopologyChannel(
                      channelId: 'restored-root',
                      displayName: 'Restored root',
                      archived: false,
                      parent: HermesTopologyParent.root(),
                    ),
                  ],
                ),
              ],
            ),
          );
          await repository.adoptRecipient(
            const HermesRecipientAdoption(
              gatewayId: 'restored-gateway',
              registeredRecipientId: '11111111-1111-4111-8111-111111111111',
              registeredDeviceGeneration:
                  'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
              protocol: HermesRecipientProtocol.version2,
              expectedStoredEpoch: HermesStoredRecipientEpoch(
                recipientId: '11111111-1111-4111-8111-111111111111',
                deviceGeneration: null,
              ),
            ),
          );
          await repository.applyRemoteEventBatch(
            gatewayId: 'restored-gateway',
            nextCursor: 2,
            events: [
              HermesRemoteEvent(
                kind: HermesRemoteEventKind.message,
                channelId: 'restored-channel',
                eventId: 'restored-target-event',
                relayMessageId: 'restored-target-relay',
                sequence: 1,
                direction: HermesMessageDirection.inbound,
                text: 'Restored rich target',
                createdAt: DateTime.utc(2026, 9, 7),
                metadata: const HermesRichEventMetadata(
                  version: 2,
                  textFormat: HermesTextFormat.markdown,
                  reactions: HermesMetadataField<List<HermesReaction>>.present([
                    HermesReaction(
                      actor: HermesReactionActor.hermes,
                      emoji: '✅',
                    ),
                  ]),
                ),
              ),
              HermesRemoteEvent(
                kind: HermesRemoteEventKind.message,
                channelId: 'restored-channel',
                eventId: 'restored-prompt-event',
                relayMessageId: 'restored-prompt-message',
                sequence: 2,
                direction: HermesMessageDirection.inbound,
                text: 'Allow this action?',
                createdAt: DateTime.utc(2026, 9, 7, 0, 0, 1),
                prompt: _backupPrompt(),
              ),
            ],
          );
          final messages = await fixture.select(fixture.messages).get();
          final target = messages.singleWhere(
            (message) => message.content == 'Restored rich target',
          );
          await repository.queueReply(
            conversationId: binding.conversationId,
            targetLocalMessageId: target.id,
            text: 'queued reply delivery is unknown',
          );
          final promptMessage = messages.singleWhere(
            (message) => message.content == 'Allow this action?',
          );
          await repository.preparePromptAnswer(
            target: await repository.loadPromptAnswerTarget(promptMessage.id),
            optionId: 'once',
            deviceId: '11111111-1111-4111-8111-111111111111',
            deviceGeneration: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
          );
          for (final text in const [
            'cancelled delivery is unknown',
            'failed delivery is unknown',
          ]) {
            await repository.queueText(
              conversationId: binding.conversationId,
              text: text,
            );
          }
          final ids = await fixture
              .customSelect('SELECT id FROM hermes_outbox_items ORDER BY id')
              .get();
          for (var index = 0; index < ids.length; index++) {
            await fixture.customStatement(
              'UPDATE hermes_outbox_items '
              'SET state = ?, attempt_fence = ?, next_attempt_at = 2000000000 '
              'WHERE id = ?',
              [
                const ['queued', 'cancelled', 'failed'][index],
                const [1, 4, 9][index],
                ids[index].read<int>('id'),
              ],
            );
          }
          await fixture.customStatement(
            "UPDATE hermes_gateway_accounts SET recovery_state = 'cursorAhead'",
          );
        },
      );

      final result = await service.restoreFromFile(
        filePath: backup.path,
        securityKey: 'right',
      );

      expect(result.success, isTrue, reason: result.error);
      final installedFile = await AppDatabase.getDatabaseFile();
      await AppDatabase.inspectFileReadOnly(installedFile, (
        restoredDatabase,
      ) async {
        final gateway = await restoredDatabase
            .customSelect(
              'SELECT recovery_state, restored_awaiting_recipient '
              'FROM hermes_gateway_accounts',
            )
            .getSingle();
        expect(gateway.read<String>('recovery_state'), 'cursorAhead');
        expect(gateway.read<int>('restored_awaiting_recipient'), 1);
        final linked = await restoredDatabase
            .customSelect(
              'SELECT remote_parent_known, remote_parent_channel_id '
              'FROM hermes_channel_bindings WHERE channel_id = ?',
              variables: [Variable.withString('restored-channel')],
            )
            .getSingle();
        expect(linked.read<int>('remote_parent_known'), 1);
        expect(
          linked.read<String>('remote_parent_channel_id'),
          'restored-root',
        );
        final rows = await restoredDatabase
            .customSelect(
              'SELECT state, attempt_fence, next_attempt_at, reason_code '
              'FROM hermes_outbox_items ORDER BY id',
            )
            .get();
        expect(rows.map((row) => row.read<String>('state')), [
          'needsReview',
          'needsReview',
          'needsReview',
        ]);
        expect(rows.map((row) => row.read<int>('attempt_fence')), [2, 5, 10]);
        expect(
          rows.map((row) => row.readNullable<int>('next_attempt_at')),
          everyElement(isNull),
        );
        expect(
          rows.map((row) => row.read<String>('reason_code')),
          everyElement('restoredDeliveryUnknown'),
        );
        final rich = await restoredDatabase
            .customSelect(
              'SELECT reply_to_relay_message_id, reactions_json '
              'FROM hermes_message_rich_states ORDER BY message_binding_id',
            )
            .get();
        expect(rich, hasLength(2));
        expect(
          rich.map(
            (row) => row.readNullable<String>('reply_to_relay_message_id'),
          ),
          contains('restored-target-relay'),
        );
        expect(
          rich.map((row) => row.readNullable<String>('reactions_json')),
          contains('[{"actor":"hermes","emoji":"✅"}]'),
        );
        final prompt = await restoredDatabase
            .customSelect(
              'SELECT pending_answer_id, pending_attempt_fence, '
              'restore_quarantined FROM hermes_message_prompt_states',
            )
            .getSingle();
        expect(prompt.readNullable<String>('pending_answer_id'), isNotNull);
        expect(prompt.read<int>('pending_attempt_fence'), 2);
        expect(prompt.read<int>('restore_quarantined'), 1);
      });
      final installed = AppDatabase.forTesting(NativeDatabase(installedFile));
      addTearDown(installed.close);
      final restoredRepository = DriftHermesMessengerRepository(installed);
      await restoredRepository.adoptRecipient(
        const HermesRecipientAdoption(
          gatewayId: 'restored-gateway',
          registeredRecipientId: '11111111-1111-4111-8111-111111111111',
          registeredDeviceGeneration: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
          protocol: HermesRecipientProtocol.version2,
          expectedStoredEpoch: HermesStoredRecipientEpoch(
            recipientId: '11111111-1111-4111-8111-111111111111',
            deviceGeneration: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
          ),
        ),
      );
      expect(
        (await installed
                .select(installed.hermesMessagePromptStates)
                .getSingle())
            .restoreQuarantined,
        isTrue,
      );
      expect(
        secureStore['hermes_relay_installation_identity_v1'],
        '0123456789abcdef0123456789abcdef',
      );
    });

    test(
      'encrypted cloud restore quarantines a pending prompt answer',
      () async {
        final material = await keyMaterial('right');
        final backup = await buildBackupFile(
          schemaVersion: 7,
          keyMaterial: material,
          seed: _seedBackupPendingPrompt,
        );
        final provider = MockCloudProvider();
        when(
          () => provider.downloadBackupStream(
            fileId: 'prompt-backup',
            onProgress: any(named: 'onProgress'),
          ),
        ).thenAnswer((_) async => backup.openRead());

        final result = await service.restoreFromCloud(
          fileId: 'prompt-backup',
          provider: provider,
          securityKey: 'right',
        );

        expect(result.success, isTrue, reason: result.error);
        final installedFile = await AppDatabase.getDatabaseFile();
        await AppDatabase.inspectFileReadOnly(installedFile, (restored) async {
          final prompt = await restored
              .customSelect(
                'SELECT pending_answer_id, pending_attempt_fence, '
                'restore_quarantined FROM hermes_message_prompt_states',
              )
              .getSingle();
          expect(prompt.readNullable<String>('pending_answer_id'), isNotNull);
          expect(prompt.read<int>('pending_attempt_fence'), 2);
          expect(prompt.read<int>('restore_quarantined'), 1);
          final linked = await restored
              .customSelect(
                'SELECT remote_parent_known, remote_parent_channel_id '
                'FROM hermes_channel_bindings WHERE channel_id = ?',
                variables: [Variable.withString('restored-channel')],
              )
              .getSingle();
          expect(linked.read<int>('remote_parent_known'), 1);
          expect(
            linked.read<String>('remote_parent_channel_id'),
            'restored-root',
          );
        });
      },
    );

    test('post-download callback error is not a download outcome', () async {
      final backup = await buildBackupFile(schemaVersion: 7);
      final provider = MockCloudProvider();
      when(
        () => provider.downloadBackupStream(
          fileId: 'post-download',
          onProgress: any(named: 'onProgress'),
        ),
      ).thenAnswer((_) async => backup.openRead());

      final result = await service.restoreFromCloud(
        fileId: 'post-download',
        provider: provider,
        onProgress: (progress) {
          if (progress.stage != BackupStage.downloading) {
            throw StateError('restore callback failed');
          }
        },
      );

      expect(result.success, isFalse);
      expect(result.errorType, BackupErrorType.unknown);
    });

    for (final sourceVersion in const [44, 45]) {
      for (final encrypted in const [false, true]) {
        test('restored v$sourceVersion ${encrypted ? 'encrypted' : 'plaintext'} '
            'Hermes work stays quarantined after recipient adoption', () async {
          final material = encrypted ? await keyMaterial('right') : null;
          final useSameRecipient = sourceVersion == 44;
          final backup = await buildBackupFile(
            schemaVersion: 7,
            fileName:
                'hermes_v${sourceVersion}_${encrypted ? 'encrypted' : 'plain'}.bak',
            keyMaterial: material,
            seed: (fixture) async {
              final repository = DriftHermesMessengerRepository(
                fixture,
                clientMessageIdGenerator: () =>
                    'legacy-$sourceVersion-$encrypted',
              );
              final binding = await repository.bindChannel(
                gatewayId: 'legacy-gateway',
                localDeviceId: '11111111-1111-4111-8111-111111111111',
                channelId: 'legacy-channel',
                displayName: 'Legacy helper',
              );
              await repository.queueText(
                conversationId: binding.conversationId,
                text: 'restored legacy delivery',
              );
              await fixture.customStatement(
                'DROP INDEX idx_hermes_history_gap_epoch',
              );
              await fixture.customStatement('DROP TABLE hermes_history_gaps');
              // Restore runs the v45-v48 index steps before v73 adds this.
              await fixture.customStatement(
                'DROP TABLE hermes_message_tombstones',
              );
              for (final column in const [
                'restored_awaiting_recipient',
                'recovery_state',
                'pending_ack_cursor',
                'device_generation',
              ]) {
                await fixture.customStatement(
                  'ALTER TABLE hermes_gateway_accounts DROP COLUMN $column',
                );
              }
              if (sourceVersion == 44) {
                await fixture.customStatement(
                  'DROP INDEX idx_hermes_outbox_delivery',
                );
                await fixture.customStatement(
                  'ALTER TABLE hermes_gateway_accounts '
                  'DROP COLUMN availability',
                );
                await fixture.customStatement(
                  'ALTER TABLE hermes_channel_bindings '
                  'DROP COLUMN availability',
                );
                for (final column in const [
                  'reason_code',
                  'first_attempt_at',
                  'attempt_fence',
                  'state',
                ]) {
                  await fixture.customStatement(
                    'ALTER TABLE hermes_outbox_items DROP COLUMN $column',
                  );
                }
              }
              await fixture.customStatement(
                'PRAGMA user_version = $sourceVersion',
              );
            },
          );

          final result = await service.restoreFromFile(
            filePath: backup.path,
            securityKey: encrypted ? 'right' : null,
          );
          expect(result.success, isTrue, reason: result.error);

          final installedFile = await AppDatabase.getDatabaseFile();
          final installed = AppDatabase.forTesting(
            NativeDatabase(installedFile),
          );
          addTearDown(installed.close);
          final repository = DriftHermesMessengerRepository(
            installed,
            clientMessageIdGenerator: () => 'fresh-$sourceVersion-$encrypted',
          );
          var snapshot = (await repository.loadGatewayRecovery(
            'legacy-gateway',
          ))!;
          expect(snapshot.restoredAwaitingRecipient, isTrue);
          expect(snapshot.deviceGeneration, isNull);
          if (useSameRecipient) {
            snapshot = await repository.adoptRecipient(
              const HermesRecipientAdoption(
                gatewayId: 'legacy-gateway',
                registeredRecipientId: '11111111-1111-4111-8111-111111111111',
                registeredDeviceGeneration:
                    'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
                protocol: HermesRecipientProtocol.version2,
                expectedStoredEpoch: HermesStoredRecipientEpoch(
                  recipientId: '11111111-1111-4111-8111-111111111111',
                  deviceGeneration: null,
                ),
              ),
            );
          } else {
            snapshot = await repository.adoptRecipient(
              const HermesRecipientAdoption(
                gatewayId: 'legacy-gateway',
                registeredRecipientId: '22222222-2222-4222-8222-222222222222',
                registeredDeviceGeneration: null,
                protocol: HermesRecipientProtocol.legacyV1,
                expectedStoredEpoch: HermesStoredRecipientEpoch(
                  recipientId: '11111111-1111-4111-8111-111111111111',
                  deviceGeneration: null,
                ),
              ),
            );
          }
          expect(snapshot.restoredAwaitingRecipient, isFalse);
          await repository.applyTopologySnapshot(
            HermesTopologySnapshot(
              localDeviceId: snapshot.recipientId,
              gateways: const [
                HermesTopologyGateway(
                  gatewayId: 'legacy-gateway',
                  channels: [
                    HermesTopologyChannel(
                      channelId: 'legacy-channel',
                      displayName: 'Legacy helper',
                      archived: false,
                    ),
                  ],
                ),
              ],
            ),
          );
          final conversationId = await repository.findConversationId(
            gatewayId: 'legacy-gateway',
            channelId: 'legacy-channel',
          );
          await repository.queueText(
            conversationId: conversationId!,
            text: 'fresh work after adoption',
          );
          final states = await installed
              .customSelect('SELECT state FROM hermes_outbox_items ORDER BY id')
              .get();
          expect(states.map((row) => row.read<String>('state')), [
            'needsReview',
            'queued',
          ]);
        });
      }
    }

    test('restore then re-adopt keeps delete', () async {
      const recipient = '11111111-1111-4111-8111-111111111111';
      List<HermesRemoteEvent> page() => [
        for (final (sequence, relayId, text) in const [
          (1, 'relay-deleted', 'deleted before backup'),
          (2, 'relay-kept', 'kept body'),
        ])
          HermesRemoteEvent(
            kind: HermesRemoteEventKind.message,
            channelId: 'tombstone-channel',
            eventId: '$relayId-event',
            relayMessageId: relayId,
            sequence: sequence,
            direction: HermesMessageDirection.inbound,
            text: text,
            createdAt: DateTime.utc(2026, 11, 1, 0, 0, sequence),
          ),
      ];
      HermesMessageTombstone? seeded;
      final backup = await buildBackupFile(
        schemaVersion: 7,
        fileName: 'hermes_tombstone.bak',
        seed: (fixture) async {
          final repository = DriftHermesMessengerRepository(fixture);
          await repository.bindChannel(
            gatewayId: 'tombstone-gateway',
            localDeviceId: recipient,
            channelId: 'tombstone-channel',
            displayName: 'Synthetic agent',
          );
          await repository.applyRemoteEventBatch(
            gatewayId: 'tombstone-gateway',
            nextCursor: 2,
            events: page(),
          );
          final deleted =
              await (fixture.select(fixture.hermesMessageBindings)..where(
                    (table) => table.relayMessageId.equals('relay-deleted'),
                  ))
                  .getSingle();
          await MessageRepositoryImpl(
            fixture,
          ).deleteMessage(deleted.localMessageId);
          seeded = await fixture
              .select(fixture.hermesMessageTombstones)
              .getSingle();
          await repository.settleIconAssignments();
        },
      );

      final result = await service.restoreFromFile(filePath: backup.path);
      expect(result.success, isTrue, reason: result.error);

      final installed = AppDatabase.forTesting(
        NativeDatabase(await AppDatabase.getDatabaseFile()),
      );
      addTearDown(installed.close);
      expect(
        await installed.select(installed.hermesMessageTombstones).getSingle(),
        seeded,
      );
      final repository = DriftHermesMessengerRepository(installed);
      addTearDown(repository.settleIconAssignments);
      final adopted = await repository.adoptRecipient(
        const HermesRecipientAdoption(
          gatewayId: 'tombstone-gateway',
          registeredRecipientId: recipient,
          registeredDeviceGeneration: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
          protocol: HermesRecipientProtocol.version2,
          expectedStoredEpoch: HermesStoredRecipientEpoch(
            recipientId: recipient,
            deviceGeneration: null,
          ),
        ),
      );
      expect(adopted.receiveCursor, 0);
      final replayed = await repository.persistNormalRealPage(
        HermesRecoveryRealPage(
          fence: adopted.fence,
          requestedAfterCursor: 0,
          nextCursor: 2,
          events: page(),
        ),
      );

      expect(replayed.receiveCursor, 2);
      expect(
        (await installed.select(installed.messages).get()).map(
          (message) => message.content,
        ),
        ['kept body'],
      );
    });

    test(
      'data-only restore leaves all managed preferences unchanged',
      () async {
        final preferences = await SharedPreferences.getInstance();
        await preferences.setInt('theme_mode', 1);
        await preferences.setBool('analytics_enabled', true);
        final backup = await buildBackupFile(
          schemaVersion: 7,
          settingsIncluded: false,
          preferences: const {'theme_mode': 2, 'analytics_enabled': false},
        );

        final result = await service.restoreFromFile(filePath: backup.path);

        expect(result.success, isTrue, reason: result.error);
        expect(preferences.getInt('theme_mode'), 1);
        expect(preferences.getBool('analytics_enabled'), isTrue);
      },
    );

    test(
      'cancellation before database replacement keeps the old database',
      () async {
        final liveFile = await seedDatabaseFile(
          Uint8List.fromList(List<int>.filled(128, 0x5A)),
        );
        final oldDatabaseBytes = await liveFile.readAsBytes();
        final backup = await buildBackupFile(
          schemaVersion: 7,
          seed: (fixture) =>
              insertTestConversation(fixture, title: 'cancelled replacement'),
        );
        final cancellationToken = RestoreCancellationToken();

        final result = await service.restoreFromFile(
          filePath: backup.path,
          cancellationToken: cancellationToken,
          onProgress: (progress) {
            if (progress.stage == BackupStage.restoringPreferences) {
              cancellationToken.cancel();
            }
          },
        );

        expect(result.success, isFalse);
        expect(result.errorType, BackupErrorType.cancelled);
        expect(await liveFile.readAsBytes(), oldDatabaseBytes);
        expect(await db.customSelect('SELECT 1').get(), hasLength(1));
        expect(secureStore['pending_backup_restore_transaction_v1'], isNull);
        verifyNever(() => syncAuth.setSyncEnabled(false));
      },
    );

    test('database replacement progress is the point of no return', () async {
      final backup = await buildBackupFile(
        schemaVersion: 7,
        seed: (fixture) =>
            insertTestConversation(fixture, title: 'installed replacement'),
      );
      final cancellationToken = RestoreCancellationToken();
      final progress = <BackupProgress>[];

      final result = await service.restoreFromFile(
        filePath: backup.path,
        cancellationToken: cancellationToken,
        onProgress: progress.add,
      );

      expect(result.success, isTrue, reason: result.error);
      final databaseProgress = progress.firstWhere(
        (item) => item.stage == BackupStage.restoringDatabase,
      );
      expect(databaseProgress.cancellable, isFalse);
      expect(cancellationToken.isCancellable, isFalse);
    });

    for (final journalWrite in [6, 7]) {
      test(
        'finalization journal write $journalWrite failure restores the old database',
        () async {
          final logs = <String>[];
          AppLogger.instance.installSessionSink(logs.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          final backup = await buildBackupFile(
            schemaVersion: 7,
            seed: (fixture) =>
                insertTestConversation(fixture, title: 'new conversation'),
          );

          container.dispose();
          await db.close();
          final liveFile = await AppDatabase.getDatabaseFile();
          await liveFile.parent.create(recursive: true);
          final oldDatabase = AppDatabase.forTesting(NativeDatabase(liveFile));
          await insertTestConversation(oldDatabase, title: 'old conversation');
          await oldDatabase.close();
          db = AppDatabase.forTesting(NativeDatabase(liveFile));
          await db.customSelect('SELECT 1').get();
          container = ProviderContainer(
            overrides: [
              databaseProvider.overrideWithValue(db),
              syncAuthProvider.overrideWithValue(syncAuth),
              syncServiceProvider.overrideWithValue(syncService),
              localDataPartitionHooksProvider.overrideWithValue(partitionHooks),
            ],
          );
          service = container.read(backupServiceProvider);
          partitionHooks.onInvalidateAndRebuild = service.recoverPendingRestore;
          failPendingRestoreWriteAt = journalWrite;

          final result = await service.restoreFromFile(filePath: backup.path);

          expect(result.success, isFalse);
          expect(result.errorType, BackupErrorType.databaseError);
          expect(pendingRestoreWriteCount, journalWrite);
          expect(logs.join('\n'), contains('backup.restore.failed'));
          expect(
            logs.join('\n'),
            contains('backup_restore_finalization_failure'),
          );
          expect(
            secureStore['pending_backup_restore_transaction_v1'],
            isNotNull,
          );
          await AppDatabase.inspectFileReadOnly(liveFile, (
            activeDatabase,
          ) async {
            final row = await activeDatabase
                .customSelect(
                  'SELECT title FROM conversations ORDER BY id LIMIT 1',
                )
                .getSingle();
            expect(row.read<String>('title'), 'old conversation');
          });
          expect(
            container.read(localDataPartitionAccessProvider),
            LocalDataPartitionAccess.ready,
          );
        },
      );
    }

    for (final cloud in [false, true]) {
      test(
        'S4 settled restore survives final cleanup failure: cloud=$cloud',
        () async {
          final archive = await buildBackupFile(
            schemaVersion: 7,
            seed: (fixture) =>
                insertTestConversation(fixture, title: 'restored'),
          );
          final lines = <String>[];
          AppLogger.instance.installSessionSink(lines.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          service = container.read(
            Provider(
              (ref) => BackupService(
                ref,
                temporaryDirectoryDeleter: (directory) async {
                  if (p.basename(directory.path).startsWith('decode-') ||
                      p.basename(directory.path).startsWith('download-')) {
                    throw const FileSystemException(
                      'injected final cleanup failure',
                    );
                  }
                  await directory.delete(recursive: true);
                },
              ),
            ),
          );
          late RestoreResult result;
          if (cloud) {
            final provider = MockCloudProvider();
            when(
              () => provider.downloadBackupStream(
                fileId: any(named: 'fileId'),
                onProgress: any(named: 'onProgress'),
              ),
            ).thenAnswer((_) async => archive.openRead());
            result = await service.restoreFromCloud(
              fileId: 'fixture',
              provider: provider,
            );
          } else {
            result = await service.restoreFromFile(filePath: archive.path);
          }
          expect(result.success, isTrue, reason: result.error);
          expect(
            lines.any((line) => line.contains('reason=decoded_payload')),
            isTrue,
          );
          if (cloud) {
            expect(
              lines.any((line) => line.contains('reason=cloud_download')),
              isTrue,
            );
          }
          final installed = await AppDatabase.getDatabaseFile();
          await AppDatabase.inspectFileReadOnly(installed, (database) async {
            final row = await database
                .customSelect('SELECT title FROM conversations LIMIT 1')
                .getSingle();
            expect(row.read<String>('title'), 'restored');
          });
        },
      );
    }

    test(
      'plaintext restore preflight cleanup failure blocks installation',
      () async {
        final backup = await buildBackupFile(
          schemaVersion: 7,
          seed: (fixture) =>
              insertTestConversation(fixture, title: 'archive payload'),
        );
        container.dispose();
        container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(db),
            syncAuthProvider.overrideWithValue(syncAuth),
            syncServiceProvider.overrideWithValue(syncService),
            localDataPartitionHooksProvider.overrideWithValue(partitionHooks),
            backupServiceProvider.overrideWith(
              (ref) => BackupService(
                ref,
                temporaryDirectoryDeleter: (_) async {
                  throw const FileSystemException('injected cleanup failure');
                },
              ),
            ),
          ],
        );
        service = container.read(backupServiceProvider);

        final result = await service.restoreFromFile(filePath: backup.path);

        expect(result.success, isFalse);
        expect(result.errorType, BackupErrorType.fileAccessDenied);
        expect(result.error, contains('could not be removed securely'));
      },
    );

    test(
      'post-install plaintext cleanup failure remains recoverable',
      () async {
        final backup = await buildBackupFile(
          schemaVersion: 7,
          seed: (fixture) =>
              insertTestConversation(fixture, title: 'archive payload'),
        );
        var deleteCalls = 0;
        container.dispose();
        container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(db),
            syncAuthProvider.overrideWithValue(syncAuth),
            syncServiceProvider.overrideWithValue(syncService),
            localDataPartitionHooksProvider.overrideWithValue(partitionHooks),
            backupServiceProvider.overrideWith(
              (ref) => BackupService(
                ref,
                temporaryDirectoryDeleter: (directory) async {
                  deleteCalls++;
                  if (deleteCalls == 2) {
                    throw const FileSystemException('injected cleanup failure');
                  }
                  await directory.delete(recursive: true);
                },
              ),
            ),
          ],
        );
        service = container.read(backupServiceProvider);

        final result = await service.restoreFromFile(filePath: backup.path);

        expect(deleteCalls, 3);
        expect(result.success, isFalse);
        expect(result.errorType, BackupErrorType.databaseError);
        expect(result.error, contains('was installed'));
      },
    );

    test('delayed restore rejects an A to B identity change', () async {
      final liveConversation = await insertTestConversation(
        db,
        title: 'account A live data',
      );
      final backup = await buildBackupFile(
        schemaVersion: 7,
        seed: (fixture) =>
            insertTestConversation(fixture, title: 'archive payload'),
      );
      final download = Completer<Stream<List<int>>>();
      final provider = MockCloudProvider();
      when(
        () => provider.downloadBackupStream(
          fileId: 'delayed',
          onProgress: any(named: 'onProgress'),
        ),
      ).thenAnswer((_) => download.future);

      final restore = service.restoreFromCloud(
        fileId: 'delayed',
        provider: provider,
      );
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(LocalDataIdentity.authenticated('account-b'));
      download.complete(backup.openRead());
      final result = await restore;

      expect(result.success, isFalse);
      expect(result.errorType, BackupErrorType.databaseError);
      expect(
        await (db.select(
          db.conversations,
        )..where((row) => row.id.equals(liveConversation.id))).getSingle(),
        isNotNull,
      );
      verifyNever(() => syncAuth.setSyncEnabled(false));
    });

    test('same-basename attachments restore by ID under active root', () async {
      final firstBytes = Uint8List.fromList([1, 2, 3]);
      final secondBytes = Uint8List.fromList([4, 5, 6]);
      final backup = await buildBackupFile(
        schemaVersion: 7,
        attachments: {'by-id-1': firstBytes, 'by-id-2': secondBytes},
        seed: (fixture) async {
          final conversation = await insertTestConversation(fixture);
          final message = await insertTestMessage(
            fixture,
            conversationId: conversation.id,
          );
          await fixture.customStatement(
            'INSERT INTO attachments '
            '(id, message_id, file_path, file_name, type, file_size) '
            "VALUES (1, ?, '/old/account-a/shared.txt', 'shared.txt', "
            "'document', 3)",
            [message.id],
          );
          await fixture.customStatement(
            'INSERT INTO attachments '
            '(id, message_id, file_path, file_name, type, file_size) '
            "VALUES (2, ?, '/old/account-b/shared.txt', 'shared.txt', "
            "'document', 3)",
            [message.id],
          );
        },
      );

      final result = await service.restoreFromFile(filePath: backup.path);
      expect(result.success, isTrue, reason: result.error);

      final attachmentRoot = await AppDirectories.getAttachmentsDirectory(
        identity: const LocalDataIdentity.guest(),
      );
      final installedFile = await AppDatabase.getDatabaseFile();
      await AppDatabase.inspectFileReadOnly(installedFile, (
        restoredDatabase,
      ) async {
        final rows = await restoredDatabase
            .customSelect(
              'SELECT id, file_path, thumbnail_path '
              'FROM attachments ORDER BY id',
            )
            .get();
        expect(rows, hasLength(2));
        final firstPath = rows[0].read<String>('file_path');
        final secondPath = rows[1].read<String>('file_path');
        expect(p.isWithin(attachmentRoot.path, firstPath), isTrue);
        expect(p.isWithin(attachmentRoot.path, secondPath), isTrue);
        expect(firstPath, isNot(secondPath));
        expect(rows[0].data['thumbnail_path'], isNull);
        expect(rows[1].data['thumbnail_path'], isNull);
        expect(await File(firstPath).readAsBytes(), firstBytes);
        expect(await File(secondPath).readAsBytes(), secondBytes);
      });
    });
    test(
      'Windows-reserved asset names use stable portable fallbacks',
      () async {
        final names = [
          'CON',
          'NUL.txt',
          'COM1',
          'report.',
          r'../../mixed\写真😀.png',
          '${'x' * 300}.pdf',
          '',
          'a\x00b\x1f.txt',
        ];
        final archiveBytes = <String, Uint8List>{
          for (var id = 1; id <= names.length; id++)
            'by-id-$id': Uint8List.fromList([id]),
        };
        final backup = await buildBackupFile(
          schemaVersion: 7,
          attachments: archiveBytes,
          seed: (fixture) async {
            final conversation = await insertTestConversation(fixture);
            final message = await insertTestMessage(
              fixture,
              conversationId: conversation.id,
            );
            for (var index = 0; index < names.length; index++) {
              final id = index + 1;
              await fixture.customStatement(
                'INSERT INTO attachments '
                '(id, message_id, file_path, file_name, type, file_size) '
                "VALUES (?, ?, ?, ?, 'document', 1)",
                [id, message.id, '/legacy/${names[index]}', names[index]],
              );
            }
          },
        );

        final result = await service.restoreFromFile(filePath: backup.path);
        expect(result.success, isTrue, reason: result.error);

        final installedFile = await AppDatabase.getDatabaseFile();
        await AppDatabase.inspectFileReadOnly(installedFile, (
          restoredDatabase,
        ) async {
          final rows = await restoredDatabase
              .customSelect(
                'SELECT id, file_path, file_name FROM attachments ORDER BY id',
              )
              .get();
          expect(rows.map((row) => p.basename(row.read<String>('file_path'))), [
            'attachment-1',
            'attachment-2.txt',
            'attachment-3',
            'attachment-4',
            '写真😀.png',
            '${'x' * 196}.pdf',
            'attachment-7',
            'ab.txt',
          ]);
          for (final row in rows) {
            final id = row.read<int>('id');
            expect(row.read<String>('file_name'), names[id - 1]);
            expect(await File(row.read<String>('file_path')).readAsBytes(), [
              id,
            ]);
          }
        });
      },
    );

    test(
      'foreign absolute attachment path never writes outside active root',
      () async {
        final outsidePath = p.join(
          tempRoot.path,
          'foreign-account',
          'escape.txt',
        );
        final backup = await buildBackupFile(
          schemaVersion: 7,
          attachments: {
            'escape.txt': Uint8List.fromList([9, 8, 7]),
          },
          seed: (fixture) async {
            final conversation = await insertTestConversation(fixture);
            final message = await insertTestMessage(
              fixture,
              conversationId: conversation.id,
            );
            await fixture.customStatement(
              'INSERT INTO attachments '
              '(id, message_id, file_path, file_name, type, file_size, '
              'thumbnail_path) '
              "VALUES (1, ?, ?, '../escape.txt', 'document', 3, ?)",
              [message.id, outsidePath, p.join(tempRoot.path, 'thumb.png')],
            );
          },
        );

        final result = await service.restoreFromFile(filePath: backup.path);
        expect(result.success, isTrue, reason: result.error);
        expect(File(outsidePath).existsSync(), isFalse);
        expect(File(p.join(tempRoot.path, 'thumb.png')).existsSync(), isFalse);

        final attachmentRoot = await AppDirectories.getAttachmentsDirectory(
          identity: const LocalDataIdentity.guest(),
        );
        final installedFile = await AppDatabase.getDatabaseFile();
        await AppDatabase.inspectFileReadOnly(installedFile, (
          restoredDatabase,
        ) async {
          final row = await restoredDatabase
              .customSelect(
                'SELECT file_path, thumbnail_path FROM attachments WHERE id = 1',
              )
              .getSingle();
          final restoredPath = row.read<String>('file_path');
          expect(p.isWithin(attachmentRoot.path, restoredPath), isTrue);
          expect(row.data['thumbnail_path'], isNull);
          expect(await File(restoredPath).readAsBytes(), [9, 8, 7]);
        });
      },
    );

    test(
      'restore drops attachment rows whose archive bytes are absent',
      () async {
        final backup = await buildBackupFile(
          schemaVersion: 7,
          seed: (fixture) async {
            final conversation = await insertTestConversation(fixture);
            final message = await insertTestMessage(
              fixture,
              conversationId: conversation.id,
            );
            await fixture.customStatement(
              'INSERT INTO attachments '
              '(id, message_id, file_path, file_name, type, file_size) '
              "VALUES (1, ?, '/stale/missing.txt', 'missing.txt', "
              "'document', 12)",
              [message.id],
            );
          },
        );

        final result = await service.restoreFromFile(filePath: backup.path);

        expect(result.success, isTrue, reason: result.error);
        final installedFile = await AppDatabase.getDatabaseFile();
        await AppDatabase.inspectFileReadOnly(installedFile, (
          restoredDatabase,
        ) async {
          final rows = await restoredDatabase
              .customSelect('SELECT id FROM attachments')
              .get();
          expect(rows, isEmpty);
        });
      },
    );

    test('project vault rows and bytes rebase under active root', () async {
      final backup = await buildBackupFile(
        schemaVersion: 7,
        projectVaultFiles: {
          'project-old/current/doc.txt': Uint8List.fromList([2, 4]),
          'project-old/revisions/doc-v1.txt': Uint8List.fromList([1, 3]),
        },
        seed: (fixture) async {
          final project = await insertTestProject(fixture);
          await fixture.customStatement(
            'INSERT INTO project_files '
            '(id, project_id, file_path, file_name, kind, file_size) '
            "VALUES (1, ?, '/old/device/project-old/current/doc.txt', "
            "'doc.txt', 'document', 2)",
            [project.id],
          );
          await fixture.customStatement(
            'INSERT INTO project_file_revisions '
            '(id, project_file_id, revision_number, file_path, file_size) '
            "VALUES (1, 1, 1, "
            "'/old/device/project-old/revisions/doc-v1.txt', 2)",
          );
        },
      );

      final result = await service.restoreFromFile(filePath: backup.path);
      expect(result.success, isTrue, reason: result.error);

      final projectRoot = await AppDirectories.getProjectVaultsDirectory(
        identity: const LocalDataIdentity.guest(),
      );
      final installedFile = await AppDatabase.getDatabaseFile();
      await AppDatabase.inspectFileReadOnly(installedFile, (
        restoredDatabase,
      ) async {
        final filePath =
            (await restoredDatabase
                    .customSelect(
                      'SELECT file_path FROM project_files WHERE id = 1',
                    )
                    .getSingle())
                .read<String>('file_path');
        final revisionPath =
            (await restoredDatabase
                    .customSelect(
                      'SELECT file_path FROM project_file_revisions WHERE id = 1',
                    )
                    .getSingle())
                .read<String>('file_path');
        expect(p.isWithin(projectRoot.path, filePath), isTrue);
        expect(p.isWithin(projectRoot.path, revisionPath), isTrue);
        expect(await File(filePath).readAsBytes(), [2, 4]);
        expect(await File(revisionPath).readAsBytes(), [1, 3]);
      });
    });
    test('restore detaches every inherited cloud identity', () async {
      final backup = await buildBackupFile(
        schemaVersion: 7,
        attachments: {
          'by-id-1': Uint8List.fromList([1]),
        },
        seed: (fixture) async {
          final folder = await insertTestFolder(fixture, name: 'synced folder');
          final conversation = await insertTestConversation(
            fixture,
            title: 'synced conversation',
          );
          final message = await insertTestMessage(
            fixture,
            conversationId: conversation.id,
          );
          await fixture.customStatement(
            'UPDATE folders SET sync_id = ?, synced_at = 1, '
            'local_revision = 9, pending_sync = 1 WHERE id = ?',
            ['old-folder', folder.id],
          );
          await fixture.customStatement(
            'UPDATE conversations SET sync_id = ?, synced_at = 1, '
            'local_revision = 8, pending_sync = 1 WHERE id = ?',
            ['old-conversation', conversation.id],
          );
          await fixture.customStatement(
            'UPDATE messages SET sync_id = ?, synced_at = 1, '
            'local_revision = 7, pending_sync = 1 WHERE id = ?',
            ['old-message', message.id],
          );
          await fixture.customStatement(
            'INSERT INTO attachments '
            '(id, message_id, file_path, file_name, type, file_size, sync_id) '
            "VALUES (1, ?, '/old/cloud/file.txt', 'file.txt', 'document', 1, ?)",
            [message.id, 'old-attachment'],
          );
          await fixture.customStatement(
            'INSERT INTO agent_memories '
            '(memory_uuid, type, title, summary, scope, sync_id, '
            'local_revision, pending_sync) '
            "VALUES ('memory-1', 'preference', 'Memory', 'Private', "
            "'global', 'old-memory', 6, 1)",
          );
          await fixture.customStatement(
            'INSERT INTO sync_queue '
            '(entity_type, entity_id, sync_id, operation) '
            "VALUES ('conversation', ?, 'old-queue', 'update')",
            [conversation.id],
          );
          await fixture.customStatement(
            'INSERT INTO sync_state '
            '(entity_type, last_sync_at, last_sync_cursor, sync_enabled) '
            "VALUES ('conversation', 1, 'old-cursor', 1)",
          );
          await fixture.customStatement(
            'INSERT INTO subscription_cache '
            '(user_id, is_pro, plan_id, status) '
            "VALUES ('old-account', 1, 'pro_monthly', 'active')",
          );
          await fixture.customStatement(
            'INSERT INTO connector_accounts '
            '(id, account_uuid, provider, provider_account_id_hash) '
            "VALUES (1, 'connector-1', 'drive', 'old-provider-account')",
          );
          await fixture.customStatement(
            'INSERT INTO connector_sync_cursors '
            '(account_id, provider, item_type, cursor_kind, cursor_token) '
            "VALUES (1, 'drive', 'file', 'page', 'secure-pointer:old')",
          );
        },
      );

      final result = await service.restoreFromFile(filePath: backup.path);
      expect(result.success, isTrue, reason: result.error);

      final installedFile = await AppDatabase.getDatabaseFile();
      final restored = AppDatabase.forTesting(NativeDatabase(installedFile));
      try {
        for (final table in const ['sync_queue', 'sync_state']) {
          expect(
            await restored.customSelect('SELECT id FROM $table').get(),
            isEmpty,
          );
        }
        expect(
          await restored
              .customSelect('SELECT id FROM subscription_cache')
              .get(),
          isEmpty,
        );
        expect(
          await restored
              .customSelect('SELECT id FROM connector_accounts')
              .get(),
          isEmpty,
        );
        for (final table in const [
          'folders',
          'conversations',
          'messages',
          'agent_memories',
        ]) {
          final row = await restored
              .customSelect(
                'SELECT sync_id, local_revision, pending_sync '
                'FROM $table LIMIT 1',
              )
              .getSingle();
          expect(row.data['sync_id'], isNull, reason: table);
          expect(row.read<int>('local_revision'), 0, reason: table);
          expect(row.read<int>('pending_sync'), 0, reason: table);
        }
        final attachment = await restored
            .customSelect('SELECT sync_id, file_path FROM attachments LIMIT 1')
            .getSingle();
        expect(attachment.data['sync_id'], isNull);
        final attachmentPath = attachment.read<String>('file_path');
        expect(attachmentPath, isNot('/old/cloud/file.txt'));
        expect(await File(attachmentPath).readAsBytes(), [1]);

        final initialSyncCount = await SyncQueueManager(
          restored,
        ).enqueueAllForInitialSync();
        expect(initialSyncCount, greaterThanOrEqualTo(3));
        expect(
          await restored
              .customSelect(
                'SELECT id FROM sync_queue WHERE sync_id IS NOT NULL',
              )
              .get(),
          isEmpty,
        );
      } finally {
        await restored.close();
      }
    });

    test('schemaVersion > 7 surfaces incompatibleVersion', () async {
      final f = await buildBackupFile(schemaVersion: 99);

      final r = await service.restoreFromFile(filePath: f.path);

      expect(r.success, isFalse);
      expect(r.errorType, BackupErrorType.incompatibleVersion);
    });

    test('newer database schema asks for an app update', () async {
      await insertTestConversation(db, title: 'live conversation');
      final backup = await buildBackupFile(
        schemaVersion: 7,
        seed: (fixture) async {
          await insertTestConversation(fixture, title: 'newer conversation');
          await fixture.customStatement(
            'PRAGMA user_version = ${AppDatabase.currentSchemaVersion + 1}',
          );
        },
      );

      final result = await service.restoreFromFile(filePath: backup.path);

      expect(result.success, isFalse);
      expect(result.errorType, BackupErrorType.incompatibleVersion);
      final titles = await db
          .customSelect('SELECT title FROM conversations')
          .map((row) => row.read<String>('title'))
          .get();
      expect(titles, ['live conversation']);
    });

    test('newer archive version asks for an app update', () async {
      final f = await buildBackupFile(
        schemaVersion: 8,
        archiveVersion: BackupManifest.currentVersion + 1,
      );
      final result = await service.restoreFromFile(filePath: f.path);
      expect(result.success, isFalse);
      expect(result.errorType, BackupErrorType.incompatibleVersion);
      expect(result.error, contains('Update'));
      expect(result.error, contains('app'));
    });

    test('older version 3 archive still restores', () async {
      final f = await buildBackupFile(schemaVersion: 7, archiveVersion: 3);
      final result = await service.restoreFromFile(filePath: f.path);
      expect(result.success, isTrue, reason: result.error);
    });

    test('wrong security key surfaces invalidSecurityKey', () async {
      final f = await buildBackupFile(schemaVersion: 6, securityKey: 'right');

      final r = await service.restoreFromFile(
        filePath: f.path,
        securityKey: 'wrong',
      );

      expect(r.success, isFalse);
      expect(r.errorType, BackupErrorType.invalidSecurityKey);
    });

    test('wrong v2 passphrase surfaces invalidSecurityKey', () async {
      final f = await buildBackupFile(
        schemaVersion: 6,
        keyMaterial: await keyMaterial('right'),
      );

      final r = await service.restoreFromFile(
        filePath: f.path,
        securityKey: 'wrong',
      );

      expect(r.success, isFalse);
      expect(r.errorType, BackupErrorType.invalidSecurityKey);
    });

    test('v2 passphrase restore succeeds and imports API keys', () async {
      final material = await keyMaterial('right');
      secureStore['api_key_openrouter'] = 'existing-key';
      final f = await buildBackupFile(
        schemaVersion: 6,
        keyMaterial: material,
        encryptedApiKeys: jsonEncode({
          'api_key_openrouter': 'restored-openrouter-key',
          'api_key_openai': 'restored-openai-key',
        }),
      );

      final r = await service.restoreFromFile(
        filePath: f.path,
        securityKey: 'right',
      );

      expect(r.success, isTrue, reason: r.error);
      expect(secureStore['api_key_openrouter'], 'restored-openrouter-key');
      expect(secureStore['api_key_openai'], 'restored-openai-key');
      expect(
        BackupEncryptionService().getBackupFileVersion(await f.readAsBytes()),
        BackupFileHeader.versionWrappedEncrypted,
      );
    });

    test(
      'portable passphrase restore ignores unavailable device key material',
      () async {
        final material = await keyMaterial('right');
        final file = await buildBackupFile(
          schemaVersion: 6,
          keyMaterial: material,
        );
        failSecureReadKey = 'backup_v3_key_material';

        final result = await service.restoreFromFile(
          filePath: file.path,
          securityKey: 'right',
        );

        expect(result.success, isTrue, reason: result.error);
      },
    );

    test('wrapped backup restores with persisted same-device key', () async {
      final material = await keyMaterial('right');
      secureStore['backup_v3_key_material'] = jsonEncode({
        'version': 1,
        'kdf_version': 1,
        'kdf': material.passphraseKdf.name,
        'memory_kib': material.argon2idParameters.memoryKiB,
        'iterations': material.argon2idParameters.iterations,
        'parallelism': material.argon2idParameters.parallelism,
        'key_length': material.argon2idParameters.keyLengthBytes,
        'salt': material.passphraseKdfSalt,
        'passphrase_wrapping_key': material.passphraseWrappingKey,
        'device_wrapping_key': material.deviceWrappingKey,
      });
      final file = await buildBackupFile(
        schemaVersion: 6,
        keyMaterial: material,
      );

      final result = await service.restoreFromFile(filePath: file.path);

      expect(result.success, isTrue, reason: result.error);
    });

    test(
      'unsupported preference keys fail before local state is mutated',
      () async {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString('theme_mode', 'dark');
        final liveFile = await seedDatabaseFile(
          Uint8List.fromList(List<int>.filled(128, 7)),
        );
        final originalLiveBytes = await liveFile.readAsBytes();
        final f = await buildBackupFile(
          schemaVersion: 6,
          preferences: const {
            'theme_mode': 'light',
            'sync_encryption_salt': 'archive-controlled',
          },
        );

        final r = await service.restoreFromFile(filePath: f.path);

        expect(r.success, isFalse);
        expect(r.errorType, BackupErrorType.corruptedBackup);
        expect(prefs.getString('theme_mode'), 'dark');
        expect(await liveFile.readAsBytes(), originalLiveBytes);
        expect(await db.customSelect('SELECT 1').get(), hasLength(1));
      },
    );

    test('an archive carrying the reporting guard changes no answer', () async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('analytics_enabled', true);
      await prefs.setBool('analytics_enabled_unconfirmed', true);
      final f = await buildBackupFile(
        schemaVersion: 6,
        preferences: const {
          'analytics_enabled': true,
          'analytics_enabled_unconfirmed': false,
        },
      );

      final r = await service.restoreFromFile(filePath: f.path);

      expect(r.success, isFalse);
      expect(r.errorType, BackupErrorType.corruptedBackup);
      expect(prefs.getBool('analytics_enabled'), isTrue);
      expect(prefs.getBool('analytics_enabled_unconfirmed'), isTrue);
    });

    for (final destinationId in [null, 'destination-device']) {
      test(
        'legacy restore preserves analytics identity: destination=$destinationId',
        () async {
          final preferences = await SharedPreferences.getInstance();
          if (destinationId != null) {
            await preferences.setString('analytics_device_id', destinationId);
          }
          final file = await buildBackupFile(
            schemaVersion: 6,
            preferences: const {
              'analytics_device_id': 'source-device',
              'analytics_enabled': false,
            },
            seed: (fixture) =>
                insertTestConversation(fixture, title: 'restored'),
          );
          final lines = <String>[];
          AppLogger.instance.installSessionSink(lines.add);
          addTearDown(AppLogger.instance.clearSessionSink);

          final result = await service.restoreFromFile(filePath: file.path);

          expect(result.success, isTrue, reason: result.error);
          expect(preferences.getString('analytics_device_id'), destinationId);
          expect(preferences.getBool('analytics_enabled'), false);
          expect(lines.join(), contains('event=backup.restore.ok'));
          expect(lines.join(), contains('phase=analytics_identity_preserved'));
          expect(lines.join(), isNot(contains('source-device')));
          expect(lines.join(), isNot(contains('destination-device')));
        },
      );
    }

    test(
      'old cross-device archive restores data but not app-lock settings',
      () async {
        final preferences = await SharedPreferences.getInstance();
        await preferences.setInt('theme_mode', 1);
        await preferences.setInt('app_lock_mode', 2);
        await preferences.setString(
          'app_lock_pin_hash',
          'destination-pin-hash',
        );
        await preferences.setInt('app_lock_pin_length', 6);
        await preferences.setBool('app_lock_on_background', false);
        await preferences.setInt('app_lock_delay', 60);
        final file = await buildBackupFile(
          schemaVersion: 6,
          preferences: const {
            'theme_mode': 2,
            'app_lock_mode': 1,
            'app_lock_pin_hash': 'archive-pin-hash',
            'app_lock_pin_length': 4,
            'app_lock_on_background': true,
            'app_lock_delay': 0,
          },
        );

        final result = await service.restoreFromFile(filePath: file.path);

        expect(result.success, isTrue, reason: result.error);
        expect(preferences.getInt('theme_mode'), 1);
        expect(preferences.getString('theme_mode_v3'), 'light');
        expect(preferences.getInt('app_lock_mode'), 2);
        expect(
          preferences.getString('app_lock_pin_hash'),
          'destination-pin-hash',
        );
        expect(preferences.getInt('app_lock_pin_length'), 6);
        expect(preferences.getBool('app_lock_on_background'), isFalse);
        expect(preferences.getInt('app_lock_delay'), 60);
      },
    );

    for (final entry in <String, Object>{
      'helper_chat_naming_model_key': false,
      'helper_chat_naming_enabled': 'true',
      'web_search_settings_v1': 1,
    }.entries) {
      test('live settings reject wrong stored type: ${entry.key}', () async {
        final file = await buildBackupFile(
          schemaVersion: 6,
          preferences: {entry.key: entry.value},
        );
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final result = await service.restoreFromFile(filePath: file.path);
        expect(result.success, isFalse);
        expect(result.errorType, BackupErrorType.corruptedBackup);
        expect((await SharedPreferences.getInstance()).get(entry.key), isNull);
        expect(lines.join(), contains('event=backup.restore.failed'));
        expect(lines.join(), contains('errorCode=backup_corrupted'));
      });
    }

    test('closed news stays closed and does not travel', () async {
      final preferences = await SharedPreferences.getInstance();
      await preferences.setBool(OpenSourceNews.seenKey, true);
      final backup = await service.createBackup(
        customPath: tempRoot.path,
        options: const BackupOptions(
          includeApiKeys: false,
          includeAttachments: false,
          includeSettings: true,
        ),
      );
      expect(backup.success, isTrue, reason: backup.error);
      final archive = await BackupEncryptionService().extractBackupData(
        fileData: await File(backup.filePath!).readAsBytes(),
      );
      final extracted = await BackupFileService().extractArchive(archive);
      expect(extracted.preferences, isNot(contains(OpenSourceNews.seenKey)));

      final file = await buildBackupFile(
        schemaVersion: 6,
        preferences: const {'theme_mode': 1},
      );
      final restored = await service.restoreFromFile(filePath: file.path);
      expect(restored.success, isTrue, reason: restored.error);
      expect(preferences.getBool(OpenSourceNews.seenKey), isTrue);
    });

    test(
      'invalid preference value types fail before local state is mutated',
      () async {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setInt('theme_mode', 2);
        final liveFile = await seedDatabaseFile(
          Uint8List.fromList(List<int>.filled(128, 8)),
        );
        final originalLiveBytes = await liveFile.readAsBytes();
        final f = await buildBackupFile(
          schemaVersion: 6,
          preferences: const {'theme_mode': 'dark'},
        );

        final r = await service.restoreFromFile(filePath: f.path);

        expect(r.success, isFalse);
        expect(r.errorType, BackupErrorType.corruptedBackup);
        expect(prefs.getInt('theme_mode'), 2);
        expect(await liveFile.readAsBytes(), originalLiveBytes);
        expect(await db.customSelect('SELECT 1').get(), hasLength(1));
      },
    );

    test(
      'System backup is readable by the frozen 1.5.141 theme reader',
      () async {
        final dispatcher =
            TestWidgetsFlutterBinding.ensureInitialized().platformDispatcher;
        dispatcher.platformBrightnessTestValue = Brightness.light;
        addTearDown(dispatcher.clearPlatformBrightnessTestValue);
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString('theme_mode_v3', 'system');
        final created = await service.createBackup(
          customPath: tempRoot.path,
          options: const BackupOptions(
            includeApiKeys: false,
            includeAttachments: false,
            includeSettings: true,
          ),
        );
        expect(created.success, isTrue, reason: created.error);
        final archive = await BackupEncryptionService().extractBackupData(
          fileData: await File(created.filePath!).readAsBytes(),
        );
        final extracted = await BackupFileService().extractArchive(archive);
        final theme = Map<String, dynamic>.fromEntries(
          extracted.preferences.entries.where(
            (entry) => {
              'theme_mode_v3',
              'theme_mode',
              'theme_mode_migrated_v2',
            }.contains(entry.key),
          ),
        );
        expect(theme, {
          'theme_mode_v3': 'light',
          'theme_mode': 2,
          'theme_mode_migrated_v2': true,
        });
        expect(theme.entries.every(_v141SupportsThemeEntry), isTrue);
        expect(_v141ThemeFromBackup(theme), 'light');
        expect(
          _v141SupportsThemeEntry(const MapEntry('theme_mode_v3', 'system')),
          isFalse,
        );
        expect(
          () => _v141ThemeFromBackup({'theme_mode_v3': 'system'}),
          throwsFormatException,
        );
      },
    );

    for (final mode in ['light', 'dark', 'system']) {
      test('tagged $mode backup round trip preserves the theme', () async {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setInt('theme_mode', 1);
        await prefs.setBool('theme_mode_migrated_v2', false);
        await prefs.setString('theme_mode_v3', mode);
        final created = await service.createBackup(
          customPath: tempRoot.path,
          options: const BackupOptions(
            includeApiKeys: false,
            includeAttachments: false,
            includeSettings: true,
          ),
        );
        expect(created.success, isTrue, reason: created.error);
        await prefs.setString(
          'theme_mode_v3',
          mode == 'light' ? 'dark' : 'light',
        );
        final restored = await service.restoreFromFile(
          filePath: created.filePath!,
        );
        expect(restored.success, isTrue, reason: restored.error);
        expect(prefs.getString('theme_mode_v3'), mode);
        expect(prefs.getInt('theme_mode'), 1);
        expect(prefs.getBool('theme_mode_migrated_v2'), isFalse);
      });
    }
    for (final migrated in [null, false, true]) {
      test(
        'legacy theme index uses only explicit archive format $migrated',
        () async {
          final prefs = await SharedPreferences.getInstance();
          await prefs.setString('theme_mode_v3', 'dark');
          await prefs.setBool('theme_mode_migrated_v2', true);
          final file = await buildBackupFile(
            schemaVersion: 6,
            preferences: {'theme_mode': 1, 'theme_mode_migrated_v2': ?migrated},
          );
          final restored = await service.restoreFromFile(filePath: file.path);
          expect(restored.success, isTrue, reason: restored.error);
          expect(
            prefs.getString('theme_mode_v3'),
            migrated == false ? 'light' : 'dark',
          );
          expect(prefs.getBool('theme_mode_migrated_v2'), isTrue);
        },
      );
    }

    test('preference mutation failure restores prior managed values', () async {
      final preferenceStore = _FailingBackupPreferenceStore(
        'theme_mode',
        initialValues: const {
          'theme_mode': 1,
          'analytics_enabled': true,
          'unmanaged_key': 'untouched',
        },
      );
      container.dispose();
      container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          syncAuthProvider.overrideWithValue(syncAuth),
          syncServiceProvider.overrideWithValue(syncService),
          localDataPartitionHooksProvider.overrideWithValue(partitionHooks),
          backupServiceProvider.overrideWith(
            (ref) => BackupService(ref, preferenceStore: preferenceStore),
          ),
        ],
      );
      service = container.read(backupServiceProvider);
      final f = await buildBackupFile(
        schemaVersion: 6,
        preferences: const {'theme_mode': 2},
      );

      final r = await service.restoreFromFile(filePath: f.path);

      expect(r.success, isFalse);
      expect(r.errorType, BackupErrorType.fileAccessDenied);
      expect(preferenceStore.values, {
        'theme_mode': 1,
        'analytics_enabled': true,
        'unmanaged_key': 'untouched',
      });
    });

    test(
      'failed old-archive restore never changes the local app lock',
      () async {
        final preferenceStore = _FailingBackupPreferenceStore(
          'theme_mode',
          initialValues: const {
            'theme_mode': 1,
            'app_lock_mode': 2,
            'app_lock_pin_hash': 'destination-pin-hash',
            'app_lock_pin_length': 6,
            'app_lock_on_background': false,
            'app_lock_delay': 60,
          },
        );
        container.dispose();
        container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(db),
            syncAuthProvider.overrideWithValue(syncAuth),
            syncServiceProvider.overrideWithValue(syncService),
            localDataPartitionHooksProvider.overrideWithValue(partitionHooks),
            backupServiceProvider.overrideWith(
              (ref) => BackupService(ref, preferenceStore: preferenceStore),
            ),
          ],
        );
        service = container.read(backupServiceProvider);
        final file = await buildBackupFile(
          schemaVersion: 6,
          preferences: const {
            'theme_mode': 2,
            'app_lock_mode': 1,
            'app_lock_pin_hash': 'archive-pin-hash',
            'app_lock_pin_length': 4,
            'app_lock_on_background': true,
            'app_lock_delay': 0,
          },
        );

        final result = await service.restoreFromFile(filePath: file.path);

        expect(result.success, isFalse);
        expect(result.errorType, BackupErrorType.fileAccessDenied);
        expect(preferenceStore.values, {
          'theme_mode': 1,
          'app_lock_mode': 2,
          'app_lock_pin_hash': 'destination-pin-hash',
          'app_lock_pin_length': 6,
          'app_lock_on_background': false,
          'app_lock_delay': 60,
        });
      },
    );

    test(
      'restore kill window preserves consent key and original database',
      () async {
        final storage = container.read(secureStorageProvider);
        await storage.write('sync_enabled', 'true');
        await storage.write('sync_derived_key', 'synthetic-device-key');
        when(() => syncAuth.isSyncEnabled()).thenAnswer((_) async => true);
        when(() => syncAuth.setSyncEnabled(any())).thenAnswer(
          (call) => storage.write(
            'sync_enabled',
            call.positionalArguments.first.toString(),
          ),
        );
        container.dispose();
        await db.close();
        final liveFile = await AppDatabase.getDatabaseFile();
        await liveFile.parent.create(recursive: true);
        final seed = AppDatabase.forTesting(NativeDatabase(liveFile));
        await insertTestConversation(seed, title: 'Original local database');
        await seed.close();
        Map<String, String>? killedStore;
        Uint8List? killedDatabase;
        db = AppDatabase.forTesting(
          NativeDatabase(liveFile),
          beforeRestoreInstall: () {
            // Capture the durable state at process death, before any finally runs.
            killedStore = Map.of(secureStore);
            killedDatabase = File(
              '${liveFile.path}.restore-rollback',
            ).readAsBytesSync();
            throw const FileSystemException(
              'simulated kill before database swap',
            );
          },
        );
        container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(db),
            syncAuthProvider.overrideWithValue(syncAuth),
            syncServiceProvider.overrideWithValue(syncService),
            localDataPartitionHooksProvider.overrideWithValue(partitionHooks),
          ],
        );
        final backup = await buildBackupFile(schemaVersion: 6);
        final result = await container
            .read(backupServiceProvider)
            .restoreFromFile(filePath: backup.path);
        expect(result.success, isFalse);
        expect(killedStore, isNotNull);
        expect(killedStore!['sync_enabled'], 'true');
        expect(killedStore!['sync_derived_key'], 'synthetic-device-key');
        final killedFile = File(
          p.join(tempRoot.path, 'killed-database.sqlite'),
        );
        await killedFile.writeAsBytes(killedDatabase!);
        final reopened = AppDatabase.forTesting(NativeDatabase(killedFile));
        try {
          expect(
            (await reopened.select(reopened.conversations).get()).single.title,
            'Original local database',
          );
        } finally {
          await reopened.close();
        }
        verify(() => syncService.beginDatabaseRestore()).called(1);
      },
    );

    for (final consent in <String?>['false', 'true', null]) {
      for (final fault in ['none', 'install', 'rebuild']) {
        test(
          'restore preserves consent $consent with fault=$fault',
          () async {
            container.dispose();
            await db.close();
            final liveFile = await AppDatabase.getDatabaseFile();
            await liveFile.parent.create(recursive: true);
            final seed = AppDatabase.forTesting(NativeDatabase(liveFile));
            await insertTestConversation(
              seed,
              title: 'Original local database',
            );
            await seed.close();
            db = AppDatabase.forTesting(
              NativeDatabase(liveFile),
              beforeRestoreInstall: fault == 'install'
                  ? () => throw const FileSystemException('install fault')
                  : null,
            );
            container = ProviderContainer(
              overrides: [
                databaseProvider.overrideWithValue(db),
                syncAuthProvider.overrideWithValue(syncAuth),
                syncServiceProvider.overrideWithValue(syncService),
                localDataPartitionHooksProvider.overrideWithValue(
                  partitionHooks,
                ),
                syncEncryptionProvider.overrideWith(
                  () => SyncEncryptionService(
                    argon2idParameters: const crypto_isolate.Argon2idParameters(
                      memoryKiB: 64,
                      iterations: 1,
                      parallelism: 1,
                    ),
                  ),
                ),
              ],
            );
            if (fault == 'rebuild') {
              var rebuilds = 0;
              partitionHooks.onInvalidateAndRebuild = () async {
                if (++rebuilds == 1) throw StateError('rebuild fault');
              };
            }
            final storage = container.read(secureStorageProvider);
            if (consent != null) await storage.write('sync_enabled', consent);
            when(
              () => syncAuth.isSyncEnabled(),
            ).thenAnswer((_) async => consent == 'true');
            final encryption = container.read(syncEncryptionProvider.notifier);
            await encryption.initializeWithPassphrase(
              'synthetic-restore-passphrase',
              Uint8List(32),
            );
            final keyState = container.read(syncEncryptionProvider);
            expect(keyState.isInitialized, isTrue);
            consentMutations.clear();
            when(() => syncAuth.setSyncEnabled(any())).thenAnswer(
              (call) => storage.write(
                'sync_enabled',
                call.positionalArguments.first.toString(),
              ),
            );
            final cleared = Completer<void>();
            final lines = <String>[];
            AppLogger.instance.installSessionSink((line) {
              lines.add(line);
              if (line.contains('step=persisted_cleared') &&
                  !cleared.isCompleted) {
                cleared.complete();
              }
            });
            addTearDown(AppLogger.instance.clearSessionSink);
            final backup = await buildBackupFile(schemaVersion: 6);
            final result = await container
                .read(backupServiceProvider)
                .restoreFromFile(filePath: backup.path);
            expect(result.success, fault == 'none', reason: result.error);
            expect(await storage.read('sync_enabled'), consent);
            expect(consentMutations, isEmpty);
            verifyNever(() => syncAuth.setSyncEnabled(any()));
            if (fault == 'rebuild') {
              expect(
                identical(container.read(syncEncryptionProvider), keyState),
                isTrue,
              );
              expect(await storage.read('sync_derived_key'), isNotNull);
            } else {
              await cleared.future.timeout(const Duration(minutes: 2));
              expect(encryption.isInitialized, isFalse);
              expect(await storage.read('sync_derived_key'), isNull);
            }
            if (fault != 'none') {
              final reopened = AppDatabase.forTesting(NativeDatabase(liveFile));
              try {
                expect(
                  (await reopened.select(reopened.conversations).get())
                      .single
                      .title,
                  'Original local database',
                );
              } finally {
                await reopened.close();
              }
              expect(
                lines,
                contains(
                  allOf(
                    contains('event=storage.database_replacement.degraded'),
                    contains('recovered=true'),
                  ),
                ),
              );
            }
          },
          timeout: const Timeout(Duration(minutes: 5)),
        );
      }
    }

    test(
      'restore drains active sync and fences a trigger during replacement',
      () async {
        final encryption = MockSyncEncryptionService();
        when(() => encryption.isInitialized).thenReturn(true);
        when(() => syncAuth.isAuthenticated).thenReturn(true);
        final entered = Completer<void>();
        final release = Completer<bool>();
        when(() => syncAuth.bootstrapCiphertextSession()).thenAnswer((_) {
          entered.complete();
          return release.future;
        });
        final client = SupabaseClient('http://localhost', 'synthetic-anon');
        final realSync = SyncService(
          db: db,
          encryption: encryption,
          auth: syncAuth,
          queueManager: SyncQueueManager(db),
          batteryService: container.read(batteryServiceProvider),
          healthMonitor: container.read(syncHealthMonitorProvider),
          sentry: container.read(sentryServiceProvider),
          supabase: client,
          ownershipGuard: SyncIdentityGuard(
            identity: LocalDataIdentity.authenticated('restore-owner'),
            currentSupabaseUserId: () => 'restore-owner',
          ),
        );
        addTearDown(realSync.dispose);
        addTearDown(client.dispose);
        final quiescing = Completer<void>();
        var drained = false;
        when(() => syncService.beginDatabaseRestore()).thenAnswer((_) async {
          final idle = realSync.beginDatabaseRestore();
          quiescing.complete();
          await idle;
          drained = true;
        });
        when(
          () => syncService.endDatabaseRestore(),
        ).thenAnswer((_) => realSync.endDatabaseRestore());
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final backup = await buildBackupFile(schemaVersion: 6);
        final active = realSync.sync();
        await entered.future;
        var installed = false;
        partitionHooks.onClose = () async {
          installed = true;
          expect(drained, isTrue);
          expect(realSync.isSyncing, isFalse);
          expect(realSync.isWiping, isTrue);
          final trigger = await realSync.sync();
          expect(trigger.success, isFalse);
        };
        final restoring = service.restoreFromFile(filePath: backup.path);
        addTearDown(() async {
          if (!release.isCompleted) release.complete(false);
          await active;
          await restoring;
        });
        await quiescing.future;
        expect(installed, isFalse);
        expect(drained, isFalse);
        final barrier = container.read(localDataWorkAdmissionBarrierProvider);
        expect(
          () => barrier.acquire(db.localDataIdentity),
          throwsA(isA<LocalDataWorkAdmissionException>()),
        );
        release.complete(false);
        await active;
        final result = await restoring;
        expect(result.success, isTrue, reason: result.error);
        expect(installed, isTrue);
        verify(() => syncAuth.bootstrapCiphertextSession()).called(1);
        expect(
          lines,
          contains(
            allOf(
              contains('event=sync.cycle.blocked'),
              contains('reason=wipe_in_progress'),
            ),
          ),
        );
      },
      timeout: const Timeout(Duration(minutes: 5)),
    );

    test('successful restore preserves prior sync-enabled intent', () async {
      when(() => syncAuth.isSyncEnabled()).thenAnswer((_) async => true);
      when(() => syncAuth.setSyncEnabled(any())).thenAnswer((_) async {});
      final backup = await buildBackupFile(schemaVersion: 6);

      final result = await service.restoreFromFile(filePath: backup.path);

      expect(result.success, isTrue, reason: result.error);
      verifyNever(() => syncAuth.setSyncEnabled(any()));
    });

    test(
      'rollback failure keeps sync fenced without changing consent',
      () async {
        when(() => syncAuth.isSyncEnabled()).thenAnswer((_) async => true);
        when(() => syncAuth.setSyncEnabled(any())).thenAnswer((_) async {});

        container.dispose();
        await db.close();
        final liveFile = await AppDatabase.getDatabaseFile();
        await liveFile.parent.create(recursive: true);
        final seedDatabase = AppDatabase.forTesting(NativeDatabase(liveFile));
        await seedDatabase.customSelect('SELECT 1').get();
        await seedDatabase.close();
        db = AppDatabase.forTesting(
          NativeDatabase(liveFile),
          beforeRestoreInstall: () =>
              throw const FileSystemException('simulated install failure'),
          beforeRestoreRollback: () =>
              throw const FileSystemException('simulated rollback failure'),
        );
        container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(db),
            syncAuthProvider.overrideWithValue(syncAuth),
            syncServiceProvider.overrideWithValue(syncService),
            localDataPartitionHooksProvider.overrideWithValue(partitionHooks),
          ],
        );
        service = container.read(backupServiceProvider);
        final f = await buildBackupFile(schemaVersion: 6);

        final r = await service.restoreFromFile(filePath: f.path);

        expect(r.success, isFalse);
        expect(r.errorType, BackupErrorType.databaseError);
        verifyNever(() => syncAuth.setSyncEnabled(any()));
        verify(() => syncService.beginDatabaseRestore()).called(1);
        verifyNever(() => syncService.endDatabaseRestore());
      },
    );

    test(
      'unsupported API key names fail before database replacement',
      () async {
        final liveFile = await seedDatabaseFile(
          Uint8List.fromList(List<int>.filled(128, 9)),
        );
        final originalLiveBytes = await liveFile.readAsBytes();
        final material = await keyMaterial('right');
        final f = await buildBackupFile(
          schemaVersion: 6,
          keyMaterial: material,
          encryptedApiKeys: jsonEncode({
            'api_key_openrouter': 'valid-key',
            'sync_encryption_salt': 'archive-controlled',
          }),
        );

        final r = await service.restoreFromFile(
          filePath: f.path,
          securityKey: 'right',
        );

        expect(r.success, isFalse);
        expect(r.errorType, BackupErrorType.corruptedBackup);
        expect(await liveFile.readAsBytes(), originalLiveBytes);
        expect(secureStore, isEmpty);
        expect(await db.customSelect('SELECT 1').get(), hasLength(1));
      },
    );

    test('database checksum mismatch surfaces checksumMismatch', () async {
      final f = await buildBackupFile(
        schemaVersion: 6,
        tamperDatabaseChecksum: true,
      );

      final r = await service.restoreFromFile(filePath: f.path);

      expect(r.success, isFalse);
      expect(r.errorType, BackupErrorType.checksumMismatch);
    });

    test('non-existent file surfaces fileAccessDenied', () async {
      final r = await service.restoreFromFile(
        filePath: p.join(tempRoot.path, 'never-existed.bak'),
      );

      expect(r.success, isFalse);
      expect(r.errorType, BackupErrorType.fileAccessDenied);
    });

    test(
      'corrupted bytes (no valid header) surface a BackupException',
      () async {
        final f = File(p.join(tempRoot.path, 'corrupt.bak'));
        // Too short to contain a header (header is 8 bytes).
        await f.writeAsBytes(Uint8List.fromList([1, 2]));

        final r = await service.restoreFromFile(filePath: f.path);

        expect(r.success, isFalse);
        // The encryption service returns corruptedBackup for unreadable
        // headers (lib/services/backup/backup_encryption_service.dart
        // lines 252-261).
        expect(r.errorType, BackupErrorType.corruptedBackup);
      },
    );
  });

  group('estimateBackupSize', () {
    test('estimation counts rows without fetching message contents', () async {
      container.dispose();
      await db.close();
      final queries = _EstimateQueryCapture();
      db = AppDatabase.forTesting(
        NativeDatabase.memory().interceptWith(queries),
      );
      final conversation = await insertTestConversation(db);
      for (var i = 0; i < 50; i++) {
        await insertTestMessage(
          db,
          conversationId: conversation.id,
          content: 'x' * 10000,
        );
      }
      container = ProviderContainer(
        overrides: [databaseProvider.overrideWithValue(db)],
      );
      service = container.read(backupServiceProvider);
      queries.statements.clear();
      final estimate = await service.estimateBackupSize();
      expect(estimate.messagesCount, 50);
      expect(estimate.conversationsCount, 1);
      final historyQueries = queries.statements.where(
        (sql) => RegExp(
          r'FROM ["`]?messages["`]?',
          caseSensitive: false,
        ).hasMatch(sql),
      );
      expect(historyQueries, isNotEmpty);
      for (final sql in historyQueries) {
        expect(sql.toUpperCase(), contains('COUNT(*)'));
      }
    });

    test('empty database returns zero counts', () async {
      final s = await service.estimateBackupSize();
      expect(s.conversationsCount, 0);
      expect(s.messagesCount, 0);
      expect(s.foldersCount, 0);
      expect(s.attachmentsCount, 0);
    });

    test('seeded database returns matching counts', () async {
      await insertTestFolder(db, name: 'f1');
      await insertTestConversation(db, title: 'c1');
      await insertTestConversation(db, title: 'c2');
      final c = await insertTestConversation(db, title: 'c3');
      await insertTestMessage(db, conversationId: c.id);
      await insertTestMessage(db, conversationId: c.id);
      await insertTestMessage(db, conversationId: c.id);

      final s = await service.estimateBackupSize();
      expect(s.conversationsCount, 3);
      expect(s.messagesCount, 3);
      expect(s.foldersCount, 1);
    });
  });
}

Future<void> _expectBackupSnapshotTitles(
  List<BackupResult> results,
  Directory root,
  String original,
  String added,
) async {
  for (var index = 0; index < results.length; index++) {
    expect(results[index].success, isTrue, reason: results[index].error);
    final archive = await BackupEncryptionService().extractBackupData(
      fileData: await File(results[index].filePath!).readAsBytes(),
    );
    final extracted = await BackupFileService().extractArchive(archive);
    final candidate = File(p.join(root.path, 'overlap-$index.sqlite'));
    await candidate.writeAsBytes(extracted.databaseData);
    await AppDatabase.inspectFileReadOnly(candidate, (snapshot) async {
      final titles = await snapshot
          .customSelect('SELECT title FROM conversations ORDER BY id')
          .get();
      expect(titles.map((row) => row.read<String>('title')), [
        original,
        if (index == 1) added,
      ]);
    });
  }
}
