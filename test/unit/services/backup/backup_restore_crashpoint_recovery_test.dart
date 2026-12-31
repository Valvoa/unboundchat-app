// SPDX-License-Identifier: MIT
// Most tests here build and restore real databases. That takes about a second, but
// a crowded gate machine has needed more than the default 30 seconds for it.
@Timeout(Duration(minutes: 3))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart' show TargetPlatform, mapEquals;
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
// ignore: depend_on_referenced_packages
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_encryption.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_schedule_job_repository.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/features/settings/data/providers/settings_backup_controller.dart';
import 'package:unboundchat/features/tasks/data/tasks_providers.dart';
import 'package:unboundchat/features/workspace/data/workspace_providers.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/main.dart' as startup;
import 'package:unboundchat/services/agent/agent_reminder_service.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_diagnostics.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_engine.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_headless.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_headless_context.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_platform.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_provider.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart'
    hide LogLevel;
import 'package:unboundchat/services/backup/backup_encryption_service.dart';
import 'package:unboundchat/services/backup/backup_file_service.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/backup/backup_service.dart';
import 'package:unboundchat/services/free_tier/free_tier_providers.dart';
import 'package:unboundchat/services/hermes/hermes_media_vault.dart';
import 'package:unboundchat/services/local_data/riverpod_local_data_partition_hooks.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/retention/restored_chats_hold.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';
import 'package:unboundchat/services/storage/desktop_preferences.dart';
import 'package:unboundchat/services/storage/desktop_store_file.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/subscription/subscription_sync_service.dart';
import 'package:unboundchat/services/sync/crypto_isolate.dart'
    as crypto_isolate;
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../../../helpers/deployment_fixtures.dart';
import '../../../helpers/fake_workspace_file_store.dart';
import '../../../helpers/memory_identity_persistence.dart';
import '../../../helpers/mock_backup_scheduler.dart';
import '../../../helpers/mock_services.dart';
import '../../../helpers/native_file_delegate.dart';
import '../../../helpers/recording_browser_profile_engine.dart';
import '../../../helpers/reminder_tasks_repository.dart';
import '../../../helpers/service_failure_logs.dart';
import '../../../helpers/test_data_builders.dart';

final class _FakePathProviderPlatform extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _FakePathProviderPlatform(this.root);

  final String root;

  String _directory(String name) {
    final directory = Directory(p.join(root, name));
    directory.createSync(recursive: true);
    return directory.path;
  }

  @override
  Future<String?> getTemporaryPath() async => _directory('tmp');

  @override
  Future<String?> getApplicationSupportPath() async => _directory('support');

  @override
  Future<String?> getApplicationDocumentsPath() async => _directory('docs');

  @override
  Future<String?> getApplicationCachePath() async => _directory('cache');

  @override
  Future<String?> getDownloadsPath() async => _directory('downloads');

  @override
  Future<String?> getLibraryPath() async => _directory('lib');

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

final class _MemoryPreferenceStore implements BackupPreferenceStore {
  _MemoryPreferenceStore(Map<String, Object?> values)
    : values = Map<String, Object?>.from(values);

  final Map<String, Object?> values;
  final Set<String> refusedRemovals = {};

  /// Replaces a write: it stores through `save` and returns the outcome.
  Future<bool> Function(String key, Object value, void Function() save)? onSet;

  Future<bool> _set(String key, Object value) async {
    void save() => values[key] = value;
    if (onSet case final onSet?) return onSet(key, value, save);
    save();
    return true;
  }

  @override
  Object? get(String key) => values[key];

  @override
  Future<bool> remove(String key) async {
    if (refusedRemovals.contains(key)) return false;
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

final class _MemorySecureStorage extends SecureStorageService {
  _MemorySecureStorage({
    required Map<String, String> apiKeys,
    LocalDataIdentity identity = const LocalDataIdentity.guest(),
  }) : apiKeys = Map<String, String>.from(apiKeys),
       super(localDataIdentity: identity);

  Map<String, String> apiKeys;
  String? restoreTransaction;
  bool failJournalDeletion = false;
  void Function(String)? onJournalWrite;
  FutureOr<void> Function(String)? beforeJournalWrite;
  void Function()? onJournalDelete;
  final Map<String, String> _values = {};

  @override
  Future<void> delete(String key) async {
    _values.remove(key);
  }

  @override
  Future<void> deletePendingBackupRestoreTransaction() async {
    if (failJournalDeletion) throw StateError('journal deletion refused');
    if (restoreTransaction != null) onJournalDelete?.call();
    restoreTransaction = null;
  }

  @override
  Future<Map<String, String>> exportAllApiKeys() async =>
      Map<String, String>.from(apiKeys);

  @override
  Future<void> importAllApiKeys(
    Map<String, String> keys, {
    bool clearExisting = true,
  }) async {
    apiKeys = Map<String, String>.from(keys);
  }

  @override
  Future<String?> read(String key) async => _values[key];

  @override
  Future<String?> readPendingBackupRestoreTransaction() async =>
      restoreTransaction;

  @override
  Future<void> writePendingBackupRestoreTransaction(String value) async {
    await beforeJournalWrite?.call(value);
    restoreTransaction = value;
    onJournalWrite?.call(value);
  }

  @override
  Future<void> write(String key, String value) async {
    _values[key] = value;
  }
}

final class _PartitionHooks implements LocalDataPartitionHooks {
  _PartitionHooks(this.syncService);

  final MockSyncService syncService;
  Future<void> Function()? onClose;
  Future<void> Function()? onRebuild;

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
    await onRebuild?.call();
  }

  @override
  Future<void> quiesceBackupsIfActive() async {}

  @override
  Future<void> quiesceSyncIfActive() => syncService.beginDatabaseRestore();
}

Future<BackupEncryptionKeyMaterial> _keyMaterial(String password) async {
  final encryption = BackupEncryptionService();
  final salt = encryption.generateSalt();
  final passphraseKey = await crypto_isolate.deriveArgon2idKeyInBackground(
    secret: Uint8List.fromList(utf8.encode(password)),
    salt: salt,
    parameters: encryption.argon2idParameters,
  );
  final deviceSalt = encryption.generateSalt();
  final deviceKey = await encryption.deriveKey(
    'device-local-secret',
    deviceSalt,
  );
  return BackupEncryptionKeyMaterial(
    passphraseKdfSalt: base64Encode(salt),
    passphraseWrappingKey: base64Encode(passphraseKey),
    deviceWrappingKey: base64Encode(await deviceKey.extractBytes()),
    passphraseKdf: BackupPassphraseKdf.argon2id,
    argon2idParameters: encryption.argon2idParameters,
    argon2idProfileVersion: encryption.currentArgon2idProfileVersion,
  );
}

Future<File> _buildBackup(Directory root) async {
  final databaseFile = File(p.join(root.path, 'candidate.sqlite'));
  final database = AppDatabase.forTesting(NativeDatabase(databaseFile));
  final conversation = await insertTestConversation(
    database,
    title: 'restored database',
  );
  final message = await insertTestMessage(
    database,
    conversationId: conversation.id,
  );
  await database.customStatement(
    'INSERT INTO attachments '
    '(id, message_id, file_path, file_name, type, file_size) '
    "VALUES (1, ?, '/old/device/crash.txt', 'crash.txt', 'document', 3)",
    [message.id],
  );
  await database.close();

  final databaseBytes = await databaseFile.readAsBytes();
  final fileService = BackupFileService();
  final attachmentBytes = Uint8List.fromList([4, 5, 6]);
  final keyMaterial = await _keyMaterial('restore-password');
  final manifest = BackupManifest(
    version: BackupManifest.currentVersion,
    appVersion: 'test',
    createdAt: DateTime.utc(2026, 7, 29),
    platform: Platform.operatingSystem,
    schemaVersion: 7,
    statistics: const BackupStatistics(
      foldersCount: 0,
      systemPromptsCount: 0,
      conversationsCount: 1,
      messagesCount: 1,
      attachmentsCount: 1,
      attachmentsSizeBytes: 3,
    ),
    encryption: BackupEncryptionService().createWrappedEncryptionInfo(
      keyMaterial,
    ),
    checksums: {
      'database': await fileService.calculateChecksum(databaseBytes),
      'attachments/by-id-1': await fileService.calculateChecksum(
        attachmentBytes,
      ),
    },
  );
  final archive = await fileService.createArchive(
    manifest: manifest,
    databaseData: databaseBytes,
    encryptedApiKeys: jsonEncode({'api_key_openrouter': 'restored-api-key'}),
    preferences: const {'theme_mode_v3': 'dark'},
    attachments: {'by-id-1': attachmentBytes},
  );
  final encrypted = await BackupEncryptionService()
      .createWrappedEncryptedBackup(
        archiveData: archive,
        keyMaterial: keyMaterial,
      );
  final backup = File(p.join(root.path, 'crashpoint.unboundbackup'));
  await backup.writeAsBytes(encrypted);
  return backup;
}

Future<void> _closeIfOpen(AppDatabase database) async {
  try {
    await database.close();
  } on Object {
    // Database-installed interruptions close the original connection.
  }
}

Future<int> _restoredAssetFileCount() async {
  final root = await AppDirectories.getAttachmentsDirectory(
    identity: const LocalDataIdentity.guest(),
  );
  final restored = Directory(p.join(root.path, 'restored'));
  if (!await restored.exists()) return 0;
  return restored.listSync(recursive: true).whereType<File>().length;
}

Future<Directory> _isolatedRoot(
  String prefix, {
  Map<String, String> databaseKeys = const {},
}) async {
  final root = await Directory.systemTemp.createTemp(prefix);
  final previous = PathProviderPlatform.instance;
  PathProviderPlatform.instance = _FakePathProviderPlatform(root.path);
  AppDirectories.clearCache();
  const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(channel, (call) async {
    expect(call.method, 'read');
    return databaseKeys[(call.arguments as Map)['key']];
  });
  addTearDown(() async {
    messenger.setMockMethodCallHandler(channel, null);
    PathProviderPlatform.instance = previous;
    AppDirectories.clearCache();
    await root.delete(recursive: true);
  });
  return root;
}

MockSyncService _restoreSync() {
  final sync = MockSyncService();
  when(() => sync.beginDatabaseRestore()).thenAnswer((_) async {});
  when(() => sync.endDatabaseRestore()).thenReturn(null);
  return sync;
}

/// Without [preferences] the service opens its own store, as the app does.
Future<void> _recover(
  _MemorySecureStorage secure,
  _MemoryPreferenceStore? preferences, {
  void Function(BackupRestoreCrashPoint)? afterCrashPoint,
}) async {
  final container = ProviderContainer(
    overrides: [
      localDataPartitionHooksProvider.overrideWithValue(
        _PartitionHooks(_restoreSync()),
      ),
      secureStorageProvider.overrideWithValue(secure),
      backupServiceProvider.overrideWith(
        (ref) => BackupService(
          ref,
          secureStorage: secure,
          preferenceStore: preferences,
          afterRestoreCrashPoint: afterCrashPoint,
        ),
      ),
    ],
  );
  try {
    container
        .read(localDataIdentityProvider.notifier)
        .setForTesting(secure.localDataIdentity);
    await container.read(backupServiceProvider).recoverPendingRestore();
  } finally {
    container.dispose();
  }
}

Future<void> _expectRecoveryBlocked(
  _MemorySecureStorage secure,
  _MemoryPreferenceStore? preferences, {
  void Function(BackupRestoreCrashPoint)? afterCrashPoint,
}) async {
  final logs = <String>[];
  AppLogger.instance.installSessionSink(logs.add);
  try {
    await expectLater(
      _recover(secure, preferences, afterCrashPoint: afterCrashPoint),
      throwsA(isA<BackupException>()),
    );
    expect(
      logs.join('\n'),
      contains('storage.local_data_partition_switch.failed'),
    );
  } finally {
    AppLogger.instance.clearSessionSink();
  }
}

Directory _scratch(Directory root, LocalDataIdentity identity) => Directory(
  p.join(root.path, 'tmp', 'unboundchat_backup', identity.namespace ?? 'guest'),
);

List<File> _lowerSlots(File file) => [
  File('${file.path}.restore-journal.0'),
  File('${file.path}.restore-journal.1'),
];

Map<String, dynamic> _readLowerSlot(File slot) =>
    jsonDecode(utf8.decode(slot.readAsBytesSync())) as Map<String, dynamic>;

String _fingerprint(File file) =>
    sha256.convert(file.readAsBytesSync()).toString();

void _checkpointLaterWrite(File file) {
  final db = sqlite.sqlite3.open(file.path);
  try {
    expect(db.select('PRAGMA journal_mode = WAL').single.columnAt(0), 'wal');
    db.execute('BEGIN IMMEDIATE');
    db.execute("INSERT INTO conversations (title) VALUES ('later write')");
    db.execute('COMMIT');
    expect(db.select('PRAGMA wal_checkpoint(TRUNCATE)').single.columnAt(0), 0);
  } finally {
    db.close();
  }
}

Future<void> _seedAttachment(AppDatabase db, String title, String path) async {
  final chat = await insertTestConversation(db, title: title);
  final message = await insertTestMessage(db, conversationId: chat.id);
  await db.customStatement(
    'INSERT INTO attachments (message_id, file_path, file_name, type, file_size) '
    "VALUES (?, ?, 'crash.txt', 'document', 3)",
    [message.id, path],
  );
}

Future<String> _attachmentPath(File file) => AppDatabase.inspectFileReadOnly(
  file,
  (db) async =>
      (await db.customSelect('SELECT file_path FROM attachments').getSingle())
          .read<String>('file_path'),
);

Future<List<String>> _titles(File file) => AppDatabase.inspectFileReadOnly(
  file,
  (db) async =>
      (await db
              .customSelect('SELECT title FROM conversations ORDER BY id')
              .get())
          .map((row) => row.read<String>('title'))
          .toList(),
);

/// Capture the physical paths while the writer is still at the durable
/// boundary. Its in-process ownership settles before the image is restored.
final class _RestoreImage {
  _RestoreImage.capture(
    Directory root,
    _MemorySecureStorage secure,
    _MemoryPreferenceStore store,
  ) : receipt = secure.restoreTransaction!,
      keys = Map.of(secure.apiKeys),
      preferences = Map.of(store.values),
      directories = [],
      files = {} {
    for (final entry in root.listSync(recursive: true, followLinks: false)) {
      switch (entry) {
        case File():
          files[entry.path] = entry.readAsBytesSync();
        case Directory():
          directories.add(entry.path);
        default:
          throw StateError('Unexpected entity in restore image');
      }
    }
  }

  final String receipt;
  final Map<String, String> keys;
  final Map<String, Object?> preferences;
  final List<String> directories;
  final Map<String, Uint8List> files;

  void restore(
    Directory root,
    _MemorySecureStorage secure,
    _MemoryPreferenceStore store,
  ) {
    for (final entry in root.listSync(followLinks: false)) {
      entry.deleteSync(recursive: true);
    }
    for (final path in directories) {
      Directory(path).createSync(recursive: true);
    }
    for (final entry in files.entries) {
      File(entry.key).writeAsBytesSync(entry.value, flush: true);
    }
    secure.restoreTransaction = receipt;
    secure.apiKeys = Map.of(keys);
    store.values
      ..clear()
      ..addAll(preferences);
  }
}

Future<void> _expectBlockedImageTwice(
  Directory root,
  _MemorySecureStorage secure,
  _MemoryPreferenceStore preferences,
) async {
  final before = _RestoreImage.capture(root, secure, preferences);
  for (var attempt = 0; attempt < 2; attempt++) {
    await _expectRecoveryBlocked(secure, preferences);
    final after = _RestoreImage.capture(root, secure, preferences);
    expect(after.receipt, before.receipt);
    expect(after.keys, before.keys);
    expect(after.preferences, before.preferences);
    expect(after.directories, unorderedEquals(before.directories));
    expect(after.files.keys, unorderedEquals(before.files.keys));
    for (final entry in before.files.entries) {
      expect(after.files[entry.key], entry.value, reason: entry.key);
    }
  }
}

Map<String, Object?> _oldReceipt({
  required int version,
  required LocalDataIdentity identity,
  required String fingerprint,
  required List<Map<String, Object?>> assets,
  required Map<String, Object?> oldPreferences,
}) => {
  'version': version,
  if (version == 4) 'portability': {'state': 'freshSanitized'},
  'identity': identity.namespace ?? 'guest',
  'phase': 'databaseInstalled',
  'candidateFingerprint': fingerprint,
  'preferencesIncluded': true,
  'oldPreferences': oldPreferences,
  'newPreferences': version == 1
      ? {'theme_mode': 2}
      : {'theme_mode_v3': 'dark'},
  'apiKeysIncluded': true,
  'oldApiKeys': {'api_key_openrouter': 'destination-key'},
  'newApiKeys': {'api_key_openrouter': 'archive-key'},
  'assets': assets,
};

void _testStaleSuccess(
  String name, {
  required int version,
  bool failClear = false,
}) {
  test(name, () async {
    final root = await _isolatedRoot('older-restore-');
    final identity = version == 1
        ? LocalDataIdentity.authenticated('old-writer-account')
        : const LocalDataIdentity.guest();
    final file = await AppDatabase.getDatabaseFile(identity: identity);
    final workspace = await WorkspaceStoragePaths.forIdentity(identity);
    const uuid = '22222222-2222-4222-8222-222222222222';
    const token = 'preflight-1700000000000-12345-67890';
    const contents = [4, 5, 6];
    final layouts = [
      (
        await AppDirectories.getAttachmentsDirectory(identity: identity),
        'attachments',
        ['by-id/1/crash.txt'],
      ),
      (
        await AppDirectories.getProjectVaultsDirectory(identity: identity),
        'project_vaults',
        ['files/1/current.txt', 'revisions/1/1/previous.txt'],
      ),
      if (version == 4) ...[
        (
          await AppDirectories.getAgentWorkspacesDirectory(identity: identity),
          'agent_workspaces',
          ['workspace/1/current.txt', 'revision/1/previous.txt'],
        ),
        (
          Directory(p.join(workspace.root.path, uuid)),
          'workspace_v2/$uuid',
          [
            sha256.convert(contents).toString(),
            sha256.convert([1, 2, 3]).toString(),
          ],
        ),
      ],
    ];
    final assets = <Map<String, Object?>>[];
    final references = <File>[];
    final stageSentinels = <File>[];
    final scratch = _scratch(root, identity);
    for (final (directory, source, paths) in layouts) {
      final stage = p.join(directory.path, '.restore-stage-$token');
      final active = p.join(directory.path, 'restored', token);
      final sentinel = File(p.join(stage, 'retained-stage.txt'));
      sentinel.parent.createSync(recursive: true);
      sentinel.writeAsBytesSync([7, 8, 9], flush: true);
      stageSentinels.add(sentinel);
      final promises = <String, Object?>{};
      for (final relative in paths) {
        final bytes = relative == sha256.convert([1, 2, 3]).toString()
            ? [1, 2, 3]
            : contents;
        final reference = File(p.join(active, relative));
        reference.parent.createSync(recursive: true);
        reference.writeAsBytesSync(bytes, flush: true);
        references.add(reference);
        promises[relative] = {
          'sha256': sha256.convert(bytes).toString(),
          'size': bytes.length,
        };
      }
      assets.add({
        'stage': stage,
        'active': active,
        if (version == 4) ...{
          'sourceStage': p.join(scratch.path, token, source),
          'files': promises,
        },
      });
    }

    final db = AppDatabase.forTesting(
      NativeDatabase(file),
      localDataIdentity: identity,
    );
    try {
      await _seedAttachment(db, 'restored database', references[0].path);
      final project = await insertTestProject(db);
      await db.customStatement(
        "INSERT INTO project_files (id, project_id, file_path, file_name, kind, file_size) VALUES (1, ?, ?, 'current.txt', 'document', 3)",
        [project.id, references[1].path],
      );
      await db.customStatement(
        'INSERT INTO project_file_revisions (project_file_id, revision_number, file_path, file_size) VALUES (1, 1, ?, 3)',
        [references[2].path],
      );
      if (version == 4) {
        await db.customStatement(
          "INSERT INTO agent_runs (id, title, query, status) VALUES (1, 'run', 'query', 'completed')",
        );
        await db.customStatement(
          "INSERT INTO agent_workspace_files (id, run_id, file_path, file_name, kind, file_size) VALUES (1, 1, ?, 'current.txt', 'artifact', 3)",
          [references[3].path],
        );
        await db.customStatement(
          'INSERT INTO agent_artifact_revisions (workspace_file_id, run_id, revision_number, file_path, file_size) VALUES (1, 1, 1, ?, 3)',
          [references[4].path],
        );
        await db.customStatement(
          "INSERT INTO workspace_files (id, file_uuid, scope, path, name, kind, size_bytes, storage_path, origin) "
          "VALUES (1, ?, 'home', 'current.txt', 'current.txt', 'document', 3, ?, 'user')",
          [uuid, p.relative(references[5].path, from: workspace.root.path)],
        );
        await db.customStatement(
          "INSERT INTO workspace_file_revisions (file_id, revision_number, storage_path, size_bytes, actor) VALUES (1, 1, ?, 3, 'user')",
          [p.relative(references[6].path, from: workspace.root.path)],
        );
      }
    } finally {
      await db.close();
    }

    final fingerprint = _fingerprint(file);
    final destination = <String, Object?>{
      if (version == 1) 'theme_mode': 1 else 'theme_mode_v3': 'light',
      'theme_seed_color': 15,
      'analytics_enabled': false,
      'app_locale': null,
      'app_lock_mode': 2,
      'app_lock_pin_hash': 'synthetic-destination-pin',
      'analytics_device_id': 'must-not-replay',
    };
    final secure = _MemorySecureStorage(
      identity: identity,
      apiKeys: {'api_key_openrouter': 'later-key', 'other': 'later-extra-key'},
    );
    final receipt = jsonEncode(
      _oldReceipt(
        version: version,
        identity: identity,
        fingerprint: fingerprint,
        assets: assets,
        oldPreferences: destination,
      ),
    );
    secure.restoreTransaction = receipt;
    _checkpointLaterWrite(file);
    final laterFingerprint = _fingerprint(file);
    expect(laterFingerprint, isNot(fingerprint));
    expect(_lowerSlots(file).any((slot) => slot.existsSync()), isFalse);
    expect(File('${file.path}.restore-rollback').existsSync(), isFalse);
    // Also keep a later file edit under the published path.
    references.first.writeAsBytesSync([9, 8, 7], flush: true);
    final publishedBytes = references
        .map((file) => file.readAsBytesSync())
        .toList();

    final preferences = _MemoryPreferenceStore({
      if (version == 1) 'theme_mode': 0 else 'theme_mode_v3': 'system',
      'theme_seed_color': 19,
      'analytics_enabled': true,
      'app_locale': 'hr',
      'app_lock_mode': 1,
      'app_lock_pin_hash': 'synthetic-later-pin',
      'analytics_device_id': 'keep-local',
    });
    void seedScratch() {
      final file = File(
        p.join(scratch.path, token, 'attachments', 'plaintext'),
      );
      file.parent.createSync(recursive: true);
      file.writeAsBytesSync([3, 2, 1], flush: true);
    }

    void expectReplay() {
      expect(
        preferences.values,
        {...destination, 'analytics_device_id': 'keep-local'}
          ..remove('app_locale'),
      );
      expect(secure.apiKeys, {'api_key_openrouter': 'destination-key'});
      expect(scratch.existsSync(), isFalse);
      expect(_fingerprint(file), laterFingerprint);
    }

    seedScratch();
    if (failClear) {
      secure.failJournalDeletion = true;
      await _expectRecoveryBlocked(secure, preferences);
      expect(secure.restoreTransaction, receipt);
      expectReplay();
      for (final (index, path) in references.indexed) {
        expect(
          path.readAsBytesSync(),
          publishedBytes[index],
          reason: path.path,
        );
      }
      for (final sentinel in stageSentinels) {
        expect(sentinel.readAsBytesSync(), [7, 8, 9], reason: sentinel.path);
      }
      preferences.values['theme_mode_v3'] = 'system';
      secure.apiKeys = {'api_key_openrouter': 'between-attempts'};
      secure.failJournalDeletion = false;
      seedScratch();
    }
    await _recover(secure, preferences);
    expect(secure.restoreTransaction, isNull);
    expectReplay();
    expect(await _titles(file), ['restored database', 'later write']);
    await AppDatabase.inspectFileReadOnly(file, (db) async {
      final tables = [
        'attachments',
        'project_files',
        'project_file_revisions',
        if (version == 4) ...[
          'agent_workspace_files',
          'agent_artifact_revisions',
          'workspace_files',
          'workspace_file_revisions',
        ],
      ];
      for (final (index, table) in tables.indexed) {
        final workspaceLocator = table.startsWith('workspace_');
        final row = await db
            .customSelect(
              'SELECT ${workspaceLocator ? 'storage_path' : 'file_path'} AS path FROM $table',
            )
            .getSingle();
        final path = row.read<String>('path');
        final storedFile = File(
          workspaceLocator ? p.join(workspace.root.path, path) : path,
        );
        expect(storedFile.path, references[index].path, reason: table);
        expect(
          await storedFile.readAsBytes(),
          publishedBytes[index],
          reason: table,
        );
      }
    });
    for (final sentinel in stageSentinels) {
      expect(await sentinel.readAsBytes(), [7, 8, 9]);
    }
  });
}

const _mediaVersion = HermesMediaAssetVersion(
  '22222222-2222-4222-8222-222222222222',
  1,
);
const _backupMediaBytes = [1, 2, 3];
const _destinationMediaBytes = [9, 8, 7];
const _partialMediaBytes = [1, 7, 4];
const _corruptMediaBytes = [0, 0, 0];

Future<void> _seedBackupMedia(
  AppDatabase db,
  HermesMediaVaultPort vault,
) async {
  final repository = DriftHermesMessengerRepository(db);
  final binding = await repository.bindChannel(
    gatewayId: 'synthetic-gateway',
    localDeviceId: '11111111-1111-4111-8111-111111111111',
    channelId: 'synthetic-channel',
    displayName: 'candidate media database',
  );
  await repository.queueText(
    conversationId: binding.conversationId,
    text: 'synthetic caption',
  );
  final writing = await vault.beginStore(
    const HermesMediaStoreIntent(
      version: _mediaVersion,
      direction: HermesMessageDirection.outbound,
      kind: HermesMediaKind.document,
      mimeType: 'text/plain',
      displayName: 'synthetic media',
      size: 3,
    ),
  );
  try {
    await writing.write(Stream.value(_backupMediaBytes));
    final message = await db
        .customSelect(
          'SELECT id, channel_binding_id FROM hermes_message_bindings',
        )
        .getSingle();
    await db.customStatement(
      'INSERT INTO hermes_message_media (role, message_binding_id, asset_id, '
      'asset_generation, channel_binding_id, direction, media_action_id, '
      'transfer_state, cancel_state, created_at, updated_at) '
      "VALUES ('upload', ?, ?, 1, ?, 'outbound', "
      "'33333333-3333-4333-8333-333333333333', 'pending', 'none', 1, 1)",
      [
        message.read<int>('id'),
        _mediaVersion.assetId,
        message.read<int>('channel_binding_id'),
      ],
    );
  } finally {
    await writing.close();
  }
}

Future<void> _seedDestinationMedia(
  AppDatabase db,
  HermesMediaVaultPort vault,
  Directory live,
) async {
  final asset = (await DriftHermesMessengerRepository(
    db,
  ).readMediaAsset(_mediaVersion))!;
  const token = '66666666-6666-4666-8666-666666666666';
  final replacement = await vault.stageRestoredFile(
    operationToken: token,
    asset: HermesStoredMedia(
      version: asset.version,
      direction: asset.direction,
      kind: asset.kind,
      mimeType: asset.mimeType,
      displayName: asset.displayName,
      state: asset.state,
      size: _destinationMediaBytes.length,
      sha256: sha256.convert(_destinationMediaBytes).toString(),
      ciphertextSize: null,
      ciphertextSha256: null,
    ),
    plaintext: Stream.value(_destinationMediaBytes),
  );
  final stage = Directory('${live.path}.stage.$token');
  await _mediaFiles(stage).stored.rename(_mediaFiles(live).stored.path);
  await stage.delete();
  await db.customStatement(
    'UPDATE hermes_media_assets SET plaintext_sha256=?, '
    'local_ciphertext_size=?, local_ciphertext_sha256=?',
    [
      replacement.sha256,
      replacement.ciphertextSize,
      replacement.ciphertextSha256,
    ],
  );
  await db.customStatement(
    "UPDATE conversations SET title='original media database'",
  );
  await _mediaFiles(live).part.writeAsBytes(_partialMediaBytes, flush: true);
}

/// Only the person's own database holds this overdue scheduled message.
Future<void> _seedDueJob(AppDatabase db) async {
  final conversation = await db.select(db.conversations).getSingle();
  await AgentScheduleJobRepository(db).create(
    prompt: 'Synthetic scheduled reply',
    scheduleExpr: '2026-01-01T00:00:00Z',
    scheduleKind: 'once',
    timeZone: 'UTC',
    nextDueAt: DateTime.utc(2026),
    repeatRemaining: 1,
    conversationId: conversation.id,
  );
}

({File stored, File part}) _mediaFiles(Directory directory) => (
  stored: File(p.join(directory.path, '${_mediaVersion.assetId}.uhm')),
  part: File(p.join(directory.path, '${_mediaVersion.assetId}.part')),
);

void _expectMediaRoots(
  Directory live,
  Directory stage,
  Directory rollback, {
  required List<int>? liveBytes,
  List<int>? stagedBytes,
  List<int>? rollbackBytes,
  Directory? partialRoot,
}) {
  for (final (directory, bytes) in [
    (live, liveBytes),
    (stage, stagedBytes),
    (rollback, rollbackBytes),
  ]) {
    final files = _mediaFiles(directory);
    expect(directory.existsSync(), bytes != null, reason: directory.path);
    if (bytes != null) {
      expect(files.stored.readAsBytesSync(), bytes, reason: files.stored.path);
      final hasPart = directory.path == partialRoot?.path;
      expect(
        directory.listSync().map((file) => file.path),
        unorderedEquals([files.stored.path, if (hasPart) files.part.path]),
      );
      if (hasPart) expect(files.part.readAsBytesSync(), _partialMediaBytes);
    }
  }
}

Future<void> _expectMediaDatabase(
  File database,
  LocalDataIdentity identity, {
  required bool candidate,
  required List<int> ciphertext,
}) => AppDatabase.inspectFileReadOnly(database, encryptedIdentity: identity, (
  db,
) async {
  final title = await db
      .customSelect('SELECT title FROM conversations')
      .getSingle();
  expect(
    title.read<String>('title'),
    candidate ? 'candidate media database' : 'original media database',
  );
  final row = await db
      .customSelect(
        'SELECT assets.local_name, assets.plaintext_sha256, '
        'assets.local_ciphertext_sha256, assets.local_ciphertext_size, '
        'media.restore_quarantined FROM hermes_message_media AS media '
        'JOIN hermes_media_assets AS assets ON assets.asset_id=media.asset_id '
        'AND assets.generation=media.asset_generation WHERE assets.state=\'ready\'',
      )
      .getSingle();
  expect(row.read<String>('local_name'), '${_mediaVersion.assetId}.uhm');
  expect(
    row.read<String>('plaintext_sha256'),
    sha256
        .convert(candidate ? _backupMediaBytes : _destinationMediaBytes)
        .toString(),
  );
  expect(
    row.read<String>('local_ciphertext_sha256'),
    sha256.convert(ciphertext).toString(),
  );
  expect(row.read<int>('local_ciphertext_size'), ciphertext.length);
  expect(row.read<int>('restore_quarantined'), candidate ? 1 : 0);
});

Future<_RestoreImage> _captureMediaWriter(
  Directory root,
  _MemorySecureStorage secure,
  _MemoryPreferenceStore preferences,
  Directory live,
  BackupRestoreCrashPoint cut, {
  required bool corrupt,
}) async {
  PackageInfo.setMockInitialValues(
    appName: 'UnboundChat',
    packageName: 'com.unboundchat.test',
    version: '1.0.0',
    buildNumber: '1',
    buildSignature: '',
  );
  final identity = secure.localDataIdentity;
  final original = AppDatabase(identity: identity);
  final sync = _restoreSync();
  final syncAuth = MockSyncAuthService();
  when(() => syncAuth.isSyncEnabled()).thenAnswer((_) async => false);
  final hooks = _PartitionHooks(sync)..onClose = original.close;
  _RestoreImage? image;
  final writer = ProviderContainer(
    overrides: [
      databaseProvider.overrideWithValue(original),
      secureStorageProvider.overrideWithValue(secure),
      syncAuthProvider.overrideWithValue(syncAuth),
      syncServiceProvider.overrideWithValue(sync),
      localDataPartitionHooksProvider.overrideWithValue(hooks),
      backupServiceProvider.overrideWith(
        (ref) => BackupService(
          ref,
          secureStorage: secure,
          preferenceStore: preferences,
          afterRestoreCrashPoint: (point) {
            if (point != cut || image != null) return;
            if (corrupt) {
              _mediaFiles(
                live,
              ).stored.writeAsBytesSync(_corruptMediaBytes, flush: true);
            }
            image = _RestoreImage.capture(root, secure, preferences);
            throw StateError('interrupted at durable media writer receipt');
          },
        ),
      ),
    ],
  );
  try {
    writer.read(localDataIdentityProvider.notifier).setForTesting(identity);
    final vault = writer.read(hermesMediaVaultProvider)!;
    await _seedBackupMedia(original, vault);
    final service = writer.read(backupServiceProvider);
    final backup = await service.createBackup(
      customPath: root.path,
      securityKey: 'restore-password',
      keyMaterial: await _keyMaterial('restore-password'),
      options: const BackupOptions(
        includeApiKeys: false,
        includeSettings: false,
      ),
    );
    expect(backup.success, isTrue, reason: backup.error);
    await _seedDestinationMedia(original, vault, live);
    await _seedDueJob(original);
    final result = await service.restoreFromFile(
      filePath: backup.filePath!,
      securityKey: 'restore-password',
    );
    expect(result.success, isFalse, reason: result.error);
  } finally {
    writer.dispose();
    await _closeIfOpen(original);
    await HermesMediaVault.releaseClosedPartition(identity);
  }
  expect(image, isNotNull, reason: cut.name);
  return image!;
}

Future<_RestoreImage> _captureMediaRecovery(
  Directory root,
  _MemorySecureStorage secure,
  _MemoryPreferenceStore preferences,
  BackupRestoreCrashPoint cut,
) async {
  _RestoreImage? image;
  await _expectRecoveryBlocked(
    secure,
    preferences,
    afterCrashPoint: (point) {
      if (point != cut) return;
      expect(image, isNull);
      image = _RestoreImage.capture(root, secure, preferences);
      throw StateError('interrupted at durable media recovery receipt');
    },
  );
  expect(image, isNotNull, reason: cut.name);
  await HermesMediaVault.releaseClosedPartition(secure.localDataIdentity);
  return image!;
}

void _testMediaPartRecovery() {
  const writerCuts = {
    BackupRestoreCrashPoint.prepared: 'prepared',
    BackupRestoreCrashPoint.mediaOldPreserving: 'oldPreserving',
    BackupRestoreCrashPoint.mediaOldPreserved: 'oldPreserved',
    BackupRestoreCrashPoint.mediaCandidateActivating: 'candidateActivating',
    BackupRestoreCrashPoint.mediaCandidateActive: 'candidateActive',
    BackupRestoreCrashPoint.databaseInstalled: 'candidateActive',
    BackupRestoreCrashPoint.mediaCommitted: 'committed',
  };
  for (final fixture in [
    for (final cut in writerCuts.keys)
      (
        name: 'media writer ${cut.name} cut recovers the selected pair',
        cut: cut,
        recoveryCut: null,
        corrupt: false,
      ),
    for (final cut in [
      BackupRestoreCrashPoint.mediaRollbackRequested,
      BackupRestoreCrashPoint.mediaRollbackComplete,
    ])
      (
        name: 'media recovery ${cut.name} cut restores the original pair',
        cut: BackupRestoreCrashPoint.databaseInstalled,
        recoveryCut: cut,
        corrupt: false,
      ),
    (
      name: 'pre-commit corrupt media cut rolls back the database and blocks',
      cut: BackupRestoreCrashPoint.databaseInstalled,
      recoveryCut: null,
      corrupt: true,
    ),
    (
      name: 'committed corrupt media cut blocks before lower cleanup',
      cut: BackupRestoreCrashPoint.mediaCommitted,
      recoveryCut: null,
      corrupt: true,
    ),
  ]) {
    test(fixture.name, () async {
      final identity = LocalDataIdentity.authenticated('media-cut-account');
      final keyStore = SecureDatabaseEncryptionKeyStore();
      final root = await _isolatedRoot(
        'media-restore-image-',
        databaseKeys: {keyStore.physicalKeyForTesting(identity): '12' * 32},
      );
      addTearDown(() => HermesMediaVault.releaseClosedPartition(identity));
      final database = await AppDatabase.getDatabaseFile(identity: identity);
      final rollbackMain = File('${database.path}.restore-rollback');
      final live = await AppDirectories.getHermesMediaDirectory(
        identity: identity,
      );
      final secure = _MemorySecureStorage(identity: identity, apiKeys: {});
      final preferences = _MemoryPreferenceStore({});
      final writerImage = await _captureMediaWriter(
        root,
        secure,
        preferences,
        live,
        fixture.cut,
        corrupt: fixture.corrupt,
      );
      writerImage.restore(root, secure, preferences);
      final journal = jsonDecode(writerImage.receipt) as Map;
      final phase = writerCuts[fixture.cut]!;
      final installed =
          fixture.cut == BackupRestoreCrashPoint.databaseInstalled ||
          fixture.cut == BackupRestoreCrashPoint.mediaCommitted;
      expect(journal['mediaPhase'], phase);
      expect(
        journal['phase'],
        installed
            ? 'databaseInstalled'
            : phase == 'prepared'
            ? 'prepared'
            : 'apiKeysApplied',
      );

      final inventory = HermesMediaRestoreSet.fromJson(
        journal['media'] as Map<String, dynamic>,
      );
      final stage = Directory('${live.path}.stage.${inventory.operationToken}');
      final rollback = Directory(
        '${live.path}.rollback.${inventory.operationToken}',
      );
      final oldStillLive = phase == 'prepared' || phase == 'oldPreserving';
      final candidateStaged =
          oldStillLive ||
          phase == 'oldPreserved' ||
          phase == 'candidateActivating';
      final old = oldStillLive ? live : rollback;
      final oldBytes = writerImage.files[_mediaFiles(old).stored.path]!;
      final candidateBytes = writerImage
          .files[_mediaFiles(candidateStaged ? stage : live).stored.path]!;
      _expectMediaRoots(
        live,
        stage,
        rollback,
        liveBytes: oldStillLive
            ? oldBytes
            : candidateStaged
            ? null
            : candidateBytes,
        stagedBytes: candidateStaged ? candidateBytes : null,
        rollbackBytes: oldStillLive ? null : oldBytes,
        partialRoot: old,
      );
      final candidateMainBytes = writerImage.files[database.path]!;
      final originalMainBytes = writerImage.files[rollbackMain.path];
      final slots = {
        for (final slot in _lowerSlots(database))
          if (writerImage.files.containsKey(slot.path))
            slot: writerImage.files[slot.path]!,
      };
      expect(slots, installed ? isNotEmpty : isEmpty);
      if (installed) {
        expect(originalMainBytes, isNotNull);
        expect(_fingerprint(database), journal['candidateFingerprint']);
        expect(candidateMainBytes, isNot(originalMainBytes));
      }

      final recoveryCut = fixture.recoveryCut;
      if (recoveryCut != null) {
        // Missing candidate media fails verification while the retained root
        // can still roll back. Keep the displaced bytes outside the vault.
        final displaced = _mediaFiles(
          live,
        ).stored.renameSync(p.join(root.path, 'displaced.uhm'));
        live.deleteSync();
        final image = await _captureMediaRecovery(
          root,
          secure,
          preferences,
          recoveryCut,
        );
        image.restore(root, secure, preferences);
        expect(displaced.readAsBytesSync(), candidateBytes);
        final requested =
            recoveryCut == BackupRestoreCrashPoint.mediaRollbackRequested;
        final recoveryJournal = jsonDecode(image.receipt) as Map;
        expect(recoveryJournal['phase'], 'databaseInstalled');
        expect(
          recoveryJournal['mediaPhase'],
          requested ? 'rollbackRequested' : 'rollbackComplete',
        );
        expect(
          database.readAsBytesSync(),
          requested ? candidateMainBytes : originalMainBytes,
        );
        expect(rollbackMain.existsSync(), requested);
        if (requested) {
          expect(rollbackMain.readAsBytesSync(), originalMainBytes);
        }
        _expectMediaRoots(
          live,
          stage,
          rollback,
          liveBytes: requested ? null : oldBytes,
          rollbackBytes: requested ? oldBytes : null,
          partialRoot: requested ? rollback : live,
        );
      }

      if (fixture.corrupt) {
        final committed = phase == 'committed';
        await _expectRecoveryBlocked(secure, preferences);
        final pending = jsonDecode(secure.restoreTransaction!) as Map;
        expect(
          pending['mediaPhase'],
          committed ? 'committed' : 'rollbackRequested',
        );
        expect(
          database.readAsBytesSync(),
          committed ? candidateMainBytes : originalMainBytes,
        );
        if (committed) {
          expect(secure.restoreTransaction, writerImage.receipt);
          expect(rollbackMain.readAsBytesSync(), originalMainBytes);
          for (final entry in slots.entries) {
            expect(entry.key.readAsBytesSync(), entry.value);
          }
        } else {
          expect(rollbackMain.existsSync(), isFalse);
          expect(slots.keys.any((slot) => slot.existsSync()), isFalse);
          await _expectMediaDatabase(
            database,
            identity,
            candidate: false,
            ciphertext: oldBytes,
          );
        }
        _expectMediaRoots(
          live,
          stage,
          rollback,
          liveBytes: _corruptMediaBytes,
          rollbackBytes: oldBytes,
          partialRoot: rollback,
        );
        return;
      }

      await _recover(secure, preferences);
      final keepCandidate = installed && recoveryCut == null;
      expect(secure.restoreTransaction, isNull);
      expect(rollbackMain.existsSync(), isFalse);
      expect(slots.keys.any((slot) => slot.existsSync()), isFalse);
      if (installed) {
        expect(
          database.readAsBytesSync(),
          keepCandidate ? candidateMainBytes : originalMainBytes,
        );
      }
      _expectMediaRoots(
        live,
        stage,
        rollback,
        liveBytes: keepCandidate ? candidateBytes : oldBytes,
        partialRoot: keepCandidate ? null : live,
      );
      await _expectMediaDatabase(
        database,
        identity,
        candidate: keepCandidate,
        ciphertext: keepCandidate ? candidateBytes : oldBytes,
      );
    });
  }

  test('a media restore that an older version left without a cleanup wait gets '
      'one', () async {
    final identity = LocalDataIdentity.authenticated('media-wait-account');
    final keyStore = SecureDatabaseEncryptionKeyStore();
    final root = await _isolatedRoot(
      'media-restore-wait-',
      databaseKeys: {keyStore.physicalKeyForTesting(identity): '12' * 32},
    );
    addTearDown(() => HermesMediaVault.releaseClosedPartition(identity));
    final database = await AppDatabase.getDatabaseFile(identity: identity);
    final secure = _MemorySecureStorage(identity: identity, apiKeys: {});
    final preferences = _MemoryPreferenceStore({});
    final image = await _captureMediaWriter(
      root,
      secure,
      preferences,
      await AppDirectories.getHermesMediaDirectory(identity: identity),
      BackupRestoreCrashPoint.databaseInstalled,
      corrupt: false,
    );
    image.restore(root, secure, preferences);
    Future<int> waits({bool remove = false}) =>
        AppDatabase.editClosedRestoreCandidate(database, identity, (db) async {
          final rows = await db
              .customSelect(
                'SELECT 1 FROM app_data_migrations '
                "WHERE migration_key = 'chat_retention_restored_chats_v1'",
              )
              .get();
          if (remove) await RestoredChatsHold.remove(db);
          return rows.length;
        }, requireClosedOwner: () {});
    expect(await waits(remove: true), 1);
    secure.restoreTransaction = jsonEncode({
      ...jsonDecode(image.receipt) as Map<String, dynamic>,
      'candidateFingerprint': _fingerprint(database),
    });

    await _recover(secure, preferences);

    expect(secure.restoreTransaction, isNull);
    expect(await waits(), 1);
  });
}

const _journalSlot = 'pending_backup_restore_transaction_v1';

/// An account restart that still owes a rollback: the backup is installed, the
/// person's own database is only in `.restore-rollback`, and nothing in memory
/// remembers it.
final class _OwedRollback {
  _OwedRollback._(
    this.root,
    this.identity,
    this.file,
    this.secure,
    this.preferences,
  ) : original = File('${file.path}.restore-rollback').readAsBytesSync();

  static Future<_OwedRollback> create(String owed) async {
    final identity = LocalDataIdentity.authenticated('owed-rollback-account');
    final keys = {
      SecureDatabaseEncryptionKeyStore().physicalKeyForTesting(identity):
          '12' * 32,
    };
    final root = await _isolatedRoot('owed-rollback-', databaseKeys: keys);
    addTearDown(() => HermesMediaVault.releaseClosedPartition(identity));
    final file = await AppDatabase.getDatabaseFile(identity: identity);
    final live = await AppDirectories.getHermesMediaDirectory(
      identity: identity,
    );
    final secure = _MemorySecureStorage(identity: identity, apiKeys: {});
    final preferences = _MemoryPreferenceStore({});
    final written = await _captureMediaWriter(
      root,
      secure,
      preferences,
      live,
      BackupRestoreCrashPoint.databaseInstalled,
      corrupt: false,
    );
    written.restore(root, secure, preferences);
    final receipt = jsonDecode(written.receipt) as Map<String, dynamic>;
    switch (owed) {
      case 'media':
        live.deleteSync(recursive: true);
      case 'portable':
        // An older backup that still carried another device's authority.
        _edit(
          file,
          'UPDATE messages SET request_metadata = '
          "'{\"hermesTransferBinding\":{\"foreign\":true}}'",
        );
        receipt
          ..['version'] = 3
          ..['candidateFingerprint'] = _fingerprint(file)
          ..remove('portability')
          ..remove('media')
          ..remove('mediaPhase');
      case 'committed':
        // The restore is on record and the app has written since.
        receipt['mediaPhase'] = 'committed';
        _edit(file, 'UPDATE messages SET created_at = created_at + 1');
        expect(_fingerprint(file), isNot(receipt['candidateFingerprint']));
      case 'workspace':
        ((receipt['assets'] as List).first as Map)['files'] = {
          'lost.txt': {'sha256': 'a' * 64, 'size': 3},
        };
        receipt
          ..remove('media')
          ..remove('mediaPhase');
    }
    secure.restoreTransaction = jsonEncode(receipt);
    final cut = switch (owed) {
      'media' => BackupRestoreCrashPoint.mediaRollbackRequested,
      'portable' => BackupRestoreCrashPoint.portableRollbackRequested,
      _ => null,
    };
    if (cut != null) {
      final image = await _captureMediaRecovery(root, secure, preferences, cut);
      image.restore(root, secure, preferences);
    }
    expect(AppDatabase.hasInProcessInstalledRestore(file), isFalse);
    final state = _OwedRollback._(root, identity, file, secure, preferences);
    state._keys = keys;
    final platform = FlutterSecureStoragePlatform.instance;
    FlutterSecureStoragePlatform.instance = state.device = _DeviceStore(keys);
    addTearDown(() => FlutterSecureStoragePlatform.instance = platform);
    return state..journal = secure.restoreTransaction;
  }

  static void _edit(File file, String sql) {
    final raw = sqlite.sqlite3.open(file.path);
    try {
      unlockSqlCipherDatabase(raw, '12' * 32);
      raw.execute(sql);
      expect(raw.updatedRows, greaterThan(0));
    } finally {
      raw.close();
    }
    for (final suffix in ['-wal', '-shm']) {
      final sidecar = File('${file.path}$suffix');
      if (sidecar.existsSync()) sidecar.deleteSync();
    }
  }

  final Directory root;
  final LocalDataIdentity identity;
  final File file;
  final _MemorySecureStorage secure;
  final _MemoryPreferenceStore preferences;
  final Uint8List original;
  late final Map<String, String> _keys;
  late _DeviceStore device;

  File get rollback => File('${file.path}.restore-rollback');

  File get backup => root
      .listSync(recursive: true)
      .whereType<File>()
      .singleWhere((file) => file.path.endsWith('.unboundbackup'));

  Future<RestoreResult> restore(ProviderContainer app) => app
      .read(backupServiceProvider)
      .restoreFromFile(filePath: backup.path, securityKey: 'restore-password');

  /// Signs out and leaves one backup, of the guest's chats. Only an account's
  /// restore carries media.
  Future<void> becomeGuestWithBackup(ProviderContainer app) async {
    await activateAuthLocalDataIdentity(app.read, null, isCurrent: () => true);
    await insertTestConversation(app.read(databaseProvider));
    await leaveChatsOnlyBackup(app);
  }

  /// Leaves one backup, of the chats alone. The chats then change once more.
  Future<void> leaveChatsOnlyBackup(ProviderContainer app) async {
    backup.deleteSync();
    final database = app.read(databaseProvider);
    await database.customUpdate(
      "UPDATE conversations SET title = 'candidate media database'",
    );
    final written = await app
        .read(backupServiceProvider)
        .createBackup(
          customPath: root.path,
          securityKey: 'restore-password',
          keyMaterial: await _keyMaterial('restore-password'),
          options: const BackupOptions(
            includeApiKeys: false,
            includeSettings: false,
            includeAttachments: false,
          ),
        );
    expect(written.success, isTrue, reason: written.error);
    await database.customUpdate("UPDATE conversations SET title = 'newer'");
  }

  /// Drops what this process still remembers of its own restore.
  Future<void> forgetRun(LocalDataIdentity identity) async {
    final file = await AppDatabase.getDatabaseFile(identity: identity);
    AppDatabase.clearInProcessInstalledRestoreMarkers([
      p.normalize(file.absolute.path),
    ]);
    await HermesMediaVault.releaseClosedPartition(identity);
  }

  /// The app started again: nothing in memory is left of the earlier run.
  Future<ProviderContainer> restart(LocalDataIdentity identity) async {
    await forgetRun(identity);
    final app = launch(signedIn: identity);
    await startup.initializeStartupLocalDataIdentity(
      app,
      allowPersistedFallback: true,
    );
    return app;
  }

  /// What the files beside the database say about an unfinished replacement.
  Future<String?> databaseReceipt(LocalDataIdentity identity) async {
    final file = await AppDatabase.getDatabaseFile(identity: identity);
    final slots = [
      for (final entry in file.parent.listSync().whereType<File>())
        if (entry.path.startsWith('${file.path}.restore-journal'))
          _readLowerSlot(entry),
    ]..sort((a, b) => (a['sequence'] as int).compareTo(b['sequence'] as int));
    return slots.lastOrNull?['phase'] as String?;
  }

  String? get journal => _keys[secure.physicalKeyForTesting(_journalSlot)];

  /// What the device's own store returns for the restore journal.
  set journal(String? value) {
    final key = secure.physicalKeyForTesting(_journalSlot);
    value == null ? _keys.remove(key) : _keys[key] = value;
  }

  Iterable<String> get deviceKeys => _keys.keys;

  Iterable<String> get accountKeys =>
      deviceKeys.where((key) => key.contains(identity.namespace!));

  /// Another connection that holds the write lock until it is closed.
  sqlite.Database lock() {
    final holder = sqlite.sqlite3.open(file.path);
    unlockSqlCipherDatabase(holder, '12' * 32);
    return holder..execute('BEGIN IMMEDIATE');
  }

  /// A start that finds the account's deletion confirmed by the server. An
  /// earlier sign-out left its mark with the account's id.
  Future<void> deleteAccount(ProviderContainer app) async {
    await (await SharedPreferences.getInstance()).setString(
      '${SubscriptionSyncService.departurePendingPrefix}${identity.userId}',
      identity.userId!,
    );
    await app
        .read(localDataAccountErasureIntentPersistenceProvider)
        .create(identity);
    await resumePendingLocalAccountErasure(
      app,
      returnBlockedIdentity: true,
      deleteRemoteAccount: (_, {required bool retryHermesCleanup}) async {},
    );
  }

  Future<void> expectDeletionFinishes(ProviderContainer app) async {
    await deleteAccount(app);
    await expectDeleted(app);
  }

  /// Nothing of the account is left on the device, and the app works.
  Future<void> expectDeleted(ProviderContainer app) async {
    expect(app.read(localDataPartitionControllerProvider).isReady, isTrue);
    expect(app.read(localDataIdentityProvider).isGuest, isTrue);
    expect(
      await app.read(localDataAccountErasureIntentPersistenceProvider).read(),
      isNull,
    );
    expect(filesBeside(), isEmpty);
    expect(accountKeys, isEmpty);
    final settings = await SharedPreferences.getInstance();
    expect(
      settings.getKeys().where(
        (key) =>
            key.contains(identity.namespace!) || key.contains(identity.userId!),
      ),
      isEmpty,
    );
    await app.read(databaseProvider).customSelect('SELECT 1').get();
  }

  /// The process died after the commit receipt and before its cleanup.
  void commit() {
    final receipt = jsonDecode(secure.restoreTransaction!) as Map;
    journal = secure.restoreTransaction = jsonEncode({
      ...receipt,
      'phase': 'committed',
    });
  }

  /// The account's attachments on this device, by path and content.
  Future<Map<String, String>> attachments() async {
    final root = await AppDirectories.getHermesMediaDirectory(
      identity: identity,
    );
    return {
      if (root.existsSync())
        for (final file in root.listSync(recursive: true).whereType<File>())
          p.relative(file.path, from: root.path): _fingerprint(file),
    };
  }

  Map<String, List<int>> filesBeside() => {
    for (final entry in file.parent.listSync().whereType<File>())
      if (entry.path.startsWith(file.path) && !entry.path.endsWith('-shm'))
        entry.path: entry.readAsBytesSync(),
  };

  Future<Directory> liveMedia() =>
      AppDirectories.getHermesMediaDirectory(identity: identity);

  /// The previous media files a committed restore has still to remove.
  Future<List<Directory>> oldMedia() async {
    final live = await liveMedia();
    return [
      for (final entry in live.parent.listSync().whereType<Directory>())
        if (entry.path.startsWith('${live.path}.rollback.')) entry,
    ];
  }

  /// The restored data is open and nothing of the restore is left over.
  Future<void> expectRestored(ProviderContainer app) async {
    expect(
      await _titleOrRefusal(app.read(databaseProvider)),
      'candidate media database',
    );
    expect(filesBeside().keys.where(_isRestoreFile), isEmpty);
    expect(await oldMedia(), isEmpty);
    expect(deviceKeys, isNot(contains(contains(_journalSlot))));
  }

  Future<Map<String, String>> previousAttachments() async => {
    for (final file in (await oldMedia()).single.listSync().cast<File>())
      p.basename(file.path): _fingerprint(file),
  };

  void setSchemaVersion(int version, {File? target}) {
    final raw = sqlite.sqlite3.open((target ?? file).path);
    try {
      unlockSqlCipherDatabase(raw, '12' * 32);
      raw.execute('PRAGMA user_version = $version');
    } finally {
      raw.close();
    }
  }

  /// Leaves the installed database recognizable and its content unreadable.
  void damage() {
    final bytes = file.readAsBytesSync();
    file.writeAsBytesSync(bytes..fillRange(4096, bytes.length, 0xff));
  }

  /// SQLite's journal of a write the installed database never finished.
  Uint8List unfinishedWrite() {
    final raw = sqlite.sqlite3.open(file.path);
    try {
      unlockSqlCipherDatabase(raw, '12' * 32);
      raw
        ..execute('PRAGMA synchronous = OFF')
        ..execute('BEGIN IMMEDIATE')
        ..execute("UPDATE conversations SET title = 'half written'");
      return File('${file.path}-journal').readAsBytesSync();
    } finally {
      raw.close();
    }
  }

  /// Two starts in a row show the previous chats with their attachments.
  Future<void> expectPreviousReturns([Map<String, String>? attachments]) async {
    attachments ??= await previousAttachments();
    for (final start in ['first', 'second']) {
      final app = await restart(identity);
      expect(
        await _titleOrRefusal(app.read(databaseProvider)),
        'original media database',
        reason: '$start start',
      );
      expect(await this.attachments(), attachments, reason: '$start start');
      expect(filesBeside().keys.where(_isRestoreFile), isEmpty);
      expect(await oldMedia(), isEmpty);
      expect(deviceKeys, isNot(contains(contains(_journalSlot))));
      await _closeIfOpen(app.read(databaseProvider));
    }
  }

  /// Two starts in a row refuse, and change nothing on the device.
  Future<void> expectStaysShut() async {
    final before = (filesBeside(), journal, await attachments());
    for (final start in ['first', 'second']) {
      await expectLater(restart(identity), throwsA(anything), reason: start);
      expect(await openTitle(), isNull, reason: '$start start');
      expect(filesBeside(), before.$1, reason: '$start start');
      expect(journal, before.$2, reason: '$start start');
      expect(await attachments(), before.$3, reason: '$start start');
    }
  }

  /// The opener every screen uses. Null when it refused to open.
  Future<String?> openTitle() async {
    final database = AppDatabase(identity: identity);
    try {
      return await _titleOrRefusal(database);
    } finally {
      await _closeIfOpen(database);
    }
  }

  /// The app on this device with its production start-up, account switch,
  /// recovery and database. [onRecoveryReady] runs in a rebuild after the old
  /// database is retired and before recovery starts.
  ProviderContainer launch({
    LocalDataIdentity? signedIn,
    void Function(ProviderContainer container)? onRecoveryReady,
    void Function(ProviderContainer container)? onServiceRestarted,
  }) {
    // The production record of the owner, so its writes are part of the test.
    final owner = signedIn ?? identity;
    const slot = 'unboundchat.current_local_data_authenticated_user_id_v1';
    owner.isGuest ? _keys.remove(slot) : _keys[slot] = owner.userId!;
    final sync = _restoreSync();
    when(sync.beginLocalDataPartitionSwitch).thenAnswer((_) async {});
    when(sync.dispose).thenReturn(null);
    final scheduler = MockBackupScheduler();
    when(scheduler.rebindActiveIdentity).thenAnswer((_) async {});
    when(scheduler.unbindActiveIdentity).thenAnswer((_) async {});
    final syncAuth = MockSyncAuthService();
    when(syncAuth.isSyncEnabled).thenAnswer((_) async => false);
    late final ProviderContainer container;
    container = ProviderContainer(
      overrides: [
        agentBrowserSessionEngineProvider.overrideWithValue(
          RecordingBrowserProfileEngine(),
        ),
        localDataIdentityPersistenceProvider.overrideWithValue(
          SecureStorageLocalDataIdentityPersistence(),
        ),
        localDataPartitionHooksProvider.overrideWith(
          RiverpodLocalDataPartitionHooks.new,
        ),
        syncAuthProvider.overrideWithValue(syncAuth),
        syncServiceProvider.overrideWithValue(sync),
        tasksRepositoryProvider.overrideWithValue(ReminderTasksRepository()),
        taskReminderServiceProvider.overrideWithValue(
          AgentReminderService(
            channelName: () => 'test',
            channelDescription: () => 'test',
            platform: TargetPlatform.linux,
          ),
        ),
        settingsBackupSchedulerProvider.overrideWith((_) {
          onServiceRestarted?.call(container);
          return scheduler;
        }),
        backupServiceProvider.overrideWith((ref) {
          onRecoveryReady?.call(container);
          return BackupService(
            ref,
            secureStorage: ref.watch(secureStorageProvider),
          );
        }),
      ],
    );
    addTearDown(() async {
      if (container.exists(databaseProvider)) {
        await _closeIfOpen(container.read(databaseProvider));
      }
      container.dispose();
    });
    return container;
  }
}

/// A screen, or a service the restore itself starts again, that asks the new
/// graph for data while the restore still runs.
final class _ScreenDuringRestore {
  _ScreenDuringRestore(this.state) {
    onLog('phase=database_open_waiting', () {
      if (!_waits.isCompleted) _waits.complete();
    });
    addTearDown(AppLogger.instance.clearSessionSink);
  }

  final _OwedRollback state;
  final _waits = Completer<void>();
  final _onLog = <String, void Function()>{};
  var _restores = false;
  Future<String?>? screen;

  void onLog(String text, void Function() action) => _onLog[text] = action;

  Future<ProviderContainer> start(
    Future<String?> Function(AppDatabase database) ask, {
    bool service = false,
  }) async {
    void begin(ProviderContainer app) {
      if (_restores) screen ??= ask(app.read(databaseProvider));
    }

    final app = state.launch(
      onRecoveryReady: service ? null : begin,
      onServiceRestarted: service ? begin : null,
    );
    await startup.initializeStartupLocalDataIdentity(
      app,
      allowPersistedFallback: true,
    );
    return app;
  }

  /// True when [query] got its answer, false when it waits for the restore.
  Future<bool> answers(Future<Object?> query) =>
      Future.any([query.then((_) => true), _waits.future.then((_) => false)]);

  /// Whether somebody who asks for data only now gets an answer at once.
  Future<bool> opensNow() async {
    final waits = Completer<void>();
    onLog('phase=database_open_waiting', () {
      if (!waits.isCompleted) waits.complete();
    });
    final database = AppDatabase(identity: state.identity);
    try {
      return await Future.any([
        database.customSelect('SELECT 1').get().then((_) => true),
        waits.future.then((_) => false),
      ]);
    } finally {
      await _closeIfOpen(database);
    }
  }

  Future<RestoreResult> restore(ProviderContainer app) {
    AppLogger.instance.installSessionSink((line) {
      for (final MapEntry(:key, :value) in _onLog.entries) {
        if (line.contains(key)) value();
      }
    });
    _restores = true;
    return state.restore(app);
  }
}

/// The device's key store. [failJournal] is a passing fault, such as a locked
/// keyring, that hits only the restore journal.
final class _DeviceStore extends TestFlutterSecureStoragePlatform {
  _DeviceStore(super.data);
  bool failJournal = false;

  /// The whole key store does not answer while set.
  bool failAll = false;

  /// The next write is saved and still ends with an error.
  bool failWriteAfterSaving = false;
  bool keepJournal = false;

  /// Delays every read of the restore journal while set.
  Future<void>? journalDelay;
  int journalReads = 0;

  /// Run before the next journal read answers or journal write lands.
  Future<void> Function()? beforeJournalRead, beforeJournalWrite;

  /// Sees what every journal write is about to save, and may delay it.
  FutureOr<void> Function(String journal)? onJournalWrite;

  @override
  Future<void> delete({
    required String key,
    required Map<String, String> options,
  }) {
    if (keepJournal && key.contains(_journalSlot)) {
      throw StateError('synthetic key store fault');
    }
    return super.delete(key: key, options: options);
  }

  /// The one read of the restore journal, counted from 1, that fails.
  int? failingJournalRead;

  @override
  Future<String?> read({
    required String key,
    required Map<String, String> options,
  }) async {
    if (key.contains(_journalSlot)) {
      final before = beforeJournalRead;
      beforeJournalRead = null;
      journalReads++;
      await before?.call();
      if (failJournal || journalReads == failingJournalRead) {
        throw StateError('synthetic key store fault');
      }
      await journalDelay;
    }
    if (failAll) throw StateError('synthetic key store fault');
    return super.read(key: key, options: options);
  }

  @override
  Future<void> write({
    required String key,
    required String value,
    required Map<String, String> options,
  }) async {
    if (key.contains(_journalSlot)) {
      final before = beforeJournalWrite;
      beforeJournalWrite = null;
      await before?.call();
      await onJournalWrite?.call(value);
    }
    await super.write(key: key, value: value, options: options);
    if (failWriteAfterSaving) {
      failWriteAfterSaving = false;
      throw StateError('synthetic key store fault');
    }
  }
}

/// Null when the database refused because a restore is unfinished.
Future<String?> _titleOrRefusal(AppDatabase database) async {
  try {
    return (await database
            .customSelect('SELECT title FROM conversations')
            .getSingle())
        .read<String>('title');
  } on LocalDataWorkAdmissionException catch (error) {
    expect(error.reason, LocalDataWorkAdmissionReason.restoreUnfinished);
    return null;
  }
}

bool _isRestoreFile(String path) => path.contains('.restore-');

Iterable<String> _refusals(List<String> logs) =>
    logs.where((line) => line.contains('phase=database_open_refused'));

Iterable<String> _skippedRows(List<String> logs) =>
    logs.where((line) => line.contains('stage=database_rows_skipped'));

void _testOpenBeforeOwedRollback() {
  for (final owed in ['media', 'portable', 'workspace']) {
    test('opening first keeps the original an owed $owed rollback '
        'returns', () async {
      final state = await _OwedRollback.create(owed);
      final before = state.filesBeside();

      final opened = await state.openTitle();

      expect(state.rollback.existsSync(), isTrue, reason: 'original deleted');
      expect(state.filesBeside(), before);
      expect(opened, isNull);

      await _recover(state.secure, state.preferences);
      state.journal = state.secure.restoreTransaction;
      expect(state.secure.restoreTransaction, isNull);
      expect(state.file.readAsBytesSync(), state.original);
      expect(state.rollback.existsSync(), isFalse);
      expect(await state.openTitle(), 'original media database');
    });
  }

  for (final owed in ['media', 'portable', 'workspace']) {
    test('a cold start after a refused open returns the own database, '
        'owed $owed', () async {
      final state = await _OwedRollback.create(owed);
      final logs = captureServiceFailureLogs();
      final app = state.launch();
      app
          .read(localDataIdentityProvider.notifier)
          .setForTesting(state.identity);
      final early = app.read(databaseProvider);
      for (var query = 0; query < 3; query++) {
        expect(await _titleOrRefusal(early), isNull);
      }
      expect(_refusals(logs), hasLength(1));

      await startup.initializeStartupLocalDataIdentity(
        app,
        allowPersistedFallback: true,
      );

      expect(
        await _titleOrRefusal(app.read(databaseProvider)),
        'original media database',
      );
      expect(state.rollback.existsSync(), isFalse);
      expect(logs.where((line) => line.contains('.failed')), isEmpty);
      expect(
        logs.where((line) => line.contains('database_close.degraded')),
        isEmpty,
      );
    });

    test('signing in while a screen already reads returns the own database, '
        'owed $owed', () async {
      final state = await _OwedRollback.create(owed);
      final logs = captureServiceFailureLogs();
      AppDatabase? shown;
      Future<String?>? screen;
      final app = state.launch(
        signedIn: const LocalDataIdentity.guest(),
        onRecoveryReady: (app) {
          final database = app.read(databaseProvider);
          if (database.localDataIdentity != state.identity) return;
          screen ??= _titleOrRefusal(shown = database);
        },
      );
      await app.read(databaseProvider).customSelect('SELECT 1').get();

      expect(
        await activateAuthLocalDataIdentity(
          app.read,
          state.identity.userId,
          isCurrent: () => true,
        ),
        isTrue,
        reason: logs.join('\n'),
      );

      expect(await screen, isNull);
      expect(app.read(databaseProvider), same(shown));
      expect(await _titleOrRefusal(shown!), 'original media database');
      expect(_refusals(logs), hasLength(1));
    });
  }

  for (final (owed, own) in [
    ('media', true),
    ('portable', true),
    ('workspace', true),
    ('committed', false),
    ('forgotten', false),
  ]) {
    test('a slow first read during a sign-in never shows the wrong database, '
        'owed $owed', () async {
      final state = await _OwedRollback.create(own ? owed : 'media');
      if (owed == 'committed') state.commit();
      if (owed == 'forgotten') {
        state.journal = state.secure.restoreTransaction = null;
      }
      final logs = captureServiceFailureLogs();
      AppDatabase? shown;
      Future<String?>? screen;
      final app = state.launch(signedIn: const LocalDataIdentity.guest());
      await app.read(databaseProvider).customSelect('SELECT 1').get();
      // A live screen reads as soon as the account becomes current.
      app.listen(localDataIdentityProvider, (_, identity) {
        if (identity != state.identity) return;
        final released = Completer<void>();
        // Recovery does not wait for a read that may not open yet.
        state.device.journalDelay = released.future;
        final database = app.read(databaseProvider);
        shown = database;
        screen = _titleOrRefusal(database);
        Timer(const Duration(milliseconds: 200), released.complete);
      });

      expect(
        await activateAuthLocalDataIdentity(
          app.read,
          state.identity.userId,
          isCurrent: () => true,
        ),
        isTrue,
        reason: logs.join('\n'),
      );

      final right = own
          ? 'original media database'
          : 'candidate media database';
      expect(await screen, anyOf(isNull, right));
      expect(app.read(databaseProvider), same(shown));
      expect(await _titleOrRefusal(shown!), right);
      expect(state.rollback.existsSync(), isFalse);
      expect(
        logs.where((line) => line.contains('database_close.degraded')),
        isEmpty,
      );
    });
  }

  for (final entry in ['cold start', 'sign-in']) {
    test('a passing key store fault at $entry opens nothing and the next try '
        'succeeds', () async {
      final state = await _OwedRollback.create('media');
      final before = state.filesBeside();
      final app = state.launch(
        signedIn: entry == 'sign-in' ? const LocalDataIdentity.guest() : null,
      );
      Future<bool> enter() async {
        if (entry == 'sign-in') {
          return activateAuthLocalDataIdentity(
            app.read,
            state.identity.userId,
            isCurrent: () => true,
          );
        }
        final identity = await startup.initializeStartupLocalDataIdentity(
          app,
          allowPersistedFallback: true,
        );
        return identity == state.identity;
      }

      final faulty = AppDatabase(identity: state.identity);
      addTearDown(() => _closeIfOpen(faulty));
      state.device.failJournal = true;
      await expectLater(_titleOrRefusal(faulty), throwsStateError);
      if (entry == 'sign-in') {
        expect(await enter(), isFalse);
      } else {
        await expectLater(enter(), throwsA(anything));
      }
      expect(state.filesBeside(), before);

      state.device.failJournal = false;
      if (entry == 'sign-in') {
        await app
            .read(localDataPartitionControllerProvider.notifier)
            .retryFailedOperation();
      } else {
        expect(await enter(), isTrue);
      }
      expect(app.read(localDataPartitionControllerProvider).isReady, isTrue);
      expect(
        await _titleOrRefusal(app.read(databaseProvider)),
        'original media database',
      );
      // The connection that met the fault opened nothing, so it still works.
      expect(faulty.openFailure, isNull);
      expect(await _titleOrRefusal(faulty), 'original media database');
    });
  }

  test('a journal that never becomes readable stops the start and keeps both '
      'databases', () async {
    final state = await _OwedRollback.create('media');
    final before = state.filesBeside();
    final logs = captureServiceFailureLogs();
    state.journal = '{"apiKeys":"synthetic-secret"';
    final app = state.launch();

    for (var press = 0; press < 2; press++) {
      await expectLater(
        startup.initializeStartupLocalDataIdentity(
          app,
          allowPersistedFallback: true,
        ),
        throwsA(press == 0 ? isA<BackupException>() : isA<StateError>()),
      );
      expect(await _titleOrRefusal(app.read(databaseProvider)), isNull);
      expect(state.filesBeside(), before);
    }
    expect(_refusals(logs), isNotEmpty);
    expect(logs.join('\n'), isNot(contains('synthetic-secret')));

    // The parser's own error would carry the journal and its API keys.
    final withoutText = isA<FormatException>()
        .having((error) => error.source, 'source', isNull)
        .having((error) => '$error', 'text', isNot(contains('secret')));
    final service = app.read(backupServiceProvider);
    await expectLater(
      service.protectCommittedMediaRestore(),
      throwsA(withoutText),
    );
    Object? stopped;
    await app
        .read(localDataPartitionControllerProvider.notifier)
        .runQuiescentMaintenance(
          expectedIdentity: state.identity,
          isCurrent: () => true,
          mutate: () =>
              service.recoverPendingRestore().onError<Object>((error, stack) {
                stopped = error;
                Error.throwWithStackTrace(error, stack);
              }),
          finalize: () async {},
        );
    expect(
      stopped,
      isA<BackupException>().having(
        (error) => error.originalError,
        'originalError',
        withoutText,
      ),
    );
  });

  test('a background schedule wake keeps the original and runs its due job '
      'after recovery', () async {
    final state = await _OwedRollback.create('media');
    final before = state.filesBeside();
    final logs = captureServiceFailureLogs();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      SchedulePlatform.channel,
      (call) async => call.method == 'timeZone' ? 'UTC' : null,
    );
    addTearDown(
      () => messenger.setMockMethodCallHandler(SchedulePlatform.channel, null),
    );
    final wake = createAgentScheduleHeadlessContainer(
      overrides: [
        localDataIdentityPersistenceProvider.overrideWithValue(
          MemoryIdentityPersistence()..value = state.identity,
        ),
        runtimeScheduleTargetPlatformProvider.overrideWithValue(
          TargetPlatform.android,
        ),
        freeTierAdmissionProvider.overrideWith((ref) async => null),
        workspaceFileStoreProvider.overrideWith(
          (ref) async => FakeWorkspaceFileStore(),
        ),
        runtimeScheduleMigrationProvider.overrideWith((ref) async {}),
      ],
    );
    addTearDown(() async {
      await _closeIfOpen(wake.read(databaseProvider));
      wake.dispose();
    });

    final waking = runAgentScheduleHeadless(
      wake,
      trigger: ScheduleRunTrigger.androidWorker,
    );
    while (_refusals(logs).isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    await expectLater(
      wake.read(databaseProvider).customSelect('SELECT 1').get(),
      throwsA(
        predicate<Object>(
          (error) =>
              scheduleTickErrorEvent(error) ==
              LogEvents.agentRuntimeCronTickCancelled,
        ),
      ),
    );
    expect(state.filesBeside(), before);

    await _recover(state.secure, state.preferences);
    state.journal = null;
    await waking;

    final database = wake.read(databaseProvider);
    expect(await _titleOrRefusal(database), 'original media database');
    final job = await database.select(database.agentScheduleJobs).getSingle();
    expect(
      (await AgentScheduleJobRepository(
        database,
      ).occurrences(job.id)).single.trigger,
      ScheduleRunTrigger.androidWorker.name,
    );
    expect(_refusals(logs), hasLength(1));
  });

  for (final (name, change) in <(String, String Function(String))>[
    ('unreadable', (_) => '{'),
    ('committed without a record', (_) => '{"phase":"committed"}'),
    (
      "another account's committed",
      (receipt) => jsonEncode({
        ...jsonDecode(receipt) as Map,
        'phase': 'committed',
        'identity': 'other-account',
      }),
    ),
  ]) {
    test('$name restore journal opens and deletes nothing, and recovery '
        'finishes once the journal is intact again', () async {
      final state = await _OwedRollback.create('media');
      final before = state.filesBeside();
      final receipt = state.secure.restoreTransaction!;

      state.journal = change(receipt);
      expect(await state.openTitle(), isNull);
      expect(state.filesBeside(), before);

      state.journal = receipt;
      await _recover(state.secure, state.preferences);
      state.journal = null;
      expect(await state.openTitle(), 'original media database');
    });
  }

  test('a committed restore opens its database once recovery has cleaned '
      'up', () async {
    final state = await _OwedRollback.create('media');
    state.commit();
    final before = state.filesBeside();
    expect(await state.openTitle(), isNull);
    expect(state.filesBeside(), before);

    final app = state.launch();
    await startup.initializeStartupLocalDataIdentity(
      app,
      allowPersistedFallback: true,
    );

    expect(
      await _titleOrRefusal(app.read(databaseProvider)),
      'candidate media database',
    );
    expect(state.filesBeside().keys.where(_isRestoreFile), isEmpty);
    expect(state.deviceKeys, isNot(contains(contains(_journalSlot))));
  });

  test('opening after a removed restore journal still removes the '
      'original', () async {
    final state = await _OwedRollback.create('media');
    state.journal = null;

    expect(await state.openTitle(), 'candidate media database');

    expect(state.rollback.existsSync(), isFalse);
    expect(_lowerSlots(state.file).any((slot) => slot.existsSync()), isFalse);
  });

  test('a new restore opens nothing before it knows the last one is '
      'finished', () async {
    final state = await _OwedRollback.create('media');
    final before = state.filesBeside();
    final app = state.launch();
    app.read(localDataIdentityProvider.notifier).setForTesting(state.identity);
    final database = app.read(databaseProvider);
    final gate = Completer<void>();
    state.device.journalDelay = gate.future;
    var done = false;
    Future<T> watch<T>(Future<T> work) => work.whenComplete(() => done = true);
    Future<void> until(int reads) async {
      while (!done && state.device.journalReads < reads) {
        await Future<void>.delayed(Duration.zero);
      }
    }

    final restoring = watch(state.restore(app));
    await until(1);
    expect(done, isFalse, reason: 'the restore never asked for the journal');
    final reading = watch(_titleOrRefusal(database));
    await until(2);
    gate.complete();

    expect(await reading, isNull);
    expect((await restoring).success, isFalse);
    expect(state.filesBeside(), before);
  });

  // Below, the restore stands still until the screen has asked for data, so the
  // order never depends on how fast this machine is.
  for (final passes in [true, false]) {
    test('a screen opens a restored database only after its check, which '
        '${passes ? 'passes' : 'fails'}', () async {
      final state = await _OwedRollback.create('media');
      final during = _ScreenDuringRestore(state);
      var openedEarly = false;
      final app = await during.start((database) {
        final screen = _titleOrRefusal(database);
        state.device.beforeJournalRead = () async {
          openedEarly = await during.answers(screen);
          state.device.failJournal = !passes;
        };
        return screen;
      });
      final before = await _titleOrRefusal(app.read(databaseProvider));
      during.onLog('stage=recovering_previous_database', () {
        state.device.failJournal = false;
      });

      final result = await during.restore(app);

      expect(openedEarly, isFalse, reason: 'opened during its check');
      expect(result.success, passes, reason: result.error);
      expect(await during.screen, passes ? 'candidate media database' : null);
      expect(
        await _titleOrRefusal(app.read(databaseProvider)),
        passes ? 'candidate media database' : before,
      );
    });
  }

  for (final (who, service, late) in [
    ('a screen saves', false, false),
    ('a service started by the restore saves at once', true, false),
    ('a service started by the restore saves before its end', true, true),
  ]) {
    test('what $who lands in the restored database', () async {
      final state = await _OwedRollback.create('media');
      final during = _ScreenDuringRestore(state);
      var savedEarly = false;
      bool? savedByLastCheck, opensByLastCheck;
      final app = await during.start((database) {
        final begins = Completer<void>();
        if (!late) begins.complete();
        Future<String> save() async {
          await begins.future;
          await database.customUpdate(
            "UPDATE conversations SET title = 'saved meanwhile'",
          );
          return 'saved';
        }

        final saving = save();
        var saved = false;
        unawaited(saving.then((_) => saved = true));
        // This is written right after the last check of the installed file.
        state.device.onJournalWrite = (journal) async {
          if (opensByLastCheck != null ||
              !journal.contains('"mediaPhase":"committed"')) {
            return;
          }
          opensByLastCheck = await during.opensNow();
          savedByLastCheck = saved;
        };
        // The last check of the installed file follows this write.
        state.device.beforeJournalWrite = () async {
          if (late) begins.complete();
          savedEarly = await during.answers(saving);
        };
        return saving;
      }, service: service);

      final result = await during.restore(app);

      expect(savedEarly, isFalse, reason: 'changed the file before its check');
      expect(
        (saved: savedByLastCheck, opens: opensByLastCheck),
        (saved: false, opens: false),
        reason: 'let go before the last check was over',
      );
      expect(result.success, isTrue, reason: result.error);
      expect(await during.screen, 'saved');
      expect(
        await _titleOrRefusal(app.read(databaseProvider)),
        'saved meanwhile',
      );
    });
  }

  // Another program on the device keeps the installed file busy for a moment:
  // from recovery's check, from the first opening, from the last check, or once
  // the restore is on record in the journal. An early one is over by the last
  // check. Nothing but the chats can then tell that the restore did not stay.
  const early = [
    'provider_rebuild.started provider=backup_service',
    'provider_rebuild.started provider=database_workspace_recovery',
  ];
  for (final (guest, media, busyFrom) in [
    for (final guest in [false, true]) ...[
      for (final step in early) (guest, false, step),
      (guest, !guest, 'stage=finalizing_restore status=started'),
      (guest, !guest, '"${guest ? 'phase' : 'mediaPhase'}":"committed"'),
    ],
  ]) {
    test('a restore says what it did when the file is busy, '
        '${guest ? 'guest' : 'account'}${media ? ' with media' : ''}, '
        'from $busyFrom', () async {
      final state = await _OwedRollback.create('media');
      final app = state.launch();
      await startup.initializeStartupLocalDataIdentity(
        app,
        allowPersistedFallback: true,
      );
      if (guest) {
        await state.becomeGuestWithBackup(app);
      } else if (!media) {
        await state.leaveChatsOnlyBackup(app);
      }
      final identity = app.read(localDataIdentityProvider);
      final file = await AppDatabase.getDatabaseFile(identity: identity);
      final key = await DatabaseEncryptionManager.instance.readKey(identity);
      final before = await _titleOrRefusal(app.read(databaseProvider));
      final attachments = await state.attachments();
      expect(attachments, isNotEmpty);
      sqlite.Database? busy;
      void occupy(String line) {
        if (busy != null || !line.contains(busyFrom)) return;
        busy = sqlite.sqlite3.open(file.path);
        unlockSqlCipherDatabase(busy!, key!);
        busy!.execute('BEGIN EXCLUSIVE');
      }

      state.device.onJournalWrite = occupy;
      AppLogger.instance.installSessionSink((line) {
        if (line.contains('stage=rebuilding_providers status=failed') ||
            line.contains(
              'stage=finalizing_restore '
              'status=${early.contains(busyFrom) ? 'started' : 'failed'}',
            )) {
          busy?.close();
        }
        occupy(line);
      });
      addTearDown(AppLogger.instance.clearSessionSink);

      final result = await state.restore(app);

      expect(busy, isNotNull, reason: 'the file was never busy');
      expect(result.success, busyFrom.startsWith('"'), reason: result.error);
      busy!.close();
      state.device.onJournalWrite = null;
      expect(app.read(localDataPartitionControllerProvider).isReady, isTrue);
      final shown = await _titleOrRefusal(app.read(databaseProvider));
      printOnFailure('success=${result.success} ${result.error} shown=$shown');
      expect(shown, result.success ? 'candidate media database' : before);
      final saved = await app
          .read(databaseProvider)
          .customUpdate("UPDATE conversations SET title = 'written after'")
          .then((_) => true, onError: (_) => false);
      await _closeIfOpen(app.read(databaseProvider));
      final next = state.launch(signedIn: identity);
      await startup.initializeStartupLocalDataIdentity(
        next,
        allowPersistedFallback: true,
      );
      // Chats and attachments come from the backup together, or stay together.
      expect(
        (
          saved: saved,
          chats: await _titleOrRefusal(next.read(databaseProvider)),
          previousAttachments: mapEquals(
            await state.attachments(),
            attachments,
          ),
        ),
        (
          saved: true,
          chats: 'written after',
          previousAttachments: !media || !result.success,
        ),
      );
    });
  }

  for (final guest in [false, true]) {
    test('the previous database returns while the installed file stays busy, '
        '${guest ? 'guest' : 'account'}', () async {
      final state = await _OwedRollback.create('media');
      final app = state.launch();
      await startup.initializeStartupLocalDataIdentity(
        app,
        allowPersistedFallback: true,
      );
      if (guest) await state.becomeGuestWithBackup(app);
      final identity = app.read(localDataIdentityProvider);
      final file = await AppDatabase.getDatabaseFile(identity: identity);
      final before = await _titleOrRefusal(app.read(databaseProvider));
      final attachments = await state.attachments();
      final key = await DatabaseEncryptionManager.instance.readKey(identity);
      final logs = <String>[];
      sqlite.Database? busy;
      AppLogger.instance.installSessionSink((line) {
        logs.add(line);
        if (busy != null ||
            !line.contains('stage=finalizing_restore status=started')) {
          return;
        }
        busy = sqlite.sqlite3.open(file.path);
        unlockSqlCipherDatabase(busy!, key!);
        // The unfinished write leaves its own journal beside the file.
        busy!
          ..execute('BEGIN EXCLUSIVE')
          ..execute("UPDATE conversations SET title = 'half written'");
        expect(File('${file.path}-journal').existsSync(), isTrue);
      });
      addTearDown(AppLogger.instance.clearSessionSink);

      final result = await state.restore(app);

      expect(result.success, isFalse);
      expect(app.read(localDataPartitionControllerProvider).isReady, isTrue);
      expect(
        logs.where((line) => line.contains('stage=discarded_database_traces')),
        hasLength(1),
      );
      expect(await _titleOrRefusal(app.read(databaseProvider)), before);
      // The discarded file is gone with all that belonged to it.
      await _closeIfOpen(app.read(databaseProvider));
      expect(
        file.parent.listSync().map((entry) => entry.path),
        isNot(contains(startsWith('${file.path}-'))),
      );
      expect(
        file.parent.listSync().map((entry) => entry.path),
        isNot(contains(startsWith('${file.path}.restore-'))),
      );
      busy!.close();
      final next = state.launch(signedIn: identity);
      await startup.initializeStartupLocalDataIdentity(
        next,
        allowPersistedFallback: true,
      );
      expect(await _titleOrRefusal(next.read(databaseProvider)), before);
      expect(await state.attachments(), attachments);
    });
  }

  // What can stop the return of the previous database, once the restore failed.
  const failed = 'stage=finalizing_restore status=failed';
  const returning = 'stage=recovering_previous_database status=started';
  for (final guest in [false, true]) {
    for (final (fault, from, until) in [
      ('the key store is out', 'stage=finalizing_restore status=started', null),
      (
        'the key store misses the first opening',
        'provider_rebuild.started provider=database_workspace_recovery',
        'stage=rebuilding_providers status=failed',
      ),
      ('the installed file cannot be deleted', returning, null),
      ('no step of the return can be recorded', failed, null),
    ]) {
      test('a failed restore ends with the previous database after a restart '
          'when $fault, ${guest ? 'guest' : 'account'}', () async {
        final state = await _OwedRollback.create('media');
        final app = state.launch();
        await startup.initializeStartupLocalDataIdentity(
          app,
          allowPersistedFallback: true,
        );
        if (guest) await state.becomeGuestWithBackup(app);
        final identity = app.read(localDataIdentityProvider);
        addTearDown(() => state.forgetRun(identity));
        final file = await AppDatabase.getDatabaseFile(identity: identity);
        final before = await _titleOrRefusal(app.read(databaseProvider));
        final attachments = await state.attachments();
        final key = await DatabaseEncryptionManager.instance.readKey(identity);
        final keys = fault.startsWith('the key store');
        final unrecorded = from == failed;
        void disturb({required bool on}) {
          if (keys) {
            state.device.failAll = on;
          } else {
            final mode = on ? 'u-w' : 'u+w';
            expect(
              Process.runSync('chmod', [mode, file.parent.path]).exitCode,
              0,
            );
          }
        }

        addTearDown(() => disturb(on: false));
        final logs = <String>[];
        sqlite.Database? busy;
        AppLogger.instance.installSessionSink((line) {
          logs.add(line);
          // Where the fault itself does not fail the restore, a busy file does.
          if (!keys &&
              line.contains('stage=finalizing_restore status=started')) {
            busy = sqlite.sqlite3.open(file.path);
            unlockSqlCipherDatabase(busy!, key!);
            busy!.execute('BEGIN EXCLUSIVE');
          }
          if (line.contains(from)) disturb(on: true);
          if (until != null && line.contains(until)) disturb(on: false);
        });
        addTearDown(AppLogger.instance.clearSessionSink);

        final result = await state.restore(app);

        AppLogger.instance.clearSessionSink();
        disturb(on: false);
        busy?.close();
        expect(result.success, isFalse);
        expect(app.read(localDataPartitionControllerProvider).isReady, isFalse);
        expect(
          logs.where((line) => line.contains('phase=return_not_recorded')),
          hasLength(unrecorded ? 1 : 0),
        );
        await _closeIfOpen(app.read(databaseProvider));
        for (final start in ['first', 'second']) {
          final next = await state.restart(identity);
          // Without the record a start cannot know that the restore failed.
          expect(
            await _titleOrRefusal(next.read(databaseProvider)),
            unrecorded ? 'candidate media database' : before,
            reason: '$start start',
          );
          expect(
            mapEquals(await state.attachments(), attachments),
            guest || !unrecorded,
            reason: '$start start',
          );
          expect(
            await next
                .read(databaseProvider)
                .customUpdate('UPDATE conversations SET title = title'),
            1,
          );
          await _closeIfOpen(next.read(databaseProvider));
        }
      });
    }

    for (final (moment, from) in [
      (
        'before its first opening',
        'provider_rebuild.started provider=database_workspace_recovery',
      ),
      ('before its last check', 'stage=finalizing_restore status=started'),
      ('after its content was checked', null),
    ]) {
      for (final fault in ['vanishes', 'is emptied', 'is created anew']) {
        test('the previous chats return when the installed database $fault '
            '$moment, ${guest ? 'guest' : 'account'}', () async {
          final state = await _OwedRollback.create('media');
          final app = state.launch();
          await startup.initializeStartupLocalDataIdentity(
            app,
            allowPersistedFallback: true,
          );
          if (guest) await state.becomeGuestWithBackup(app);
          final identity = app.read(localDataIdentityProvider);
          addTearDown(() => state.forgetRun(identity));
          final file = await AppDatabase.getDatabaseFile(identity: identity);
          final before = await _titleOrRefusal(app.read(databaseProvider));
          expect(before, isNot('candidate media database'));
          final attachments = await state.attachments();
          final key = await DatabaseEncryptionManager.instance.readKey(
            identity,
          );
          var disturbed = false;
          void disturb() {
            if (disturbed) return;
            disturbed = true;
            // A guest's database is encrypted too, so it has its own salt.
            expect(
              ascii.decode(
                file.readAsBytesSync().sublist(0, 6),
                allowInvalid: true,
              ),
              isNot('SQLite'),
            );
            if (fault == 'is emptied') return file.writeAsBytesSync([]);
            file.deleteSync();
            if (fault == 'vanishes') return;
            for (final suffix in ['-wal', '-shm']) {
              final sidecar = File('${file.path}$suffix');
              if (sidecar.existsSync()) sidecar.deleteSync();
            }
            // Healthy and of the right version, but not the restored one.
            final other = sqlite.sqlite3.open(file.path);
            unlockSqlCipherDatabase(other, key!);
            other
              ..execute('CREATE TABLE other (id INTEGER)')
              ..userVersion = AppDatabase.currentSchemaVersion
              ..close();
          }

          if (from == null) {
            state.device.onJournalWrite = (journal) {
              if (journal.contains('"phase":"databaseInstalled"')) disturb();
            };
          } else {
            AppLogger.instance.installSessionSink((line) {
              if (line.contains(from)) disturb();
            });
          }
          addTearDown(AppLogger.instance.clearSessionSink);

          final result = await state.restore(app);

          AppLogger.instance.clearSessionSink();
          expect(disturbed, isTrue);
          expect(result.success, isFalse);
          expect(
            app.read(localDataPartitionControllerProvider).isReady,
            isTrue,
          );
          expect(await _titleOrRefusal(app.read(databaseProvider)), before);
          expect(await state.attachments(), attachments);
          await _closeIfOpen(app.read(databaseProvider));
          for (final start in ['first', 'second']) {
            final next = await state.restart(identity);
            expect(
              await _titleOrRefusal(next.read(databaseProvider)),
              before,
              reason: '$start start',
            );
            expect(await state.attachments(), attachments, reason: start);
            await _closeIfOpen(next.read(databaseProvider));
          }
        });
      }
    }

    test('a success that was saved but reported as an error still finishes, '
        '${guest ? 'guest' : 'account'}', () async {
      final state = await _OwedRollback.create('media');
      final app = state.launch();
      await startup.initializeStartupLocalDataIdentity(
        app,
        allowPersistedFallback: true,
      );
      if (guest) await state.becomeGuestWithBackup(app);
      final identity = app.read(localDataIdentityProvider);
      addTearDown(() => state.forgetRun(identity));
      state.device.onJournalWrite = (journal) {
        if (!journal.contains(
          '"${guest ? 'phase' : 'mediaPhase'}":"committed"',
        )) {
          return;
        }
        state.device.onJournalWrite = null;
        state.device.failWriteAfterSaving = true;
      };

      final result = await state.restore(app);

      expect(state.device.failWriteAfterSaving, isFalse);
      expect(result.success, isTrue, reason: '${result.error}');
      expect(state.journal, isNull);
      await _closeIfOpen(app.read(databaseProvider));
      for (final start in ['first', 'second']) {
        final next = await state.restart(identity);
        expect(
          await _titleOrRefusal(next.read(databaseProvider)),
          'candidate media database',
          reason: '$start start',
        );
        await _closeIfOpen(next.read(databaseProvider));
      }
    });
  }

  for (final guest in [true, false]) {
    test('an installed database emptied right after its success was recorded '
        'keeps the previous copy, ${guest ? 'guest' : 'account'}', () async {
      final state = await _OwedRollback.create('media');
      final app = await state.restart(state.identity);
      if (guest) await state.becomeGuestWithBackup(app);
      final identity = app.read(localDataIdentityProvider);
      addTearDown(() => state.forgetRun(identity));
      final file = await AppDatabase.getDatabaseFile(identity: identity);
      final before = await _titleOrRefusal(app.read(databaseProvider));
      final attachments = await state.attachments();
      state.device.onJournalWrite = (journal) {
        if (!journal.contains(
          '"${guest ? 'phase' : 'mediaPhase'}":"committed"',
        )) {
          return;
        }
        state.device.onJournalWrite = null;
        file.writeAsBytesSync([]);
      };

      expect((await state.restore(app)).success, isFalse);

      expect(state.device.onJournalWrite, isNull);
      if (!guest) {
        // Only a new process may decide to undo a recorded success.
        expect((jsonDecode(state.journal!) as Map)['mediaPhase'], 'committed');
      }
      await _closeIfOpen(app.read(databaseProvider));
      expect(File('${file.path}.restore-rollback').existsSync(), isTrue);
      for (final start in ['first', 'second']) {
        final next = await state.restart(identity);
        expect(
          await _titleOrRefusal(next.read(databaseProvider)),
          before,
          reason: '$start start',
        );
        expect(await state.attachments(), attachments, reason: start);
        await _closeIfOpen(next.read(databaseProvider));
      }
    });
  }

  test('a restore on record keeps its database, so its traces still stop the '
      'close', () async {
    final state = await _OwedRollback.create('media');
    final app = state.launch();
    await startup.initializeStartupLocalDataIdentity(
      app,
      allowPersistedFallback: true,
    );
    final folder = state.file.parent.path;
    void writable(String mode) =>
        expect(Process.runSync('chmod', [mode, folder]).exitCode, 0);
    addTearDown(() => writable('u+w'));
    sqlite.Database? busy;
    // The clean-up of the recovery copy fails once.
    state.device.onJournalWrite = (journal) {
      if (busy != null || !journal.contains('"mediaPhase":"committed"')) return;
      busy = state.lock();
      writable('u-w');
    };
    AppLogger.instance.installSessionSink((line) {
      if (line.contains('stage=recovering_previous_database status=started')) {
        writable('u+w');
      }
    });
    addTearDown(AppLogger.instance.clearSessionSink);

    final result = await state.restore(app);

    busy!.close();
    expect(app.read(localDataPartitionControllerProvider).isReady, isFalse);
    printOnFailure('${result.success} ${result.error}');
    final next = state.launch();
    await startup.initializeStartupLocalDataIdentity(
      next,
      allowPersistedFallback: true,
    );
    expect(
      await _titleOrRefusal(next.read(databaseProvider)),
      'candidate media database',
    );
  });

  test('signing out during the check waits for the restore', () async {
    final state = await _OwedRollback.create('media');
    final during = _ScreenDuringRestore(state);
    late final ProviderContainer app;
    late final Future<bool> signedOut;
    app = await during.start((database) {
      final screen = _titleOrRefusal(database);
      state.device.beforeJournalRead = () async {
        await during.answers(screen);
        signedOut = activateAuthLocalDataIdentity(
          app.read,
          null,
          isCurrent: () => true,
        );
      };
      return screen;
    });

    final result = await during.restore(app);

    expect(result.success, isTrue, reason: result.error);
    expect(await during.screen, 'candidate media database');
    expect(await signedOut, isTrue);
    expect(app.read(localDataIdentityProvider).isGuest, isTrue);
    await app.read(databaseProvider).customSelect('SELECT 1').get();
  });

  for (final keepsJournal in [false, true]) {
    test('a restore in the running app is never refused its own database, '
        'journal deletion ${keepsJournal ? 'fails' : 'works'}', () async {
      final state = await _OwedRollback.create('media');
      final screens = <Future<String?>>[];
      final app = state.launch(
        onRecoveryReady: (app) =>
            screens.add(_titleOrRefusal(app.read(databaseProvider))),
      );
      await startup.initializeStartupLocalDataIdentity(
        app,
        allowPersistedFallback: true,
      );
      await Future.wait(screens);
      screens.clear();
      final logs = captureServiceFailureLogs();
      state.device.keepJournal = keepsJournal;

      final result = await app
          .read(backupServiceProvider)
          .restoreFromFile(
            filePath: state.root
                .listSync(recursive: true)
                .whereType<File>()
                .singleWhere((file) => file.path.endsWith('.unboundbackup'))
                .path,
            securityKey: 'restore-password',
          );

      expect(result.success, isTrue, reason: result.error);
      expect(await Future.wait(screens), everyElement(isNotNull));
      expect(screens, isNotEmpty);
      expect(_refusals(logs), isEmpty);
      expect(
        state.deviceKeys.any((key) => key.contains(_journalSlot)),
        keepsJournal,
      );
      expect(
        await _titleOrRefusal(app.read(databaseProvider)),
        'candidate media database',
      );
      if (!keepsJournal) return;

      // Whoever enters the account next removes the finished journal first.
      await _closeIfOpen(app.read(databaseProvider));
      state.device.keepJournal = false;
      final journal = state.journal;
      for (final entry in ['start', 'sign-in']) {
        state.journal = journal;
        expect(await state.openTitle(), isNull);
        final next = state.launch(
          signedIn: entry == 'sign-in' ? const LocalDataIdentity.guest() : null,
        );
        await startup.initializeStartupLocalDataIdentity(
          next,
          allowPersistedFallback: true,
        );
        if (entry == 'sign-in') {
          expect(
            await activateAuthLocalDataIdentity(
              next.read,
              state.identity.userId,
              isCurrent: () => true,
            ),
            isTrue,
          );
        }
        expect(
          await _titleOrRefusal(next.read(databaseProvider)),
          'candidate media database',
          reason: entry,
        );
        expect(state.deviceKeys, isNot(contains(contains(_journalSlot))));
      }
    });
  }

  for (final owed in ['media', 'portable', 'workspace', 'committed']) {
    test('a confirmed account deletion erases an unfinished restore, '
        'owed $owed', () async {
      final state = await _OwedRollback.create(
        owed == 'committed' ? 'media' : owed,
      );
      if (owed == 'committed') state.commit();
      expect(state.accountKeys, hasLength(greaterThan(1)));
      final logs = captureServiceFailureLogs();

      await state.expectDeletionFinishes(state.launch());

      expect(
        _skippedRows(logs).single,
        contains('errorCode=local_data_work_admission_blocked'),
      );
    });
  }

  test('a confirmed account deletion does not need to read the restore '
      'journal', () async {
    final state = await _OwedRollback.create('media');
    final logs = captureServiceFailureLogs();
    state.device.failJournal = true;
    final app = state.launch();

    await state.deleteAccount(app);

    // Only the guest's own restore check still waits for the key store.
    expect(app.read(localDataIdentityProvider).isGuest, isTrue);
    expect(state.filesBeside(), isEmpty);
    expect(state.accountKeys, isEmpty);
    state.device.failJournal = false;
    await app
        .read(localDataPartitionControllerProvider.notifier)
        .retryFailedOperation();
    await state.expectDeleted(app);
    expect(_skippedRows(logs).single, contains('errorType=StateError'));
    expect(_skippedRows(logs).single, isNot(contains('synthetic')));
  });

  // The purge removes the files in directory order and the key last, so a
  // process can die with any of them already gone.
  const parts = [
    '',
    '.restore-rollback',
    '.restore-journal.0',
    '.restore-journal.1',
  ];
  for (var gone = 0; gone <= 1 << parts.length; gone++) {
    final keyGone = gone == 1 << parts.length;
    final deleted = [
      for (final (index, part) in parts.indexed)
        if (keyGone || gone & (1 << index) != 0) part,
    ];
    final names = [
      for (final part in deleted) part.isEmpty ? 'database' : part.substring(1),
      if (keyGone) 'key',
    ];
    test('a confirmed account deletion finishes after the app died with '
        '${names.isEmpty ? 'nothing' : names.join(', ')} deleted', () async {
      final state = await _OwedRollback.create('media');
      for (final part in parts) {
        expect(File('${state.file.path}$part').existsSync(), isTrue);
      }
      // The purge of the files starts once the account's own keys are gone.
      await SecureStorageService(
        localDataIdentity: state.identity,
      ).deleteAccountNamespace();
      for (final part in deleted) {
        File('${state.file.path}$part').deleteSync();
      }
      if (keyGone) await AppDatabase.deleteEncryptionKey(state.identity);

      await state.expectDeletionFinishes(state.launch());
    });
  }

  test('a confirmed account deletion passes a database whose start-up writes '
      'fail', () async {
    final state = await _OwedRollback.create('media');
    await _recover(state.secure, state.preferences);
    state.journal = null;
    final app = state.launch();
    app.read(localDataIdentityProvider.notifier).setForTesting(state.identity);
    final database = app.read(databaseProvider);
    final holder = state.lock();
    addTearDown(holder.close);

    await state.expectDeletionFinishes(app);

    expect(database.hasOpened, isTrue, reason: 'the lock came too early');
  });

  test('a confirmed account deletion that fails in an open database keeps its '
      'files for the retry', () async {
    final state = await _OwedRollback.create('media');
    await _recover(state.secure, state.preferences);
    state.journal = null;
    final app = state.launch();
    app.read(localDataIdentityProvider.notifier).setForTesting(state.identity);
    expect(
      await _titleOrRefusal(app.read(databaseProvider)),
      'original media database',
    );
    final logs = captureServiceFailureLogs();
    final holder = state.lock();

    await state.deleteAccount(app);

    final partition = app.read(localDataPartitionControllerProvider.notifier);
    expect(app.read(localDataPartitionControllerProvider).isReady, isFalse);
    expect(state.file.existsSync(), isTrue);
    expect(_skippedRows(logs), isEmpty);
    holder.close();
    await partition.retryFailedOperation();
    await state.expectDeleted(app);
  });

  test('leaving an account with an unfinished restore keeps both databases '
      'for the next sign-in', () async {
    final state = await _OwedRollback.create('media');
    final before = state.filesBeside();
    final app = state.launch();
    app.read(localDataIdentityProvider.notifier).setForTesting(state.identity);
    expect(await _titleOrRefusal(app.read(databaseProvider)), isNull);
    Future<bool> activate(String? userId) =>
        activateAuthLocalDataIdentity(app.read, userId, isCurrent: () => true);

    expect(await activate(null), isTrue);
    expect(app.read(localDataIdentityProvider).isGuest, isTrue);
    expect(state.filesBeside(), before);

    expect(await activate(state.identity.userId), isTrue);
    expect(
      await _titleOrRefusal(app.read(databaseProvider)),
      'original media database',
    );
  });

  test('a first read that meets the close never opens the database', () async {
    final state = await _OwedRollback.create('media');
    state.journal = null;
    final before = state.filesBeside();
    final database = AppDatabase(identity: state.identity);

    final reading = expectLater(
      database.customSelect('SELECT 1').get(),
      throwsA(
        isA<LocalDataWorkAdmissionException>().having(
          (error) => error.reason,
          'reason',
          LocalDataWorkAdmissionReason.closed,
        ),
      ),
    );
    await database.close();
    await reading;

    expect(state.filesBeside(), before);
  });

  test('Try again returns the own database after a passing key store fault '
      'stopped a restore', () async {
    final state = await _OwedRollback.create('media');
    final app = state.launch();
    await startup.initializeStartupLocalDataIdentity(
      app,
      allowPersistedFallback: true,
    );
    // The first read admits the restore. The second one, after the old
    // database closed, must not leave the account shut.
    state.device
      ..journalReads = 0
      ..failingJournalRead = 2;

    expect((await state.restore(app)).success, isFalse);
    expect(app.read(localDataPartitionControllerProvider).isReady, isFalse);

    await app
        .read(localDataPartitionControllerProvider.notifier)
        .retryFailedOperation();
    expect(app.read(localDataPartitionControllerProvider).isReady, isTrue);
    expect(
      await _titleOrRefusal(app.read(databaseProvider)),
      'original media database',
    );
  });

  test('whoever signed in here before restores a backup with media', () async {
    final state = await _OwedRollback.create('media');
    final app = state.launch(signedIn: const LocalDataIdentity.guest());
    for (final user in [state.identity.userId, null, state.identity.userId]) {
      expect(
        await activateAuthLocalDataIdentity(
          app.read,
          user,
          isCurrent: () => true,
        ),
        isTrue,
      );
      await app.read(databaseProvider).customSelect('SELECT 1').get();
    }
    final before = await state.attachments();

    // Recovery compares the installed file byte for byte after it was opened,
    // so nothing may write to it before the restore is recorded.
    final result = await state.restore(app);
    expect(result.success, isTrue, reason: result.error);
    expect(
      await _titleOrRefusal(app.read(databaseProvider)),
      'candidate media database',
    );
    expect(await state.attachments(), isNot(before));
    expect(state.rollback.existsSync(), isFalse);
    expect(state.journal, isNull);
  });

  test('a sign-out does not wait for a finished restore whose journal '
      'stays', () async {
    final state = await _OwedRollback.create('media');
    final app = state.launch();
    await startup.initializeStartupLocalDataIdentity(
      app,
      allowPersistedFallback: true,
    );
    state.device.keepJournal = true;
    final result = await state.restore(app);
    expect(result.success, isTrue, reason: result.error);

    expect(
      await activateAuthLocalDataIdentity(
        app.read,
        null,
        isCurrent: () => true,
      ).timeout(const Duration(seconds: 12)),
      isTrue,
    );
    expect(app.read(localDataIdentityProvider).isGuest, isTrue);
    expect(state.deviceKeys, contains(contains(_journalSlot)));
  });

  test('Try again answers while the journal of a finished restore stays, and '
      'works once it goes', () async {
    final state = await _OwedRollback.create('media');
    state.commit();
    state.device.keepJournal = true;
    final app = state.launch(signedIn: const LocalDataIdentity.guest());
    await app.read(databaseProvider).customSelect('SELECT 1').get();

    expect(
      await activateAuthLocalDataIdentity(
        app.read,
        state.identity.userId,
        isCurrent: () => true,
      ),
      isFalse,
    );
    final partition = app.read(localDataPartitionControllerProvider.notifier);
    Future<bool> tryAgain() async {
      await partition.retryFailedOperation().timeout(
        const Duration(seconds: 12),
      );
      return app.read(localDataPartitionControllerProvider).isReady;
    }

    expect(await tryAgain(), isFalse);
    state.device.keepJournal = false;
    expect(await tryAgain(), isTrue);
    expect(
      await _titleOrRefusal(app.read(databaseProvider)),
      'candidate media database',
    );
    expect(state.deviceKeys, isNot(contains(contains(_journalSlot))));
  });

  for (final fault in ['a refused receipt', 'an unknown old media file']) {
    for (final next in ['a restart', 'Try again', 'signing out and in']) {
      test('$next opens the restored data after $fault stopped the cleanup of '
          'a committed restore', () async {
        final state = await _OwedRollback.create('media');
        final identity = state.identity;
        var app = await state.restart(identity);
        File? stray;
        state.device.onJournalWrite = (journal) async {
          if (!journal.contains('"mediaPhase":"committed"')) return;
          if (fault == 'an unknown old media file') {
            final old = (await state.oldMedia()).single;
            stray ??= File(p.join(old.path, 'stray'))..writeAsStringSync('x');
          } else if (journal.contains('"phase":"committed"')) {
            state.device.onJournalWrite = null;
            throw StateError('synthetic key store fault');
          }
        };
        expect((await state.restore(app)).success, isFalse);
        state.device.onJournalWrite = null;
        stray?.deleteSync();

        switch (next) {
          case 'a restart':
            await _closeIfOpen(app.read(databaseProvider));
            app = await state.restart(identity);
          case 'Try again':
            await app
                .read(localDataPartitionControllerProvider.notifier)
                .retryFailedOperation();
          default:
            for (final user in [null, identity.userId]) {
              expect(
                await activateAuthLocalDataIdentity(
                  app.read,
                  user,
                  isCurrent: () => true,
                ),
                isTrue,
              );
            }
        }

        await state.expectRestored(app);
      });
    }
  }

  test('an app update settles the restored chats and attachments before '
      'migrating their database', () async {
    final state = await _OwedRollback.create('committed');
    final attachments = await state.attachments();
    // Recreate the schema before notification sequences were added.
    final raw = sqlite.sqlite3.open(state.file.path);
    try {
      unlockSqlCipherDatabase(raw, '12' * 32);
      raw
        ..execute('DROP INDEX idx_hermes_desktop_notification_sequence')
        ..execute(
          'ALTER TABLE hermes_message_bindings '
          'DROP COLUMN desktop_notification_sequence',
        )
        ..execute('PRAGMA user_version = 73');
    } finally {
      raw.close();
    }
    final before = _fingerprint(state.file);
    var settled = false;
    await _recover(
      state.secure,
      state.preferences,
      afterCrashPoint: (point) {
        if (point == BackupRestoreCrashPoint.mediaCommitted) {
          expect(_fingerprint(state.file), before);
          settled = true;
        }
      },
    );
    expect(settled, isTrue);
    expect(state.secure.restoreTransaction, isNull);
    state.journal = null;
    final app = await state.restart(state.identity);
    await state.expectRestored(app);
    expect(await state.attachments(), attachments);
    final db = app.read(databaseProvider);
    expect(
      (await db.customSelect('PRAGMA user_version').getSingle()).read<int>(
        'user_version',
      ),
      AppDatabase.currentSchemaVersion,
    );
    expect(
      await db.columnExists(
        'hermes_message_bindings',
        'desktop_notification_sequence',
      ),
      isTrue,
    );
  });

  for (final phase in ['apiKeysApplied', 'databaseInstalled']) {
    test('cross-version media rebuild at $phase keeps later writes, keys '
        'and attachments', () async {
      final state = await _OwedRollback.create('candidateActive');
      final receipt = jsonDecode(state.secure.restoreTransaction!) as Map;
      expect(receipt['mediaPhase'], 'candidateActive');
      state.setSchemaVersion(73);
      _OwedRollback._edit(
        state.file,
        "UPDATE conversations SET title = 'later'",
      );
      expect(_fingerprint(state.file), isNot(receipt['candidateFingerprint']));
      final attachments = await state.attachments();
      state.secure.apiKeys['api_key_openrouter'] = 'later-value';
      state.secure.restoreTransaction = jsonEncode(
        receipt
          ..['phase'] = phase
          ..['apiKeysIncluded'] = true
          ..['oldApiKeys'] = {'api_key_openrouter': 'before'}
          ..['newApiKeys'] = {'api_key_openrouter': 'imported'},
      );
      await _recover(state.secure, state.preferences);
      expect(state.secure.apiKeys['api_key_openrouter'], 'later-value');
      expect(await state.attachments(), attachments);
      expect(state.secure.restoreTransaction, isNull);
      expect(state.rollback.existsSync(), isFalse);
      expect(await state.oldMedia(), isEmpty);
      state.journal = null;
      expect(await state.openTitle(), 'later');
    });
  }

  test(
    'cross-version media cleanup after lower cleanup never replays keys',
    () async {
      final state = await _OwedRollback.create('committed');
      state.setSchemaVersion(73);
      state.rollback.deleteSync();
      for (final slot in _lowerSlots(state.file)) {
        if (slot.existsSync()) slot.deleteSync();
      }
      state.secure.apiKeys['api_key_openrouter'] = 'later-value';
      state.secure.restoreTransaction = jsonEncode(
        (jsonDecode(state.secure.restoreTransaction!) as Map)
          ..['apiKeysIncluded'] = true
          ..['newApiKeys'] = {'api_key_openrouter': 'imported'},
      );
      final attachments = await state.attachments();
      await _recover(state.secure, state.preferences);
      expect(state.secure.apiKeys['api_key_openrouter'], 'later-value');
      expect(await state.attachments(), attachments);
      expect(state.secure.restoreTransaction, isNull);
      expect(await state.oldMedia(), isEmpty);
    },
  );

  for (final fault in ['missing active media', 'truncated retained media']) {
    test('older committed cleanup blocks on $fault', () async {
      final state = await _OwedRollback.create('committed');
      state.setSchemaVersion(73);
      state.commit();
      expect(await state.databaseReceipt(state.identity), 'installed');
      expect(state.rollback.existsSync(), isTrue);
      if (fault == 'missing active media') {
        _mediaFiles(await state.liveMedia()).stored.deleteSync();
      } else {
        _mediaFiles(
          (await state.oldMedia()).single,
        ).stored.writeAsBytesSync([1]);
      }
      await _expectBlockedImageTwice(
        state.root,
        state.secure,
        state.preferences,
      );
    });
  }

  for (final fault in [
    'damaged committed database',
    'damaged committed media database',
    'missing committed media database',
    'workspace missing',
    'media missing',
    'retained media unknown',
    'media rollback requested',
    'media rollback complete',
    'committed backup with a media rollback',
    'keys not yet applied',
    'older fallback only',
  ]) {
    test(
      'cross-version recovery preserves every file and receipt on $fault',
      () async {
        final committed =
            fault.contains('committed') || fault == 'retained media unknown';
        final state = await _OwedRollback.create(
          committed ? 'committed' : 'candidateActive',
        );
        final receipt = jsonDecode(state.secure.restoreTransaction!) as Map;
        if (fault != 'older fallback only') state.setSchemaVersion(73);
        if (committed || fault == 'older fallback only') {
          state.setSchemaVersion(73, target: state.rollback);
        }
        receipt['candidateFingerprint'] = _fingerprint(state.file);
        switch (fault) {
          case 'damaged committed database':
            receipt
              ..['phase'] = 'committed'
              ..remove('media')
              ..remove('mediaPhase');
            state.damage();
          case 'damaged committed media database':
            state.damage();
          case 'missing committed media database':
            state.file.deleteSync();
          case 'workspace missing':
          case 'older fallback only':
            ((receipt['assets'] as List).first as Map)['files'] = {
              'lost.txt': {'sha256': 'a' * 64, 'size': 3},
            };
            receipt
              ..remove('media')
              ..remove('mediaPhase');
          case 'media missing':
            (await state.liveMedia()).listSync().first.deleteSync();
          case 'retained media unknown':
            (await state.oldMedia()).single
                .listSync()
                .whereType<File>()
                .first
                .writeAsBytesSync([1]);
          case 'committed backup with a media rollback':
            receipt
              ..['phase'] = 'committed'
              ..['mediaPhase'] = 'rollbackRequested';
          case 'media rollback requested':
            receipt['mediaPhase'] = 'rollbackRequested';
          case 'media rollback complete':
            receipt['mediaPhase'] = 'rollbackComplete';
          case 'keys not yet applied':
            receipt['phase'] = 'preferencesApplied';
        }
        state.secure.restoreTransaction = jsonEncode(receipt);
        final before = _RestoreImage.capture(
          state.root,
          state.secure,
          state.preferences,
        );
        for (var attempt = 0; attempt < 2; attempt++) {
          await _expectRecoveryBlocked(state.secure, state.preferences);
          expect(state.secure.restoreTransaction, before.receipt);
          expect(state.secure.apiKeys, before.keys);
          expect(state.preferences.values, before.preferences);
          for (final entry in before.files.entries) {
            expect(
              File(entry.key).readAsBytesSync(),
              entry.value,
              reason: entry.key,
            );
          }
        }
      },
    );
  }

  for (final fault in ['missing', 'torn']) {
    test('a committed older restore keeps both pairs when the installed '
        'receipt is $fault', () async {
      final state = await _OwedRollback.create('committed');
      state.setSchemaVersion(73);
      final slot = _lowerSlots(
        state.file,
      ).singleWhere((slot) => _readLowerSlot(slot)['phase'] == 'installed');
      if (fault == 'missing') {
        slot.deleteSync();
      } else {
        slot.writeAsStringSync('{');
      }
      final previous = await state.previousAttachments();
      await state.expectStaysShut();
      expect(await state.previousAttachments(), previous);
    });
  }

  for (final version in [0, AppDatabase.currentSchemaVersion + 1]) {
    test('a restored database at unsupported schema $version leaves both '
        'copies intact', () async {
      final state = await _OwedRollback.create('committed');
      state.setSchemaVersion(version);
      final previous = await state.previousAttachments();
      await state.expectStaysShut();
      expect(await state.previousAttachments(), previous);
    });
  }

  test('a committed restore finishes after the app wrote to the database and '
      'only some of the old media files were removed', () async {
    final state = await _OwedRollback.create('committed');
    final old = (await state.oldMedia()).single.listSync();
    expect(old, hasLength(greaterThan(1)));
    old.first.deleteSync();

    await state.expectRestored(await state.restart(state.identity));
  });

  test('a committed restore from an older journal stays shut and keeps both '
      'databases', () async {
    final state = await _OwedRollback.create('committed');
    // It never promised that transfer authority was removed.
    state.journal = jsonEncode(
      (jsonDecode(state.journal!) as Map)
        ..['version'] = 3
        ..remove('portability'),
    );
    await state.expectStaysShut();
  });

  test('a restored database that is in use at the start waits for the next '
      'one', () async {
    final state = await _OwedRollback.create('committed');
    final other = sqlite.sqlite3.open(state.file.path);
    unlockSqlCipherDatabase(other, '12' * 32);
    other.execute('BEGIN EXCLUSIVE');
    try {
      await state.expectStaysShut();
    } finally {
      other.close();
    }

    await state.expectRestored(await state.restart(state.identity));
  });

  for (final cleaned in [false, true]) {
    test(
      'a restored database whose last write was cut off opens as it was '
      'before that write, ${cleaned ? 'without' : 'with'} the recovery copy',
      () async {
        final state = await _OwedRollback.create('committed');
        final before = state.file.readAsBytesSync();
        final unfinished = state.unfinishedWrite();
        state.file.writeAsBytesSync(before);
        File('${state.file.path}-journal').writeAsBytesSync(unfinished);
        if (cleaned) {
          state.rollback.deleteSync();
          for (final slot in _lowerSlots(state.file)) {
            if (slot.existsSync()) slot.deleteSync();
          }
        }

        await state.expectRestored(await state.restart(state.identity));
      },
    );
  }

  for (final (other, put) in <(String, void Function(_OwedRollback))>[
    (
      'the previous database',
      (state) => state.rollback.copySync(state.file.path),
    ),
    (
      'a new database under the same key',
      (state) {
        final copy = '${state.file.path}-copy';
        final raw = sqlite.sqlite3.open(copy);
        unlockSqlCipherDatabase(raw, '12' * 32);
        raw
          ..execute("ATTACH ? AS old KEY \"x'${'12' * 32}'\"", [
            state.file.path,
          ])
          ..select("SELECT sqlcipher_export('main', 'old')")
          ..execute('PRAGMA user_version = ${AppDatabase.currentSchemaVersion}')
          ..close();
        File(copy).renameSync(state.file.path);
      },
    ),
    (
      'a database under another key',
      (state) {
        state.file.deleteSync();
        final raw = sqlite.sqlite3.open(state.file.path);
        unlockSqlCipherDatabase(raw, '34' * 32);
        raw
          ..execute('CREATE TABLE other(id)')
          ..close();
      },
    ),
  ]) {
    for (final receipt in ['mediaPhase', 'phase']) {
      for (final kept in [true, false]) {
        test('nothing opens and nothing is deleted when $other took the place '
            'of a restored one, recorded in $receipt, ${kept ? 'with' : 'without'} '
            'the recovery copy', () async {
          final state = await _OwedRollback.create('committed');
          state.journal = jsonEncode(
            (jsonDecode(state.journal!) as Map)..[receipt] = 'committed',
          );
          put(state);
          if (!kept) state.rollback.deleteSync();

          await state.expectStaysShut();
        });
      }
    }
  }

  for (final saved in [false, true]) {
    test(
      'a restore whose key store fails right ${saved ? 'after' : 'before'} '
      'its success is saved ends with chats and attachments of one side',
      () async {
        final state = await _OwedRollback.create('media');
        final app = await state.restart(state.identity);
        expect(
          await _titleOrRefusal(app.read(databaseProvider)),
          'original media database',
        );
        final previous = await state.attachments();
        final device = state.device;
        final failsAt = saved
            ? '"phase":"committed"'
            : '"mediaPhase":"committed"';
        device.onJournalWrite = (journal) {
          if (!device.failJournal && !journal.contains(failsAt)) return;
          device.failJournal = device.keepJournal = true;
          throw StateError('synthetic key store fault');
        };

        expect((await state.restore(app)).success, isFalse);

        expect(device.failJournal, isTrue);
        device
          ..onJournalWrite = null
          ..failJournal = device.keepJournal = false;
        await _closeIfOpen(app.read(databaseProvider));
        if (saved) {
          await state.expectRestored(await state.restart(state.identity));
        } else {
          await state.expectPreviousReturns(previous);
        }
      },
    );
  }

  test('a recorded return brings back both the chats and the attachments, even '
      'when the restored database is healthy again', () async {
    final state = await _OwedRollback.create('committed');
    state.journal = jsonEncode(
      (jsonDecode(state.journal!) as Map)..['mediaPhase'] = 'rollbackRequested',
    );

    await state.expectPreviousReturns();
  });

  for (final loss in ['is missing', 'is empty', 'is damaged']) {
    test('the previous chats and attachments return when the database of a '
        'committed restore $loss', () async {
      final state = await _OwedRollback.create('committed');
      switch (loss) {
        case 'is missing':
          // The app was stopped in the middle of a write.
          final unfinished = state.unfinishedWrite();
          state.file.deleteSync();
          File('${state.file.path}-journal').writeAsBytesSync(unfinished);
        case 'is empty':
          state.file.writeAsBytesSync([]);
        default:
          state.damage();
      }
      await state.expectPreviousReturns();
    });
  }

  for (final (missing, damage) in [
    (
      'an unknown attachment is among the restored files',
      (_OwedRollback state) async {
        _mediaFiles(await state.liveMedia()).part.writeAsBytesSync([1]);
      },
    ),
    (
      'the last database receipt predates installation',
      (_OwedRollback state) async {
        _lowerSlots(state.file)
            .singleWhere((slot) => _readLowerSlot(slot)['phase'] == 'installed')
            .deleteSync();
        expect(await state.databaseReceipt(state.identity), 'rollbackReady');
      },
    ),
    (
      'only some of the previous attachments are left',
      (_OwedRollback state) async {
        (await state.oldMedia()).single.listSync().first.deleteSync();
      },
    ),
    (
      'the previous attachments are gone',
      (_OwedRollback state) async {
        (await state.oldMedia()).single.deleteSync(recursive: true);
      },
    ),
    (
      'the previous database is damaged',
      (_OwedRollback state) async {
        state.rollback.writeAsBytesSync(List.filled(8192, 7));
      },
    ),
    (
      'the database key is unreadable',
      (_OwedRollback state) async {
        state._keys.removeWhere((key, _) => key.contains('encryption_key'));
      },
    ),
  ]) {
    test('nothing opens when the database of a committed restore is lost and '
        '$missing', () async {
      final state = await _OwedRollback.create('committed');
      state.file.deleteSync();
      await damage(state);
      await state.expectStaysShut();
    });
  }

  test('rollback resumes after the last staged attachment was removed '
      'but its directory remains', () async {
    final state = await _OwedRollback.create('media');
    final media = (jsonDecode(state.journal!) as Map)['media'] as Map;
    final live = await state.liveMedia();
    final stage = Directory('${live.path}.stage.${media['operationToken']}')
      ..createSync();

    await state.expectPreviousReturns();
    expect(stage.existsSync(), isFalse);
  });

  // Each step of the return, as the app leaves it when it stops right there.
  final steps = <(String, Future<void> Function(_OwedRollback))>[
    (
      'the return was recorded',
      (state) async {
        state.damage();
        state.journal = jsonEncode(
          (jsonDecode(state.journal!) as Map)
            ..['mediaPhase'] = 'rollbackRequested',
        );
      },
    ),
    ('the lost database was removed', (state) async => state.file.deleteSync()),
    (
      'the previous database returned',
      (state) async {
        state.rollback.renameSync(state.file.path);
      },
    ),
    (
      'half of the database receipt was removed',
      (state) async {
        _lowerSlots(state.file).firstWhere((s) => s.existsSync()).deleteSync();
      },
    ),
    (
      'the database receipt was removed',
      (state) async {
        for (final slot in _lowerSlots(state.file)) {
          if (slot.existsSync()) slot.deleteSync();
        }
      },
    ),
    (
      'a restored attachment was removed',
      (state) async {
        (await state.liveMedia()).listSync().first.deleteSync();
      },
    ),
    (
      'the restored attachments were removed',
      (state) async {
        (await state.liveMedia()).deleteSync(recursive: true);
      },
    ),
    (
      'the previous attachments returned',
      (state) async {
        (await state.oldMedia()).single.renameSync(
          (await state.liveMedia()).path,
        );
      },
    ),
    (
      'the return of the attachments was recorded',
      (state) async {
        state.journal = jsonEncode(
          (jsonDecode(state.journal!) as Map)
            ..['mediaPhase'] = 'rollbackComplete',
        );
      },
    ),
  ];
  for (final (index, (step, _)) in steps.indexed) {
    test('the previous chats and attachments return after a stop when '
        '$step', () async {
      final state = await _OwedRollback.create('committed');
      final attachments = await state.previousAttachments();
      for (final (_, apply) in steps.take(index + 1)) {
        await apply(state);
      }
      await state.expectPreviousReturns(attachments);
    });
  }

  test("an unfinished Guest restore does not stop an account's start, and the "
      'next sign-out finishes it', () async {
    final state = await _OwedRollback.create('media');
    await _recover(state.secure, state.preferences);
    state.journal = null;
    const guest = LocalDataIdentity.guest();
    final guestJournal = SecureStorageService(
      localDataIdentity: guest,
    ).physicalKeyForTesting(_journalSlot);
    state._keys[guestJournal] = jsonEncode({
      'version': 3,
      'identity': 'guest',
      'phase': 'prepared',
      'candidateFingerprint': 'a' * 64,
      'preferencesIncluded': false,
      'oldPreferences': <String, Object>{},
      'newPreferences': <String, Object>{},
      'apiKeysIncluded': false,
      'oldApiKeys': <String, Object>{},
      'newApiKeys': <String, Object>{},
      'assets': <Object>[],
    });
    final app = state.launch();
    expect(
      await _titleOrRefusal(app.read(databaseProvider)),
      isNull,
      reason: 'an early screen still reads as Guest',
    );

    await startup.initializeStartupLocalDataIdentity(
      app,
      allowPersistedFallback: true,
    );
    expect(
      await _titleOrRefusal(app.read(databaseProvider)),
      'original media database',
    );

    expect(
      await activateAuthLocalDataIdentity(
        app.read,
        null,
        isCurrent: () => true,
      ),
      isTrue,
    );
    await app.read(databaseProvider).customSelect('SELECT 1').get();
    expect(state.deviceKeys, isNot(contains(guestJournal)));
  });

  for (final (owed, cut) in [
    ('media', BackupRestoreCrashPoint.mediaRollbackComplete),
    ('portable', BackupRestoreCrashPoint.portableRolledBack),
    ('workspace', null),
  ]) {
    test('a returned original stays untouched while its restore journal '
        'remains, owed $owed', () async {
      final state = await _OwedRollback.create(owed);
      // The app died with the original back and the journal not yet removed.
      if (cut == null) {
        await AppDatabase.rollbackPreservedInstalledRestore(
          state.file,
          state.identity,
        );
      } else {
        final image = await _captureMediaRecovery(
          state.root,
          state.secure,
          state.preferences,
          cut,
        );
        image.restore(state.root, state.secure, state.preferences);
        state.journal = state.secure.restoreTransaction;
      }
      final before = state.filesBeside();
      expect(before.keys.where(_isRestoreFile), isEmpty);

      expect(await state.openTitle(), isNull);
      expect(state.filesBeside(), before);

      final app = state.launch();
      await startup.initializeStartupLocalDataIdentity(
        app,
        allowPersistedFallback: true,
      );
      expect(
        await _titleOrRefusal(app.read(databaseProvider)),
        'original media database',
      );
      expect(state.deviceKeys, isNot(contains(contains(_journalSlot))));
    });
  }
}

const _answerKey = 'analytics_enabled';
const _markerKey = 'analytics_enabled_unconfirmed';
const _answerWriteFrame = 'package:unboundchat/synthetic_answer_write.dart';
final _reportingKeys = _keyMaterial('restore-password');

/// The preferences a fresh launch reads, backed by the restore's own store.
final class _StoredPreferences extends Fake implements SharedPreferences {
  _StoredPreferences(this.store);

  final _MemoryPreferenceStore store;

  @override
  bool? getBool(String key) => store.get(key) as bool?;

  @override
  String? getString(String key) => store.get(key) as String?;

  @override
  bool containsKey(String key) => store.values.containsKey(key);

  @override
  Future<bool> setBool(String key, bool value) => store.setBool(key, value);

  @override
  Future<bool> setString(String key, String value) =>
      store.setString(key, value);

  @override
  Future<bool> remove(String key) => store.remove(key);

  @override
  Future<void> reload() async {}
}

/// The platform behind the real [SharedPreferences]. A refused answer stays in
/// that class's cache and never reaches the values stored here.
final class _RefusingPlatform extends InMemorySharedPreferencesStore {
  _RefusingPlatform(Map<String, Object> values)
    : super.withData({
        for (final MapEntry(:key, :value) in values.entries)
          '$_prefix$key': value,
      });

  static const _prefix = 'flutter.';

  /// Refuses the next write of the answer, by throwing or by returning false.
  ({bool throws})? refusal;

  Future<Map<String, Object?>> get stored async => {
    for (final MapEntry(:key, :value) in (await getAll()).entries)
      key.substring(_prefix.length): value,
  };

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (refusal case (:final throws) when key == '$_prefix$_answerKey') {
      refusal = null;
      if (throws) throw StateError('answer write refused');
      return false;
    }
    return super.setValue(valueType, key, value);
  }
}

/// A new process started as Guest over [store].
Future<AnalyticsService> _launchAsGuest(
  _MemoryPreferenceStore store, {
  AnalyticsRpc? rpc,
}) async {
  // A denial is remembered for the life of a process; this one is new.
  await AnalyticsService(
    emitRemotely: false,
    preferencesLoader: () async =>
        _StoredPreferences(_MemoryPreferenceStore({})),
  ).setEnabled(true);
  final analytics = AnalyticsService(
    emitRemotely: rpc != null,
    authBootstrap: () async => null,
    rpc: rpc,
    preferencesLoader: () async => _StoredPreferences(store),
  );
  addTearDown(analytics.dispose);
  await analytics.bootstrapAuth();
  return analytics;
}

Future<void> _expectLaunchAnswer(
  _MemoryPreferenceStore store,
  bool? answer,
) async {
  final launch = await _launchAsGuest(store);
  expect(launch.isEnabled, answer ?? false);
  expect(
    launch.telemetryChoice,
    answer == null
        ? TelemetryChoiceState.unanswered
        : TelemetryChoiceState.answered,
  );
}

/// Nothing recorded while the question is open may be sent after a yes, and
/// the yes is not asked for again.
Future<void> _expectOnlyLaterReports(_MemoryPreferenceStore store) async {
  final events = <Object?>[];
  final launch = await _launchAsGuest(
    store,
    rpc: (_, parameters) async {
      events.add(parameters['p_event']);
      return 'recorded';
    },
  );
  await launch.initialize();
  await launch.logEvent('app_started');
  await launch.replayAfterStartup();
  await launch.flushForTesting();
  expect(launch.telemetryChoice, TelemetryChoiceState.unanswered);
  await launch.setEnabled(true);
  await launch.flushForTesting();
  expect(events, ['analytics.analytics_enabled.emitted']);
  await _expectLaunchAnswer(store, true);
}

String _phaseOf(String journal) =>
    (jsonDecode(journal) as Map)['phase'] as String;

enum _AnswerFault { rejected, savedThenFalse, savedThenThrown }

/// A file-backed account with an older conversation and its paired media, and
/// an archive holding a different pair and a reporting answer.
final class _ReportingRestore {
  _ReportingRestore._(
    this.root,
    this.secure,
    this.store,
    this.live,
    this.database,
  );

  static Future<_ReportingRestore> create({
    required bool rebuild,
    bool archive = true,
    bool? device,
    bool firstInstall = false,
    bool failInstallCleanup = false,
    Map<String, String> archiveApiKeys = const {},
    Map<String, String> deviceApiKeys = const {},
  }) async {
    final identity = LocalDataIdentity.authenticated('reporting-account');
    final root = await _isolatedRoot(
      'reporting-restore-',
      databaseKeys: {
        SecureDatabaseEncryptionKeyStore().physicalKeyForTesting(identity):
            '12' * 32,
      },
    );
    addTearDown(() => HermesMediaVault.releaseClosedPartition(identity));
    PackageInfo.setMockInitialValues(
      appName: 'UnboundChat',
      packageName: 'com.unboundchat.test',
      version: '1.0.0',
      buildNumber: '1',
      buildSignature: '',
    );
    SharedPreferences.setMockInitialValues({_answerKey: archive});
    final fixture = _ReportingRestore._(
      root,
      _MemorySecureStorage(identity: identity, apiKeys: archiveApiKeys),
      _MemoryPreferenceStore({_answerKey: ?device}),
      await AppDirectories.getHermesMediaDirectory(identity: identity),
      await AppDatabase.getDatabaseFile(identity: identity),
    );
    addTearDown(fixture.close);
    fixture._open(rebuild: rebuild, failInstallCleanup: failInstallCleanup);
    final vault = fixture._container!.read(hermesMediaVaultProvider)!;
    await _seedBackupMedia(fixture._original!, vault);
    final backup = await fixture._service.createBackup(
      customPath: root.path,
      securityKey: 'restore-password',
      keyMaterial: await _reportingKeys,
      options: BackupOptions(includeApiKeys: archiveApiKeys.isNotEmpty),
    );
    expect(backup.success, isTrue, reason: backup.error);
    fixture._backup = backup.filePath!;
    fixture.secure.apiKeys = {...deviceApiKeys};
    if (firstInstall) {
      await fixture.close();
      for (final entry in fixture.database.parent.listSync()) {
        if (p
            .basename(entry.path)
            .startsWith(p.basename(fixture.database.path))) {
          entry.deleteSync();
        }
      }
      fixture.live.deleteSync(recursive: true);
      expect(fixture.database.existsSync(), isFalse);
      fixture._open(rebuild: rebuild, failInstallCleanup: failInstallCleanup);
    } else {
      await _seedDestinationMedia(fixture._original!, vault, fixture.live);
      fixture.oldMedia = fixture.mediaBytes;
    }
    return fixture;
  }

  final Directory root;
  final _MemorySecureStorage secure;
  final _MemoryPreferenceStore store;
  final Directory live;
  final File database;
  final lines = <String>[];
  Uint8List? oldMedia;
  void Function(BackupRestoreCrashPoint)? onCrashPoint;
  late String _backup;
  AppDatabase? _original;
  ProviderContainer? _container;

  Uint8List get mediaBytes => _mediaFiles(live).stored.readAsBytesSync();
  BackupService get _service => _container!.read(backupServiceProvider);

  void _open({required bool rebuild, required bool failInstallCleanup}) {
    final identity = secure.localDataIdentity;
    final original = _original = AppDatabase(identity: identity);
    final sync = _restoreSync();
    final syncAuth = MockSyncAuthService();
    when(() => syncAuth.isSyncEnabled()).thenAnswer((_) async => false);
    final hooks = _PartitionHooks(sync)..onClose = original.close;
    if (rebuild) hooks.onRebuild = () => _service.recoverPendingRestore();
    final container = _container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(original),
        secureStorageProvider.overrideWithValue(secure),
        syncAuthProvider.overrideWithValue(syncAuth),
        syncServiceProvider.overrideWithValue(sync),
        localDataPartitionHooksProvider.overrideWithValue(hooks),
        backupServiceProvider.overrideWith(
          (ref) => BackupService(
            ref,
            secureStorage: secure,
            preferenceStore: store,
            afterRestoreCrashPoint: (point) => onCrashPoint?.call(point),
            temporaryDirectoryDeleter: (directory) async {
              if (failInstallCleanup &&
                  p.basename(directory.path).startsWith('install-')) {
                throw const FileSystemException('install cleanup refused');
              }
              await directory.delete(recursive: true);
            },
          ),
        ),
      ],
    );
    container.read(localDataIdentityProvider.notifier).setForTesting(identity);
  }

  Future<RestoreResult> restore({
    BackupProgressCallback? onProgress,
    RestoreCancellationToken? cancellationToken,
  }) async {
    AppLogger.instance.installSessionSink(lines.add);
    try {
      return await _service.restoreFromFile(
        filePath: _backup,
        securityKey: 'restore-password',
        onProgress: onProgress,
        cancellationToken: cancellationToken,
      );
    } finally {
      AppLogger.instance.clearSessionSink();
      await close();
    }
  }

  Future<void> close() async {
    _container?.dispose();
    _container = null;
    if (_original case final original?) await _closeIfOpen(original);
    _original = null;
    await HermesMediaVault.releaseClosedPartition(secure.localDataIdentity);
  }

  /// Runs in this process, so after a live failure it repeats that rollback.
  Future<void> recoverTwice() async {
    store.onSet = null;
    secure.beforeJournalWrite = null;
    for (var run = 0; run < 2; run++) {
      await _recover(secure, store);
      await HermesMediaVault.releaseClosedPartition(secure.localDataIdentity);
      expect(secure.restoreTransaction, isNull);
    }
  }

  void failAnswerWrite(_AnswerFault fault, {void Function()? afterwards}) {
    store.onSet = (key, value, save) async {
      if (key != _answerKey) {
        save();
        return true;
      }
      if (fault != _AnswerFault.rejected) save();
      afterwards?.call();
      if (fault == _AnswerFault.savedThenThrown) {
        Error.throwWithStackTrace(
          StateError('answer write failed'),
          StackTrace.fromString('#0      write ($_answerWriteFrame:7:3)'),
        );
      }
      return false;
    };
  }

  void refuseInstalledReceipt({void Function()? before}) {
    secure.beforeJournalWrite = (journal) {
      if (_phaseOf(journal) != 'databaseInstalled') return;
      before?.call();
      throw StateError('installed receipt refused');
    };
  }

  void expectAnswerFailure(RestoreResult result, _AnswerFault fault) {
    final thrown = fault == _AnswerFault.savedThenThrown;
    expect(result.success, isFalse);
    expect(
      (result.errorType, result.error),
      thrown
          ? (BackupErrorType.unknown, 'Bad state: answer write failed')
          : (
              BackupErrorType.fileAccessDenied,
              'Local preferences could not be restored',
            ),
    );
  }

  Future<void> expectPair({required bool restored}) async {
    final stored = mediaBytes;
    expect(stored, restored ? isNot(oldMedia) : oldMedia);
    if (!restored) {
      expect(_mediaFiles(live).part.readAsBytesSync(), _partialMediaBytes);
    }
    await _expectMediaDatabase(
      database,
      secure.localDataIdentity,
      candidate: restored,
      ciphertext: stored,
    );
  }

  /// The expected state now and after two repeated recoveries.
  Future<void> expectSettled(bool? answer, {required bool restored}) async {
    await expectPair(restored: restored);
    await _expectLaunchAnswer(store, answer);
    await recoverTwice();
    await expectPair(restored: restored);
    await _expectLaunchAnswer(store, answer);
  }
}

class _RefuseRestore extends NativeFileDelegate {
  _RefuseRestore(super.native);
  bool attempted = false;
  @override
  Future<File> writeAsBytes(
    List<int> bytes, {
    FileMode mode = FileMode.write,
    bool flush = false,
  }) async {
    attempted = true;
    throw const FileSystemException('simulated refusal');
  }
}

void _testReportingAnswerRestore() {
  test('a refused desktop restore never leaks into a later save', () async {
    final root = await _isolatedRoot('restore-refusal-');
    const identity = LocalDataIdentity.guest();
    final file = await AppDatabase.getDatabaseFile(identity: identity);
    await file.parent.create(recursive: true);
    final db = AppDatabase.forTesting(NativeDatabase(file));
    await insertTestConversation(db, title: 'original');
    await db.close();
    const key = 'backup_encryption_enabled';
    final secure = _MemorySecureStorage(apiKeys: const {});
    secure.restoreTransaction = jsonEncode(
      _oldReceipt(
          version: 1,
          identity: identity,
          fingerprint: sha256.convert(utf8.encode(root.path)).toString(),
          assets: const [],
          oldPreferences: {key: false},
        )
        ..['phase'] = 'preferencesApplied'
        ..['newPreferences'] = {key: true},
    );
    final previous = SharedPreferencesStorePlatform.instance;
    DesktopPreferences.register();
    SharedPreferences.resetStatic();
    addTearDown(() {
      DesktopStoreFile.fileForTesting = null;
      SharedPreferencesStorePlatform.instance = previous;
      SharedPreferences.resetStatic();
    });
    final prefs = await SharedPreferences.getInstance();
    expect(await prefs.setBool(key, true), isTrue);
    final path = p.join(
      await root.resolveSymbolicLinks(),
      'support',
      'shared_preferences.json.tmp',
    );
    final refusal = _RefuseRestore(File(path));
    DesktopStoreFile.fileForTesting = (name) =>
        p.equals(name, path) ? refusal : File(name);
    await _expectRecoveryBlocked(secure, null);
    expect(refusal.attempted, isTrue);
    DesktopStoreFile.fileForTesting = null;
    expect(await prefs.setBool('previous', true), isTrue);
    await prefs.reload();
    expect(prefs.getBool(key), isTrue);
  });

  setUp(
    () => BackendBuildProfile.debugSelectedOverride =
        DeploymentFixtures.production,
  );
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);

  for (final rebuild in [false, true]) {
    final path = rebuild ? 'with a rebuild' : 'without a rebuild';

    test('reporting yes is saved once before the install $path', () async {
      final fixture = await _ReportingRestore.create(rebuild: rebuild);
      final attempts = <Object?>[];
      fixture.store.onSet = (key, value, save) async {
        if (key == _answerKey) {
          final journal = jsonDecode(fixture.secure.restoreTransaction!) as Map;
          attempts.add([
            value,
            journal['phase'],
            journal['mediaPhase'],
            fixture.live.existsSync() ? fixture.mediaBytes : null,
          ]);
        }
        save();
        return true;
      };

      final result = await fixture.restore();

      expect(result.success, isTrue, reason: result.error);
      expect(attempts, [
        [true, 'apiKeysApplied', 'prepared', fixture.oldMedia],
      ]);
      await fixture.expectPair(restored: true);
    });

    test('a restored reporting yes still asks on launch $path', () async {
      final fixture = await _ReportingRestore.create(rebuild: rebuild);

      final result = await fixture.restore();

      expect(result.success, isTrue, reason: result.error);
      expect(fixture.store.values[_answerKey], true);
      expect(fixture.store.values, isNot(contains(_markerKey)));
      await fixture.expectSettled(null, restored: true);
      await _expectOnlyLaterReports(fixture.store);
    });

    test('an archive cannot confirm an interrupted local yes $path', () async {
      final fixture = await _ReportingRestore.create(rebuild: rebuild);
      fixture.store.values.addAll({
        _answerKey: true,
        _markerKey: true,
        'analytics_enabled_explicit': true,
      });
      final result = await fixture.restore();
      expect(result.success, isTrue, reason: result.error);
      expect(fixture.store.values[_markerKey], true);
      await fixture.expectSettled(null, restored: true);
    });

    test('a reporting no survives a cancelled restore $path', () async {
      final fixture = await _ReportingRestore.create(
        rebuild: rebuild,
        device: true,
      );
      final cancellation = RestoreCancellationToken();

      final result = await fixture.restore(
        cancellationToken: cancellation,
        onProgress: (progress) {
          if (progress.stage == BackupStage.restoringPreferences &&
              progress.progress == 1.0) {
            fixture.store.values[_answerKey] = false;
            cancellation.cancel();
          }
        },
      );

      expect(result.errorType, BackupErrorType.cancelled);
      await fixture.expectSettled(false, restored: false);
    });

    test('a reporting no survives a failed install $path', () async {
      final fixture = await _ReportingRestore.create(rebuild: rebuild);
      fixture.refuseInstalledReceipt(
        before: () => fixture.store.values[_answerKey] = false,
      );

      final result = await fixture.restore();

      expect(result.errorType, BackupErrorType.databaseError);
      await fixture.expectSettled(false, restored: false);
    });

    test('a reporting yes is not effective when killed before the install '
        '$path', () async {
      final fixture = await _ReportingRestore.create(rebuild: rebuild);
      _RestoreImage? image;
      fixture.onCrashPoint = (point) {
        if (point != BackupRestoreCrashPoint.mediaOldPreserving) return;
        image ??= _RestoreImage.capture(
          fixture.root,
          fixture.secure,
          fixture.store,
        );
        throw StateError('killed before the install');
      };

      expect((await fixture.restore()).success, isFalse);
      image!.restore(fixture.root, fixture.secure, fixture.store);

      await fixture.expectSettled(null, restored: false);
    });

    test('a reporting yes is asked again when killed after commit '
        '$path', () async {
      final fixture = await _ReportingRestore.create(rebuild: rebuild);
      _RestoreImage? image;
      fixture.secure.onJournalDelete = () => image ??= _RestoreImage.capture(
        fixture.root,
        fixture.secure,
        fixture.store,
      );

      expect((await fixture.restore()).success, isTrue);
      expect(_phaseOf(image!.receipt), 'committed');
      image!.restore(fixture.root, fixture.secure, fixture.store);

      await fixture.expectSettled(null, restored: true);
      await _expectOnlyLaterReports(fixture.store);
    });

    test('a thrown reporting write keeps its error when the yes cannot be '
        'removed $path', () async {
      final fixture = await _ReportingRestore.create(rebuild: rebuild);
      fixture.failAnswerWrite(_AnswerFault.savedThenThrown);
      fixture.store.refusedRemovals.add(_answerKey);

      final result = await fixture.restore();

      fixture.expectAnswerFailure(result, _AnswerFault.savedThenThrown);
      await fixture.expectSettled(null, restored: false);
    });

    for (final fault in _AnswerFault.values) {
      test('control: ${fault.name} reporting write rolls back $path', () async {
        final fixture = await _ReportingRestore.create(rebuild: rebuild);
        fixture.failAnswerWrite(fault);

        final result = await fixture.restore();

        fixture.expectAnswerFailure(result, fault);
        expect(fixture.secure.restoreTransaction, isNull);
        await fixture.expectSettled(null, restored: false);
      });

      test('${fault.name} reporting write stays the reported error when the '
          'rollback fails $path', () async {
        final fixture = await _ReportingRestore.create(rebuild: rebuild);
        fixture.failAnswerWrite(
          fault,
          afterwards: () =>
              fixture.secure.beforeJournalWrite = (_) =>
                  throw StateError('journal write refused'),
        );

        final result = await fixture.restore();

        fixture.expectAnswerFailure(result, fault);
        final failure = fixture.lines.singleWhere(
          (line) => line.contains('event=${LogEvents.backupRestoreFailed.id} '),
        );
        if (fault == _AnswerFault.savedThenThrown) {
          expect(failure, contains(_answerWriteFrame));
        }
        expect(
          fixture.lines.where(
            (line) => line.contains(
              'event=${LogEvents.backupRestoreRollbackFailed.id} ',
            ),
          ),
          hasLength(1),
        );
        expect(fixture.secure.restoreTransaction, isNotNull);
        await fixture.expectSettled(null, restored: false);
      });
    }

    test('a repeated rollback keeps a later confirmed yes $path', () async {
      final fixture = await _ReportingRestore.create(rebuild: rebuild);
      fixture.refuseInstalledReceipt();

      final result = await fixture.restore();

      expect(result.errorType, BackupErrorType.databaseError);
      expect(fixture.secure.restoreTransaction, isNotNull);
      await _expectLaunchAnswer(fixture.store, null);
      fixture.store.values
        ..[_answerKey] = true
        ..['analytics_enabled_explicit'] = true
        ..remove(_markerKey);
      await fixture.expectSettled(true, restored: false);
    });

    test('a cleanup error after the install asks once more $path', () async {
      final fixture = await _ReportingRestore.create(
        rebuild: rebuild,
        failInstallCleanup: true,
      );

      final result = await fixture.restore();

      expect(result.success, isFalse);
      await fixture.expectPair(restored: true);
      await _expectOnlyLaterReports(fixture.store);
      await fixture.expectSettled(true, restored: true);
    });

    test('a refused reporting marker attempts no yes $path', () async {
      final fixture = await _ReportingRestore.create(rebuild: rebuild);
      final attempts = <String>[];
      fixture.store.onSet = (key, value, save) async {
        if (key == _answerKey || key == _markerKey) attempts.add(key);
        if (key == _markerKey) return false;
        save();
        return true;
      };

      final result = await fixture.restore();

      expect(result.errorType, BackupErrorType.fileAccessDenied);
      expect(attempts, [_markerKey]);
      await fixture.expectSettled(null, restored: false);
    });

    for (final (name, lostKey, expectedAttempts) in [
      ('marker attempts no yes', _markerKey, [_markerKey]),
      ('answer is rolled back', _answerKey, [_markerKey, _answerKey]),
    ]) {
      test('an acknowledged but lost reporting $name $path', () async {
        final fixture = await _ReportingRestore.create(rebuild: rebuild);
        final attempts = <String>[];
        fixture.store.onSet = (key, value, save) async {
          if (key == _answerKey || key == _markerKey) attempts.add(key);
          if (key != lostKey) save();
          return true;
        };

        final result = await fixture.restore();

        expect(result.errorType, BackupErrorType.fileAccessDenied);
        expect(attempts, expectedAttempts);
        await fixture.expectSettled(null, restored: false);
      });
    }

    for (final failedWrite in [true, false]) {
      test('an archive reporting no stays after a failed '
          '${failedWrite ? 'answer write' : 'install'} $path', () async {
        final fixture = await _ReportingRestore.create(
          rebuild: rebuild,
          archive: false,
          device: true,
        );
        failedWrite
            ? fixture.failAnswerWrite(_AnswerFault.savedThenFalse)
            : fixture.refuseInstalledReceipt();

        final result = await fixture.restore();

        expect(result.success, isFalse);
        expect(fixture.store.values, isNot(contains(_markerKey)));
        await fixture.expectSettled(false, restored: false);
      });

      test('control: a first install never keeps a yes after a failed '
          '${failedWrite ? 'answer write' : 'activation'} $path', () async {
        final fixture = await _ReportingRestore.create(
          rebuild: rebuild,
          firstInstall: true,
        );
        failedWrite
            ? fixture.failAnswerWrite(_AnswerFault.savedThenFalse)
            : fixture.refuseInstalledReceipt();

        final result = await fixture.restore();

        expect(result.success, isFalse);
        await _expectLaunchAnswer(fixture.store, null);
        await fixture.recoverTwice();
        await _expectLaunchAnswer(fixture.store, null);
      });
    }

    for (final refusalFirst in [true, false]) {
      test('control: a refusal ${refusalFirst ? 'before' : 'after'} the '
          'restored yes wins $path', () async {
        final fixture = await _ReportingRestore.create(rebuild: rebuild);
        final store = fixture.store;
        final arrived = Completer<void>();
        final saved = Completer<void>();
        final release = Completer<void>();
        final analytics = AnalyticsService(
          emitRemotely: false,
          authBootstrap: () async => null,
          preferencesLoader: () async {
            if (!arrived.isCompleted) arrived.complete();
            return _StoredPreferences(store);
          },
        );
        addTearDown(analytics.dispose);
        store.onSet = (key, value, save) async {
          save();
          if (key == _answerKey &&
              value == !refusalFirst &&
              !saved.isCompleted) {
            saved.complete();
            await release.future;
          }
          return true;
        };

        final RestoreResult result;
        final TelemetryOptIn refusal;
        if (refusalFirst) {
          late TelemetryOptIn started;
          fixture.secure.beforeJournalWrite = (journal) async {
            if (_phaseOf(journal) != 'preferencesApplied') return;
            started = analytics.optOut();
            await arrived.future;
            await saved.future;
          };
          result = await fixture.restore(
            onProgress: (progress) {
              if (progress.stage == BackupStage.restoringDatabase &&
                  !release.isCompleted) {
                release.complete();
              }
            },
          );
          refusal = started;
        } else {
          final restoring = fixture.restore();
          await saved.future;
          refusal = analytics.optOut();
          await arrived.future;
          release.complete();
          result = await restoring;
        }
        await refusal.completion;

        expect(result.success, isTrue, reason: result.error);
        expect(store.values[_answerKey], false);
        await fixture.expectSettled(false, restored: true);
      });
    }
  }

  for (final rollbackFails in [false, true]) {
    test('an unsaved reporting answer returns the old API keys '
        '${rollbackFails ? 'at the next recovery' : 'at once'}', () async {
      const archiveKeys = {'api_key_openrouter': 'archive-key'};
      const deviceKeys = {'api_key_openrouter': 'destination-key'};
      final fixture = await _ReportingRestore.create(
        rebuild: false,
        archiveApiKeys: archiveKeys,
        deviceApiKeys: deviceKeys,
      );
      Map<String, String>? keysAtFailure;
      fixture.failAnswerWrite(
        _AnswerFault.rejected,
        afterwards: () {
          keysAtFailure = fixture.secure.apiKeys;
          if (!rollbackFails) return;
          fixture.secure.beforeJournalWrite = (_) {
            fixture.secure.beforeJournalWrite = null;
            throw StateError('journal write refused');
          };
        },
      );

      final result = await fixture.restore();

      fixture.expectAnswerFailure(result, _AnswerFault.rejected);
      expect(keysAtFailure, archiveKeys);
      if (rollbackFails) {
        final journal = jsonDecode(fixture.secure.restoreTransaction!) as Map;
        expect(journal['oldApiKeys'], deviceKeys);
        expect(fixture.secure.apiKeys, archiveKeys);
      } else {
        expect(fixture.secure.restoreTransaction, isNull);
        expect(fixture.secure.apiKeys, deviceKeys);
      }
      await fixture.expectSettled(null, restored: false);
      expect(fixture.secure.apiKeys, deviceKeys);
    });
  }

  for (final old in [null, true]) {
    for (final throws in [false, true]) {
      for (final refusedAgain in [false, true]) {
        test('a no the device ${throws ? 'failed' : 'refused'} to save over '
            '${old == null ? 'no old answer' : 'an old yes'} is saved by the '
            '${refusedAgain ? 'second' : 'first'} recovery', () async {
          final root = await _isolatedRoot('unsaved-no-');
          const identity = LocalDataIdentity.guest();
          final file = await AppDatabase.getDatabaseFile(identity: identity);
          await file.parent.create(recursive: true);
          final db = AppDatabase.forTesting(NativeDatabase(file));
          await insertTestConversation(db, title: 'original');
          await db.close();
          final secure = _MemorySecureStorage(apiKeys: const {});
          final journal = secure.restoreTransaction = jsonEncode(
            _oldReceipt(
                version: 1,
                identity: identity,
                fingerprint: sha256.convert(utf8.encode(root.path)).toString(),
                assets: const [],
                oldPreferences: {_answerKey: old},
              )
              ..['phase'] = 'preferencesApplied'
              ..['newPreferences'] = {_answerKey: true},
          );
          final previous = SharedPreferencesStorePlatform.instance;
          final platform = _RefusingPlatform({_answerKey: true});
          SharedPreferencesStorePlatform.instance = platform;
          SharedPreferences.resetStatic();
          addTearDown(() {
            SharedPreferencesStorePlatform.instance = previous;
            SharedPreferences.resetStatic();
          });
          final analytics = AnalyticsService(
            emitRemotely: false,
            authBootstrap: () async => null,
          );
          addTearDown(analytics.dispose);
          await analytics.bootstrapAuth();

          platform.refusal = (throws: throws);
          await expectLater(
            analytics.optOut().completion,
            throwsA(isA<TelemetryConsentPersistenceException>()),
          );
          final cache = await SharedPreferences.getInstance();
          expect(cache.getBool(_answerKey), false);
          expect(await platform.stored, {_answerKey: true});

          if (refusedAgain) {
            platform.refusal = (throws: throws);
            await _expectRecoveryBlocked(secure, null);
            expect(secure.restoreTransaction, journal);
            expect(await platform.stored, {_answerKey: true});
          }
          await _recover(secure, null);

          expect(secure.restoreTransaction, isNull);
          final stored = await platform.stored;
          expect(stored, {_answerKey: false});
          expect(await _titles(file), ['original']);
          await _expectLaunchAnswer(_MemoryPreferenceStore(stored), false);
        });
      }
    }
  }

  // Journals of another process, so no live restore is remembered for them.
  for (final (name, version, phase, old, stored, expected) in [
    (
      'keeps a stored no over an old yes',
      1,
      'preferencesApplied',
      true,
      {_answerKey: false},
      {_answerKey: false},
    ),
    (
      'never pairs an old yes with an orphaned local record',
      1,
      'preferencesApplied',
      true,
      {'analytics_enabled_explicit': true},
      {'analytics_enabled_explicit': true},
    ),
    (
      'control: removes an unmarked yes over no old answer',
      1,
      'preferencesApplied',
      null,
      {_answerKey: true},
      <String, Object?>{},
    ),
    (
      'control: returns an old no over an unmarked yes',
      1,
      'preferencesApplied',
      false,
      {_answerKey: true},
      {_answerKey: false},
    ),
    (
      'control: leaves an unrelated marked yes after commit',
      4,
      'committed',
      null,
      {_answerKey: true, _markerKey: true},
      {_answerKey: true, _markerKey: true},
    ),
  ]) {
    test('cold reporting recovery $name', () async {
      final root = await _isolatedRoot('cold-reporting-');
      const identity = LocalDataIdentity.guest();
      final file = await AppDatabase.getDatabaseFile(identity: identity);
      await file.parent.create(recursive: true);
      final db = AppDatabase.forTesting(NativeDatabase(file));
      await insertTestConversation(db, title: 'original');
      await db.close();
      final secure = _MemorySecureStorage(apiKeys: const {});
      secure.restoreTransaction = jsonEncode(
        _oldReceipt(
            version: version,
            identity: identity,
            fingerprint: sha256.convert(utf8.encode(root.path)).toString(),
            assets: const [],
            oldPreferences: {_answerKey: old},
          )
          ..['phase'] = phase
          ..['newPreferences'] = {_answerKey: true},
      );
      final store = _MemoryPreferenceStore(stored);

      await _recover(secure, store);
      await _recover(secure, store);

      expect(secure.restoreTransaction, isNull);
      expect(store.values, expected);
      expect(await _titles(file), ['original']);
    });
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  _testMediaPartRecovery();
  _testOpenBeforeOwedRollback();
  _testReportingAnswerRestore();

  test(
    'databaseInstalled without a main clears journaled directories',
    () async {
      final root = await _isolatedRoot('missing-installed-main-');
      const identity = LocalDataIdentity.guest();
      final database = await AppDatabase.getDatabaseFile(identity: identity);
      final attachments = await AppDirectories.getAttachmentsDirectory(
        identity: identity,
      );
      const token = 'preflight-1700000000000-12345-67890';
      final stage = Directory(
        p.join(attachments.path, '.restore-stage-$token'),
      );
      final active = Directory(p.join(attachments.path, 'restored', token));
      for (final directory in [stage, active]) {
        directory.createSync(recursive: true);
        File(
          p.join(directory.path, 'sentinel.txt'),
        ).writeAsBytesSync([4, 5, 6], flush: true);
      }
      final secure =
          _MemorySecureStorage(apiKeys: {'api_key_openrouter': 'archive-key'})
            ..restoreTransaction = jsonEncode(
              _oldReceipt(
                version: 1,
                identity: identity,
                fingerprint: '0' * 64,
                assets: [
                  {'stage': stage.path, 'active': active.path},
                ],
                oldPreferences: {'theme_mode': 1},
              ),
            );
      final preferences = _MemoryPreferenceStore({'theme_mode': 2});
      expect(
        database.parent.listSync().where(
          (entry) => entry.path.startsWith(database.path),
        ),
        isEmpty,
      );

      await _recover(secure, preferences);

      expect(secure.restoreTransaction, isNull);
      expect(database.existsSync(), isFalse);
      expect(stage.existsSync(), isFalse);
      expect(active.existsSync(), isFalse);
      expect(preferences.values['theme_mode'], 1);
      expect(secure.apiKeys, {'api_key_openrouter': 'destination-key'});
      expect(_scratch(root, identity).existsSync(), isFalse);
    },
  );

  _testStaleSuccess(
    'v1 account stale success keeps referenced files',
    version: 1,
  );
  _testStaleSuccess(
    'v4 Guest stale success keeps referenced files',
    version: 4,
  );
  _testStaleSuccess(
    'failed clear replays and keeps the same directories',
    version: 4,
    failClear: true,
  );

  for (final fixture in [
    (crash: BackupRestoreCrashPoint.portableSanitizing, tamper: null),
    (crash: BackupRestoreCrashPoint.portableBeforeCommit, tamper: null),
    (crash: BackupRestoreCrashPoint.portableCommitted, tamper: null),
    (crash: BackupRestoreCrashPoint.portableCheckpointed, tamper: null),
    (crash: BackupRestoreCrashPoint.portableClosed, tamper: null),
    (crash: BackupRestoreCrashPoint.portableSanitized, tamper: null),
    (
      crash: BackupRestoreCrashPoint.portableCommitted,
      tamper: 'canonicalOwner',
    ),
    (crash: BackupRestoreCrashPoint.portableCommitted, tamper: 'priorJournal'),
    (
      crash: BackupRestoreCrashPoint.portableSanitizing,
      tamper: 'nativePreimage',
    ),
  ]) {
    final crash = fixture.crash;
    test(
      'public legacy sanitizer ${crash.name} ${fixture.tamper ?? 'restart'}',
      () async {
        final root = await Directory.systemTemp.createTemp(
          'portable-public-${crash.name}-',
        );
        final oldPlatform = PathProviderPlatform.instance;
        AppDirectories.clearCache();
        PathProviderPlatform.instance = _FakePathProviderPlatform(root.path);
        addTearDown(() async {
          AppDirectories.clearCache();
          PathProviderPlatform.instance = oldPlatform;
          if (await root.exists()) await root.delete(recursive: true);
        });
        final file = await AppDatabase.getDatabaseFile();
        await file.parent.create(recursive: true);
        final seeded = AppDatabase.forTesting(NativeDatabase(file));
        final conversation = await insertTestConversation(
          seeded,
          title: 'portable original history',
        );
        final message = await insertTestMessage(
          seeded,
          conversationId: conversation.id,
          content: 'preserved original body',
        );
        const metadata =
            '{"hermesTransferBinding":{"old":true},"ordinary":{"nested":7},"hermesTransferBinding":null}';
        await seeded.customStatement(
          'UPDATE messages SET request_metadata = ? WHERE id = ?',
          [metadata, message.id],
        );
        final malformed = await insertTestMessage(
          seeded,
          conversationId: conversation.id,
          content: 'opaque malformed',
        );
        const malformedMetadata = '{"hermesTransferBinding":';
        await seeded.customStatement(
          'UPDATE messages SET request_metadata = ? WHERE id = ?',
          [malformedMetadata, malformed.id],
        );
        final nested = await insertTestMessage(
          seeded,
          conversationId: conversation.id,
          content: 'ordinary nested',
        );
        const nestedMetadata =
            '{"ordinary":{"hermesTransferBinding":"nested-only"}}';
        await seeded.customStatement(
          'UPDATE messages SET request_metadata = ? WHERE id = ?',
          [nestedMetadata, nested.id],
        );
        await seeded.close();
        final secure = _MemorySecureStorage(apiKeys: const {});
        secure.restoreTransaction = jsonEncode({
          'version': 3,
          'identity': 'guest',
          'phase': 'databaseInstalled',
          'candidateFingerprint': sha256
              .convert(await file.readAsBytes())
              .toString(),
          'preferencesIncluded': false,
          'oldPreferences': <String, Object?>{},
          'newPreferences': <String, Object?>{},
          'apiKeysIncluded': false,
          'oldApiKeys': <String, String>{},
          'newApiKeys': <String, String>{},
          'assets': <Object>[],
        });
        final sync = MockSyncService();
        when(() => sync.beginDatabaseRestore()).thenAnswer((_) async {});
        when(() => sync.endDatabaseRestore()).thenReturn(null);
        final native = AppDatabase.forTesting(NativeDatabase(file));
        // This is an actual open SQL connection, not an unused held fixture API.
        expect(
          (await native
                  .customSelect('SELECT COUNT(*) AS count FROM messages')
                  .getSingle())
              .read<int>('count'),
          3,
        );
        var nativeClosed = false;
        Future<void>? closing;
        final hooks = _PartitionHooks(sync)
          ..onClose = () async {
            await (closing ??= native.close());
            nativeClosed = true;
          };
        final reached = <BackupRestoreCrashPoint>[];
        var interrupt = true;
        late ProviderContainer container;
        container = ProviderContainer(
          overrides: [
            localDataPartitionHooksProvider.overrideWithValue(hooks),
            databaseProvider.overrideWithValue(native),
            secureStorageProvider.overrideWithValue(secure),
            backupServiceProvider.overrideWith(
              (ref) => BackupService(
                ref,
                preferenceStore: _MemoryPreferenceStore({}),
                secureStorage: secure,
                afterRestoreCrashPoint: (point) {
                  expect(
                    nativeClosed,
                    isTrue,
                    reason: 'real native close precedes every recovery effect',
                  );
                  reached.add(point);
                  if (interrupt && point == crash) {
                    throw StateError('actual durable phase interruption');
                  }
                },
              ),
            ),
          ],
        );
        addTearDown(() async {
          container.dispose();
          await _closeIfOpen(native);
        });
        hooks.onRebuild = () =>
            container.read(backupServiceProvider).recoverPendingRestore();
        final barrier = container.read(localDataWorkAdmissionBarrierProvider);
        final held = barrier.acquire(const LocalDataIdentity.guest());
        final recovery = container
            .read(backupServiceProvider)
            .recoverPendingRestore();
        // Actual native close cannot start while this admitted operation exists.
        await Future<void>.delayed(Duration.zero);
        expect(nativeClosed, isFalse);
        expect(reached, isEmpty);
        held.release();
        await expectLater(recovery, throwsA(isA<BackupException>()));
        expect(reached.last, crash);
        expect(secure.restoreTransaction, isNotNull);
        final pending =
            jsonDecode(secure.restoreTransaction!) as Map<String, dynamic>;
        expect(pending['version'], 4);
        expect((pending['portability'] as Map)['operationId'], isNotEmpty);
        expect(
          container.read(localDataPartitionAccessProvider),
          LocalDataPartitionAccess.error,
        );
        expect(
          () => barrier.acquire(const LocalDataIdentity.guest()),
          throwsA(isA<LocalDataWorkAdmissionException>()),
        );
        interrupt = false;
        if (fixture.tamper != null) {
          if (fixture.tamper == 'nativePreimage') {
            final foreign = sqlite.sqlite3.open(file.path);
            try {
              foreign.execute(
                "UPDATE messages SET content = 'changed outside root owner'",
              );
            } finally {
              foreign.close();
            }
          } else {
            final proof = pending['portability'] as Map<String, dynamic>;
            proof[fixture.tamper == 'canonicalOwner'
                    ? 'canonicalOwnerDigest'
                    : 'priorJournalDigest'] =
                'f' * 64;
            secure.restoreTransaction = jsonEncode(pending);
          }
          final retainedJournal = secure.restoreTransaction;
          final retainedBytes = await AppDatabase.captureRestoreFileProof(file);
          expect(
            await container
                .read(localDataPartitionControllerProvider.notifier)
                .retryFailedOperation()
                .timeout(const Duration(seconds: 5)),
            isTrue,
          );
          expect(
            container.read(localDataPartitionAccessProvider),
            LocalDataPartitionAccess.error,
          );
          expect(secure.restoreTransaction, retainedJournal);
          expect(
            (await AppDatabase.captureRestoreFileProof(
              file,
            )).sameBytes(retainedBytes),
            isTrue,
          );
          expect(
            () => barrier.acquire(const LocalDataIdentity.guest()),
            throwsA(isA<LocalDataWorkAdmissionException>()),
          );
          return;
        }
        // Real public retry must not queue recursively behind its own rebuild.
        expect(
          await container
              .read(localDataPartitionControllerProvider.notifier)
              .retryFailedOperation()
              .timeout(const Duration(seconds: 5)),
          isTrue,
        );
        expect(secure.restoreTransaction, isNull);
        expect(
          container.read(localDataPartitionAccessProvider),
          LocalDataPartitionAccess.ready,
        );
        final lease = barrier.acquire(const LocalDataIdentity.guest());
        lease.release();
        await AppDatabase.inspectFileReadOnly(file, (db) async {
          final saved = await db
              .customSelect(
                'SELECT id, content, request_metadata FROM messages WHERE id = ${message.id}',
              )
              .getSingle();
          expect(saved.read<int>('id'), message.id);
          expect(saved.read<String>('content'), 'preserved original body');
          expect(
            saved.read<String>('request_metadata'),
            '{"ordinary":{"nested":7}}',
          );
          final others = await db
              .customSelect(
                'SELECT id, request_metadata FROM messages WHERE id != ${message.id} ORDER BY id',
              )
              .get();
          expect(others, hasLength(2));
          expect(others[0].read<int>('id'), malformed.id);
          expect(others[0].read<String>('request_metadata'), malformedMetadata);
          expect(others[1].read<int>('id'), nested.id);
          expect(others[1].read<String>('request_metadata'), nestedMetadata);
          final markers = await db
              .customSelect(
                "SELECT migration_key, status, attempts FROM app_data_migrations WHERE migration_key LIKE 'b11.portable.v1.%'",
              )
              .get();
          expect(markers, hasLength(1));
          expect(markers.single.read<String>('migration_key').length, 80);
          expect(markers.single.read<String>('status'), 'completed');
          expect(markers.single.read<int>('attempts'), 1);
        });
      },
    );
  }

  for (final crash in [
    BackupRestoreCrashPoint.portableRollbackRequested,
    BackupRestoreCrashPoint.portableCanonicalRemoved,
    BackupRestoreCrashPoint.portableSidecarsRestored,
    BackupRestoreCrashPoint.portableOriginalRestored,
    BackupRestoreCrashPoint.portableRolledBack,
  ]) {
    test('public old original remains usable after ${crash.name}', () async {
      final root = await Directory.systemTemp.createTemp(
        'portable-rollback-${crash.name}-',
      );
      final oldPlatform = PathProviderPlatform.instance;
      AppDirectories.clearCache();
      PathProviderPlatform.instance = _FakePathProviderPlatform(root.path);
      addTearDown(() async {
        AppDirectories.clearCache();
        PathProviderPlatform.instance = oldPlatform;
        if (await root.exists()) await root.delete(recursive: true);
      });
      final file = await AppDatabase.getDatabaseFile();
      await file.parent.create(recursive: true);
      final originalFile = File('${file.path}.restore-rollback');
      final original = AppDatabase.forTesting(NativeDatabase(originalFile));
      final oldChat = await insertTestConversation(
        original,
        title: 'proved local original',
      );
      final oldMessage = await insertTestMessage(
        original,
        conversationId: oldChat.id,
        content: 'local original body',
      );
      const oldAuthority =
          '{"hermesTransferBinding":{"original":"local"},"keep":9}';
      await original.customStatement(
        'UPDATE messages SET request_metadata = ? WHERE id = ?',
        [oldAuthority, oldMessage.id],
      );
      await original.close();
      final oldSchema = sqlite.sqlite3.open(originalFile.path);
      try {
        oldSchema.execute('PRAGMA user_version = 60');
      } finally {
        oldSchema.close();
      }
      final seeded = AppDatabase.forTesting(NativeDatabase(file));
      final portableChat = await insertTestConversation(
        seeded,
        title: 'interrupted portable candidate',
      );
      final portableMessage = await insertTestMessage(
        seeded,
        conversationId: portableChat.id,
        content: 'portable candidate body',
      );
      await seeded.customStatement(
        'UPDATE messages SET request_metadata = ? WHERE id = ?',
        ['{"hermesTransferBinding":{"foreign":true}}', portableMessage.id],
      );
      await seeded.close();
      const lower = '1|1|installed';
      await File('${file.path}.restore-journal.1').writeAsString(
        jsonEncode({
          'version': 1,
          'sequence': 1,
          'phase': 'installed',
          'integrity': sha256.convert(utf8.encode(lower)).toString(),
        }),
        flush: true,
      );
      final originalProof = (await AppDatabase.inspectPreservedInstalledRestore(
        file,
        const LocalDataIdentity.guest(),
      ))!;
      final secure = _MemorySecureStorage(apiKeys: {'key': 'new'});
      secure.restoreTransaction = jsonEncode({
        'version': 3,
        'identity': 'guest',
        'phase': 'databaseInstalled',
        'candidateFingerprint': sha256
            .convert(await file.readAsBytes())
            .toString(),
        'preferencesIncluded': true,
        'oldPreferences': {'theme_mode_v3': 'light'},
        'newPreferences': {'theme_mode_v3': 'dark'},
        'apiKeysIncluded': true,
        'oldApiKeys': {'key': 'old'},
        'newApiKeys': {'key': 'new'},
        'assets': <Object>[],
      });
      final preferences = _MemoryPreferenceStore({'theme_mode_v3': 'dark'});
      final sync = MockSyncService();
      when(() => sync.beginDatabaseRestore()).thenAnswer((_) async {});
      when(() => sync.endDatabaseRestore()).thenReturn(null);
      final native = AppDatabase.forTesting(NativeDatabase(file));
      await native.customSelect('SELECT COUNT(*) FROM messages').getSingle();
      Future<void>? closing;
      final hooks = _PartitionHooks(sync)
        ..onClose = () async {
          await (closing ??= native.close());
        };
      var interrupt = true;
      var reached = false;
      late ProviderContainer container;
      container = ProviderContainer(
        overrides: [
          localDataPartitionHooksProvider.overrideWithValue(hooks),
          databaseProvider.overrideWithValue(native),
          secureStorageProvider.overrideWithValue(secure),
          backupServiceProvider.overrideWith(
            (ref) => BackupService(
              ref,
              secureStorage: secure,
              preferenceStore: preferences,
              afterRestoreCrashPoint: (point) {
                if (point == crash && interrupt) {
                  reached = true;
                  throw StateError('actual rollback phase crash');
                }
              },
            ),
          ),
        ],
      );
      addTearDown(() async {
        container.dispose();
        await _closeIfOpen(native);
      });
      hooks.onRebuild = () =>
          container.read(backupServiceProvider).recoverPendingRestore();
      await expectLater(
        container.read(backupServiceProvider).recoverPendingRestore(),
        throwsA(isA<BackupException>()),
      );
      expect(reached, isTrue);
      expect(secure.restoreTransaction, isNotNull);
      interrupt = false;
      expect(
        await container
            .read(localDataPartitionControllerProvider.notifier)
            .retryFailedOperation()
            .timeout(const Duration(seconds: 5)),
        isTrue,
      );
      expect(secure.restoreTransaction, isNull);
      expect(
        (await AppDatabase.captureRestoreFileProof(
          file,
        )).sameBytes(originalProof),
        isTrue,
      );
      expect(preferences.values['theme_mode_v3'], 'light');
      expect(secure.apiKeys, {'key': 'old'});
      await AppDatabase.inspectFileReadOnly(file, (db) async {
        expect(
          (await db.customSelect('PRAGMA user_version').getSingle()).read<int>(
            'user_version',
          ),
          60,
        );
        final row = await db
            .customSelect('SELECT id, content, request_metadata FROM messages')
            .getSingle();
        expect(row.read<int>('id'), oldMessage.id);
        expect(row.read<String>('content'), 'local original body');
        expect(row.read<String>('request_metadata'), oldAuthority);
      });
      // The original is usable by the real forward-only normal opener after
      // its byte-owned rollback has settled; this legitimate migration retains
      // local authority rather than treating it as a portable destination.
      final reopened = AppDatabase.forTesting(NativeDatabase(file));
      try {
        expect(
          (await reopened.customSelect('PRAGMA user_version').getSingle())
              .read<int>('user_version'),
          AppDatabase.currentSchemaVersion,
        );
        expect(
          (await reopened
                  .customSelect('SELECT request_metadata FROM messages')
                  .getSingle())
              .read<String>('request_metadata'),
          oldAuthority,
        );
      } finally {
        await reopened.close();
      }
    });
  }

  for (final cut in [
    (
      name: 'prepared restart keeps original references',
      upper: 'prepared',
      lower: null,
      change: null,
      keep: false,
    ),
    (
      name: 'assetsActivated restart keeps original references',
      upper: 'assetsActivated',
      lower: null,
      change: null,
      keep: false,
    ),
    (
      name: 'preferencesApplied restart keeps original references',
      upper: 'preferencesApplied',
      lower: null,
      change: null,
      keep: false,
    ),
    (
      name: 'apiKeysApplied restart keeps original references',
      upper: 'apiKeysApplied',
      lower: null,
      change: null,
      keep: false,
    ),
    for (final lower in [
      DatabaseRestoreCrashPoint.prepared,
      DatabaseRestoreCrashPoint.liveFilesMoved,
    ])
      (
        name: lower == DatabaseRestoreCrashPoint.prepared
            ? 'lower prepared restart keeps original references'
            : 'lower prepared restart keeps original references: liveFilesMoved',
        upper: 'apiKeysApplied',
        lower: lower,
        change: null,
        keep: false,
      ),
    for (final lower in [
      DatabaseRestoreCrashPoint.rollbackReady,
      DatabaseRestoreCrashPoint.replacementPublished,
    ])
      (
        name: lower == DatabaseRestoreCrashPoint.rollbackReady
            ? 'rollbackReady restart resolves the published layout'
            : 'rollbackReady restart resolves the published layout: replacementPublished',
        upper: 'apiKeysApplied',
        lower: lower,
        change: null,
        keep: false,
      ),
    (
      name: 'rollbackReady restart resolves the published layout: no original',
      upper: 'apiKeysApplied',
      lower: DatabaseRestoreCrashPoint.replacementPublished,
      change: 'no original',
      keep: true,
    ),
    (
      name: 'lower installed restart keeps matching candidate references',
      upper: 'apiKeysApplied',
      lower: DatabaseRestoreCrashPoint.installed,
      change: null,
      keep: true,
    ),
    (
      name: 'pre-databaseInstalled changed main matches master',
      upper: 'apiKeysApplied',
      lower: null,
      change: 'writable rebuild',
      keep: true,
    ),
    for (final phase in ['apiKeysApplied', 'databaseInstalled'])
      (
        name: 'an older changed main keeps its keys and files at $phase',
        upper: phase,
        lower: null,
        change: 'older changed main',
        keep: true,
      ),
    (
      name: 'databaseInstalled restart keeps matching candidate references',
      upper: 'databaseInstalled',
      lower: null,
      change: null,
      keep: true,
    ),
    (
      name: 'databaseInstalled changed main keeps candidate references',
      upper: 'databaseInstalled',
      lower: null,
      change: 'later write',
      keep: true,
    ),
    (
      name: 'databaseInstalled rollback restart keeps original references',
      upper: 'databaseInstalled',
      lower: null,
      change: 'controller rollback',
      keep: false,
    ),
    for (final attachment in ['missing', 'truncated', 'intact'])
      (
        name: 'older committed cleanup with guest attachment $attachment',
        upper: 'committed',
        lower: null,
        change: 'committed attachment $attachment',
        keep: true,
      ),
    (
      name: 'committed restart keeps current references',
      upper: 'committed',
      lower: null,
      change: null,
      keep: true,
    ),
    (
      name: 'matching workspace rejection uses master rollback',
      upper: 'databaseInstalled',
      lower: null,
      change: 'damaged publication',
      keep: false,
    ),
    for (final lower in [
      DatabaseRestoreCrashPoint.prepared,
      DatabaseRestoreCrashPoint.rollbackReady,
    ])
      for (final damage in ['missing main', 'rollback sidecar'])
        (
          name: '${lower.name} blocks with no rollback main and $damage',
          upper: 'apiKeysApplied',
          lower: lower,
          change: damage,
          keep: false,
        ),
    for (final damage in ['missing main', 'damaged main', 'invalid main'])
      for (final fallback in ['fallback', 'no fallback'])
        (
          name: 'installed resolves $damage with $fallback',
          upper: 'apiKeysApplied',
          lower: DatabaseRestoreCrashPoint.installed,
          change: '$damage, $fallback',
          keep: false,
        ),
    (
      name: 'malformed lower slot clears beside a canonical database',
      upper: 'apiKeysApplied',
      lower: null,
      change: 'malformed lower slot',
      keep: false,
    ),
    (
      name: 'invalid upper receipt blocks before lower reconciliation',
      upper: 'apiKeysApplied',
      lower: DatabaseRestoreCrashPoint.installed,
      change: 'invalid upper receipt',
      keep: false,
    ),
  ]) {
    test(cut.name, () async {
      final root = await _isolatedRoot('restore-image-');
      final backup = await _buildBackup(root);
      final file = await AppDatabase.getDatabaseFile();
      final attachments = await AppDirectories.getAttachmentsDirectory(
        identity: const LocalDataIdentity.guest(),
      );
      final originalFile = File(p.join(attachments.path, 'original.txt'))
        ..writeAsBytesSync([1, 2, 3], flush: true);
      final preferences = _MemoryPreferenceStore({'theme_mode_v3': 'light'});
      final secure = _MemorySecureStorage(
        apiKeys: {'api_key_openrouter': 'original-api-key'},
      );
      final checksWriterInterruption =
          cut.lower == null &&
          !cut.keep &&
          (cut.change == null || cut.change == 'controller rollback');
      BackupRestoreCrashPoint? lastCrashPoint;
      _RestoreImage? image;
      void capture() {
        expect(image, isNull);
        image = _RestoreImage.capture(root, secure, preferences);
        expect(jsonDecode(image!.receipt)['phase'], cut.upper);
      }

      final db = AppDatabase.forTesting(
        NativeDatabase(file),
        afterRestoreCrashPoint: (point) {
          if (point != cut.lower) return;
          capture();
          throw StateError('interrupted after durable database boundary');
        },
      );
      await _seedAttachment(db, 'original database', originalFile.path);
      final sync = _restoreSync();
      final syncAuth = MockSyncAuthService();
      when(() => syncAuth.isSyncEnabled()).thenAnswer((_) async => false);
      final hooks = _PartitionHooks(sync);
      final olderChanged = cut.change == 'older changed main';
      final writableRebuild =
          cut.change == 'writable rebuild' ||
          olderChanged && cut.upper == 'apiKeysApplied';
      if (writableRebuild) {
        hooks.onRebuild = () async {
          if (image != null) return;
          _checkpointLaterWrite(file);
          capture();
          throw StateError('interrupted during writable rebuild');
        };
      }
      if (cut.upper == 'committed') {
        secure.onJournalWrite = (encoded) {
          if (jsonDecode(encoded)['phase'] == 'committed') capture();
        };
      }
      final writer = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          secureStorageProvider.overrideWithValue(secure),
          syncAuthProvider.overrideWithValue(syncAuth),
          syncServiceProvider.overrideWithValue(sync),
          localDataPartitionHooksProvider.overrideWithValue(hooks),
          backupServiceProvider.overrideWith(
            (ref) => BackupService(
              ref,
              secureStorage: secure,
              preferenceStore: preferences,
              afterRestoreCrashPoint: (point) {
                lastCrashPoint = point;
                if (cut.lower != null ||
                    writableRebuild ||
                    point.name != cut.upper) {
                  return;
                }
                capture();
                throw StateError('interrupted after durable backup boundary');
              },
            ),
          ),
        ],
      );
      try {
        final result = await writer
            .read(backupServiceProvider)
            .restoreFromFile(
              filePath: backup.path,
              securityKey: 'restore-password',
            );
        expect(result.success, cut.upper == 'committed', reason: result.error);
        if (checksWriterInterruption) {
          expect(lastCrashPoint?.name, cut.upper);
          expect(secure.restoreTransaction, isNotNull);
          expect(
            await _restoredAssetFileCount(),
            cut.upper == 'prepared' ? 0 : 1,
          );
          final preferencesWereApplied =
              cut.upper != 'prepared' && cut.upper != 'assetsActivated';
          expect(
            preferences.values['theme_mode_v3'],
            preferencesWereApplied ? 'dark' : 'light',
          );
          final apiKeysWereApplied =
              cut.upper == 'apiKeysApplied' || cut.upper == 'databaseInstalled';
          expect(
            secure.apiKeys['api_key_openrouter'],
            apiKeysWereApplied ? 'restored-api-key' : 'original-api-key',
          );
        }
      } finally {
        writer.dispose();
        await _closeIfOpen(db);
      }

      if (cut.change != 'controller rollback') {
        image!.restore(root, secure, preferences);
      }
      final receipt =
          jsonDecode(secure.restoreTransaction!) as Map<String, dynamic>;
      final asset = (receipt['assets'] as List).first as Map;
      final active = Directory(asset['active'] as String);
      final stage = Directory(asset['stage'] as String);
      final rollback = File('${file.path}.restore-rollback');
      final slots = _lowerSlots(file);
      final change = cut.change ?? '';
      if (change == 'no original' ||
          change == 'rollback sidecar' ||
          change.endsWith('no fallback')) {
        if (rollback.existsSync()) rollback.deleteSync();
      }
      if (change.startsWith('missing main')) {
        if (cut.lower == DatabaseRestoreCrashPoint.rollbackReady) {
          rollback.deleteSync();
        }
        if (file.existsSync()) file.deleteSync();
      }
      if (change == 'rollback sidecar') {
        if (!file.existsSync()) {
          // Move the retained original back to the canonical name while
          // leaving the rollbackReady journal and a residual sidecar.
          final retained = image!.files[rollback.path]!;
          file.writeAsBytesSync(retained, flush: true);
        }
        File('${rollback.path}-wal').writeAsBytesSync([8], flush: true);
      }
      if (change.startsWith('damaged main')) {
        final bytes = file.readAsBytesSync();
        file.writeAsBytesSync(
          bytes..fillRange(4096, bytes.length, 0xff),
          flush: true,
        );
      }
      if (change.startsWith('invalid main')) {
        final invalid = sqlite.sqlite3.open(file.path);
        try {
          invalid.execute('PRAGMA user_version = 0');
        } finally {
          invalid.close();
        }
      }
      if (change == 'malformed lower slot') {
        slots.first.writeAsStringSync('{');
      }
      if (change == 'invalid upper receipt') secure.restoreTransaction = '{';

      String? candidatePath;
      if (cut.keep || change == 'damaged publication') {
        candidatePath = await _attachmentPath(file);
        expect(p.isWithin(active.path, candidatePath), isTrue);
        expect(File(candidatePath).readAsBytesSync(), [4, 5, 6]);
      }
      if (change.startsWith('committed attachment ')) {
        expect(rollback.existsSync(), isTrue);
        expect(
          slots.any((slot) => _readLowerSlot(slot)['phase'] == 'installed'),
          isTrue,
        );
        expect((asset['files'] as Map).isNotEmpty, isTrue);
        // Keep the installed journal mode when simulating a later write.
        final raw = sqlite.sqlite3.open(file.path);
        try {
          raw
            ..execute('PRAGMA user_version = 73')
            ..execute(
              "INSERT INTO conversations (title) VALUES ('later write')",
            );
        } finally {
          raw.close();
        }
        secure.apiKeys['api_key_openrouter'] = 'later-value';
        final attachment = File(candidatePath!);
        if (change.endsWith('intact')) {
          await _recover(secure, preferences);
          expect(secure.restoreTransaction, isNull);
          expect(rollback.existsSync(), isFalse);
          expect(slots.any((slot) => slot.existsSync()), isFalse);
          expect(await _titles(file), ['restored database', 'later write']);
          expect(secure.apiKeys['api_key_openrouter'], 'later-value');
          expect(attachment.readAsBytesSync(), [4, 5, 6]);
        } else {
          if (change.endsWith('missing')) {
            attachment.deleteSync();
          } else {
            attachment.writeAsBytesSync([4]);
          }
          await _expectBlockedImageTwice(root, secure, preferences);
        }
        return;
      }
      if (change == 'damaged publication') {
        File(candidatePath!).writeAsBytesSync([9, 9, 9]);
      }
      if (change == 'later write' || olderChanged && !writableRebuild) {
        _checkpointLaterWrite(file);
      }
      final changedMain =
          change == 'later write' || writableRebuild || olderChanged;
      if (changedMain) {
        expect(_fingerprint(file), isNot(receipt['candidateFingerprint']));
      }
      Future<void> expectBlockedWithoutChanges() async {
        final before = _RestoreImage.capture(root, secure, preferences);
        await _expectRecoveryBlocked(secure, preferences);
        expect(secure.restoreTransaction, before.receipt);
        expect(secure.apiKeys, before.keys);
        expect(preferences.values, before.preferences);
        for (final entry in before.files.entries) {
          expect(
            File(entry.key).readAsBytesSync(),
            entry.value,
            reason: entry.key,
          );
        }
      }

      if (olderChanged) {
        expect(
          slots.any((slot) => _readLowerSlot(slot)['phase'] == 'installed'),
          isTrue,
        );
        final raw = sqlite.sqlite3.open(file.path);
        try {
          raw.execute('PRAGMA user_version = 73');
        } finally {
          raw.close();
        }

        // A changed main needs the previous copy and every promised file.
        // Recovery can retry as soon as the missing file becomes readable.
        final unavailable = writableRebuild ? File(candidatePath!) : rollback;
        final held = unavailable.renameSync('${unavailable.path}.held');
        await expectBlockedWithoutChanges();
        held.renameSync(unavailable.path);
      }

      final blocked =
          change == 'missing main' ||
          change == 'rollback sidecar' ||
          change.endsWith('no fallback') ||
          // An unversioned database cannot prove either outcome.
          change.startsWith('invalid main') ||
          change == 'invalid upper receipt';
      if (blocked) {
        await expectBlockedWithoutChanges();
        return;
      }
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await _recover(secure, preferences);
      expect(secure.restoreTransaction, isNull);
      if (olderChanged) {
        expect(
          [secure.apiKeys, File(candidatePath!).existsSync()],
          [image!.keys, true],
        );
      }
      if (changedMain && !olderChanged) {
        // The upper fingerprint mismatch leaves the lower copy and journal
        // for the ordinary database opener to reconcile.
        expect(rollback.existsSync(), isTrue);
        expect(slots.any((slot) => slot.existsSync()), isTrue);
        final reopened = AppDatabase.unencryptedForTesting();
        try {
          await reopened.customSelect('SELECT 1').getSingle();
        } finally {
          await reopened.close();
        }
      }
      expect(slots.any((slot) => slot.existsSync()), isFalse);
      expect(rollback.existsSync(), isFalse);
      expect(_scratch(root, secure.localDataIdentity).existsSync(), isFalse);
      expect(
        preferences.values['theme_mode_v3'],
        cut.keep && (!changedMain || olderChanged) ? 'dark' : 'light',
      );
      if (checksWriterInterruption) {
        expect(secure.apiKeys, {'api_key_openrouter': 'original-api-key'});
      } else {
        expect(
          secure.apiKeys['api_key_openrouter'],
          preferences.values['theme_mode_v3'] == 'dark'
              ? 'restored-api-key'
              : 'original-api-key',
        );
      }
      expect(
        await _attachmentPath(file),
        candidatePath != null && cut.keep ? candidatePath : originalFile.path,
      );
      expect(originalFile.readAsBytesSync(), [1, 2, 3]);
      expect(await _titles(file), [
        cut.keep ? 'restored database' : 'original database',
        if (changedMain) 'later write',
      ]);
      if (change == 'damaged publication') {
        expect(logs.join('\n'), contains('workspace_validation'));
      }
      if (cut.keep && change != 'writable rebuild') {
        expect(File(candidatePath!).readAsBytesSync(), [4, 5, 6]);
      } else if (change != 'controller rollback') {
        expect(active.existsSync(), isFalse);
        expect(stage.existsSync(), isFalse);
      }
      if (checksWriterInterruption) {
        expect(
          await _restoredAssetFileCount(),
          change == 'controller rollback' ? 1 : 0,
        );
      }
    });
  }

  test(
    'stale successful journal preserves attachments and later user writes',
    () async {
      final parent = Directory('build/test-tmp')..createSync(recursive: true);
      final root = await parent.absolute.createTemp('stale-success-');
      final oldPlatform = PathProviderPlatform.instance;
      AppDirectories.clearCache();
      PathProviderPlatform.instance = _FakePathProviderPlatform(root.path);
      addTearDown(() async {
        AppDirectories.clearCache();
        PathProviderPlatform.instance = oldPlatform;
        await root.delete(recursive: true);
      });
      final backup = await _buildBackup(root);
      final file = await AppDatabase.getDatabaseFile();
      await file.parent.create(recursive: true);
      final original = AppDatabase.forTesting(NativeDatabase(file));
      await insertTestConversation(original, title: 'original database');
      final preferences = _MemoryPreferenceStore({'theme_mode_v3': 'light'});
      final secure = _MemorySecureStorage(
        apiKeys: {'api_key_openrouter': 'original'},
      )..failJournalDeletion = true;
      final syncAuth = MockSyncAuthService();
      when(() => syncAuth.isSyncEnabled()).thenAnswer((_) async => false);
      final sync = MockSyncService();
      when(() => sync.beginDatabaseRestore()).thenAnswer((_) async {});
      when(() => sync.endDatabaseRestore()).thenReturn(null);
      final hooks = _PartitionHooks(sync);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(original),
          secureStorageProvider.overrideWithValue(secure),
          syncAuthProvider.overrideWithValue(syncAuth),
          syncServiceProvider.overrideWithValue(sync),
          localDataPartitionHooksProvider.overrideWithValue(hooks),
          backupServiceProvider.overrideWith(
            (ref) => BackupService(
              ref,
              preferenceStore: preferences,
              secureStorage: secure,
            ),
          ),
        ],
      );
      var committedBeforeAdmission = false;
      secure.onJournalWrite = (encoded) {
        if ((jsonDecode(encoded) as Map)['phase'] == 'committed') {
          expect(
            container.read(localDataPartitionAccessProvider),
            LocalDataPartitionAccess.switching,
          );
          committedBeforeAdmission = true;
        }
      };
      try {
        final result = await container
            .read(backupServiceProvider)
            .restoreFromFile(
              filePath: backup.path,
              securityKey: 'restore-password',
            );
        expect(result.success, isTrue, reason: result.error);
        expect(secure.restoreTransaction, isNotNull);
        expect(logs.join('\n'), contains('backup.restore_cleanup.degraded'));
        expect(await _restoredAssetFileCount(), 1);
      } finally {
        container.dispose();
        await _closeIfOpen(original);
      }
      final updated = AppDatabase.forTesting(NativeDatabase(file));
      try {
        await insertTestConversation(updated, title: 'after restore');
      } finally {
        await updated.close();
      }
      final restoredRoot = await AppDirectories.getAttachmentsDirectory(
        identity: const LocalDataIdentity.guest(),
      );
      final restoredFile = Directory(
        p.join(restoredRoot.path, 'restored'),
      ).listSync(recursive: true).whereType<File>().single;
      await restoredFile.writeAsBytes([9, 8, 7, 6]);
      preferences.values['theme_mode_v3'] = 'system';
      secure.apiKeys = {'api_key_openrouter': 'later-key'};
      secure.failJournalDeletion = false;
      final recovery = ProviderContainer(
        overrides: [
          localDataPartitionHooksProvider.overrideWithValue(hooks),
          secureStorageProvider.overrideWithValue(secure),
          backupServiceProvider.overrideWith(
            (ref) => BackupService(
              ref,
              preferenceStore: preferences,
              secureStorage: secure,
            ),
          ),
        ],
      );
      try {
        await recovery.read(backupServiceProvider).recoverPendingRestore();
        expect(await _restoredAssetFileCount(), 1);
        expect(await restoredFile.readAsBytes(), [9, 8, 7, 6]);
        expect(preferences.values['theme_mode_v3'], 'system');
        expect(secure.apiKeys, {'api_key_openrouter': 'later-key'});
        expect(secure.restoreTransaction, isNull);
        expect(committedBeforeAdmission, isTrue);
        await AppDatabase.inspectFileReadOnly(file, (db) async {
          final rows = await db
              .customSelect('SELECT title FROM conversations ORDER BY id')
              .get();
          expect(rows.map((r) => r.read<String>('title')), [
            'restored database',
            'after restore',
          ]);
        });
      } finally {
        recovery.dispose();
      }
    },
  );

  test('old pending restore keeps the destination device app lock', () async {
    final root = await Directory.systemTemp.createTemp(
      'unbound-backup-old-lock-recovery-',
    );
    addTearDown(() async {
      AppDirectories.clearCache();
      if (await root.exists()) await root.delete(recursive: true);
    });
    AppDirectories.clearCache();
    PathProviderPlatform.instance = _FakePathProviderPlatform(root.path);

    final liveFile = await AppDatabase.getDatabaseFile();
    await liveFile.parent.create(recursive: true);
    final liveDatabase = AppDatabase.forTesting(NativeDatabase(liveFile));
    await insertTestConversation(liveDatabase, title: 'installed database');
    await liveDatabase.close();
    final fingerprint = sha256.convert(await liveFile.readAsBytes()).toString();

    SharedPreferences.setMockInitialValues({
      'theme_mode': 2,
      'app_lock_mode': 1,
      'app_lock_pin_hash': 'archive-pin-hash',
      'app_lock_pin_length': 4,
      'app_lock_on_background': true,
      'app_lock_delay': 0,
    });
    final preferences = await SharedPreferences.getInstance();
    final secureStorage = _MemorySecureStorage(apiKeys: const {});
    secureStorage.restoreTransaction = jsonEncode({
      'version': 1,
      'identity': 'guest',
      'phase': 'databaseInstalled',
      'candidateFingerprint': fingerprint,
      'preferencesIncluded': true,
      'oldPreferences': {
        'theme_mode': 1,
        'app_lock_mode': 2,
        'app_lock_pin_hash': 'destination-pin-hash',
        'app_lock_pin_length': 6,
        'app_lock_on_background': false,
        'app_lock_delay': 60,
      },
      'newPreferences': {
        'theme_mode': 2,
        'app_lock_mode': 1,
        'app_lock_pin_hash': 'archive-pin-hash',
        'app_lock_pin_length': 4,
        'app_lock_on_background': true,
        'app_lock_delay': 0,
      },
      'apiKeysIncluded': false,
      'oldApiKeys': <String, String>{},
      'newApiKeys': <String, String>{},
      'assets': <Object>[],
    });
    final oldSync = MockSyncService();
    when(() => oldSync.beginDatabaseRestore()).thenAnswer((_) async {});
    when(() => oldSync.endDatabaseRestore()).thenReturn(null);
    final container = ProviderContainer(
      overrides: [
        localDataPartitionHooksProvider.overrideWithValue(
          _PartitionHooks(oldSync),
        ),
        secureStorageProvider.overrideWithValue(secureStorage),
        backupServiceProvider.overrideWith(
          (ref) => BackupService(ref, secureStorage: secureStorage),
        ),
      ],
    );
    addTearDown(container.dispose);

    await clearPreviousInstallPin(preferences);
    await container.read(backupServiceProvider).recoverPendingRestore();
    await waitForStartupAppLock(container);
    expect(container.read(appLockSettingsProvider).mode, AppLockMode.biometric);

    expect(secureStorage.restoreTransaction, isNull);
    expect(preferences.get('theme_mode'), 2);
    expect(preferences.get('app_lock_mode'), 2);
    expect(preferences.get('app_lock_pin_hash'), 'destination-pin-hash');
    expect(preferences.get('app_lock_pin_length'), 6);
    expect(preferences.get('app_lock_on_background'), isFalse);
    expect(preferences.get('app_lock_delay'), 60);
  });

  // Old (v1) and fresh-sanitized (v4) receipts roll forward at
  // databaseInstalled. The staged answer meets the saved preimage and the
  // current store: a refusal from either wins and an absent answer keeps it.
  const absent = #absent;
  for (final version in [1, 4]) {
    for (final (name, old, staged, current, crashOnly, expected) in [
      ('preimage no, staged yes', false, true, true, absent, false),
      ('newer no over staged yes', true, true, false, absent, false),
      ('newer no over empty preimage', absent, true, false, absent, false),
      ('staged removal keeps no', false, absent, false, absent, false),
      ('staged removal keeps yes', true, absent, true, absent, true),
      ('interrupted removal keeps yes', true, absent, absent, absent, true),
      ('crash-only no blocks yes', absent, true, absent, false, false),
      ('yes into empty', absent, true, absent, absent, true),
    ]) {
      test('v$version recovery reporting answer: $name', () async {
        final root = await Directory.systemTemp.createTemp(
          'unbound-backup-reporting-recovery-',
        );
        addTearDown(() async {
          AppDirectories.clearCache();
          if (await root.exists()) await root.delete(recursive: true);
        });
        AppDirectories.clearCache();
        PathProviderPlatform.instance = _FakePathProviderPlatform(root.path);
        final liveFile = await AppDatabase.getDatabaseFile();
        await liveFile.parent.create(recursive: true);
        final liveDatabase = AppDatabase.forTesting(NativeDatabase(liveFile));
        await insertTestConversation(liveDatabase, title: 'installed');
        await liveDatabase.close();

        Map<String, Object?> answer(Object? value) => {
          'theme_mode_v3': 'dark',
          'analytics_enabled': value == absent ? null : value,
        };
        final preferences = _MemoryPreferenceStore({
          'theme_mode_v3': 'light',
          if (current != absent) 'analytics_enabled': current,
          if (crashOnly != absent) 'sentry_crash_reporting_enabled': crashOnly,
        });
        final secure = _MemorySecureStorage(apiKeys: const {});
        secure.restoreTransaction = jsonEncode({
          'version': version,
          if (version == 4) 'portability': {'state': 'freshSanitized'},
          'identity': 'guest',
          'phase': 'databaseInstalled',
          'candidateFingerprint': _fingerprint(liveFile),
          'preferencesIncluded': true,
          'oldPreferences': answer(old)..['theme_mode_v3'] = 'light',
          'newPreferences': answer(staged),
          'apiKeysIncluded': false,
          'oldApiKeys': <String, String>{},
          'newApiKeys': <String, String>{},
          'assets': <Object>[],
        });

        await _recover(secure, preferences);
        await _recover(secure, preferences);

        expect(secure.restoreTransaction, isNull);
        expect(preferences.values, {
          'theme_mode_v3': 'dark',
          'analytics_enabled': expected,
          if (crashOnly != absent) 'sentry_crash_reporting_enabled': crashOnly,
        });
      });
    }
  }
}
