// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_encryption.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/settings/data/providers/settings_backup_controller.dart';
import 'package:unboundchat/features/tasks/data/tasks_providers.dart';
import 'package:unboundchat/services/agent/agent_reminder_service.dart';
import 'package:unboundchat/services/backup/backup_service.dart';
import 'package:unboundchat/services/hermes/hermes_media_vault.dart';
import 'package:unboundchat/services/local_data/riverpod_local_data_partition_hooks.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import 'mock_backup_scheduler.dart';
import 'mock_services.dart' show MockSyncAuthService, MockSyncService;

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

class _MockReminders extends Mock implements AgentReminderService {}

final class BackupRestoreFixture {
  late final Directory root;
  final _originalPaths = PathProviderPlatform.instance;
  ProviderContainer? _container;
  AppDatabase? _database;
  final secureValues = <String, String>{};

  /// The key whose deletion the device refuses.
  String? failingSecureDelete;
  final _auth = MockSyncAuthService();
  final sync = MockSyncService();
  final scheduler = MockBackupScheduler();
  final AgentReminderService reminders = _MockReminders();
  ProviderContainer get container => _container!;
  AppDatabase get database => _database!;
  BackupService get backup => container.read(backupServiceProvider);
  List<Override> get _serviceOverrides => [
    syncAuthProvider.overrideWithValue(_auth),
    syncServiceProvider.overrideWithValue(sync),
    settingsBackupSchedulerProvider.overrideWithValue(scheduler),
    taskReminderServiceProvider.overrideWithValue(reminders),
  ];

  static const _channel = MethodChannel(
    'plugins.it_nomads.com/flutter_secure_storage',
  );

  Future<void> initialize() async {
    final parent = Directory('build/test-tmp').absolute
      ..createSync(recursive: true);
    root = await parent.createTemp('fresh-restore-');
    when(_auth.isSyncEnabled).thenAnswer((_) async => false);
    when(() => _auth.isAuthenticated).thenReturn(false);
    when(sync.beginDatabaseRestore).thenAnswer((_) async {});
    when(sync.beginLocalDataPartitionSwitch).thenAnswer((_) async {});
    when(sync.endDatabaseRestore).thenReturn(null);
    when(scheduler.unbindActiveIdentity).thenAnswer((_) async {});
    when(scheduler.rebindActiveIdentity).thenAnswer((_) async {});
    when(() => reminders.supportsScheduling).thenReturn(true);
    when(reminders.list).thenAnswer((_) async => []);
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'UnboundChat',
      packageName: 'com.unboundchat.test',
      version: '1.5.159',
      buildNumber: '544',
      buildSignature: '',
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          final args =
              (call.arguments as Map?)?.cast<String, dynamic>() ?? const {};
          switch (call.method) {
            case 'read':
              return secureValues[args['key']];
            case 'write':
              secureValues[args['key'] as String] = args['value'] as String;
              return null;
            case 'delete':
              if (args['key'] == failingSecureDelete) {
                throw PlatformException(code: 'refused');
              }
              secureValues.remove(args['key']);
              return null;
            case 'readAll':
              return Map<String, String>.from(secureValues);
            case 'deleteAll':
              secureValues.clear();
              return null;
            case 'containsKey':
              return secureValues.containsKey(args['key']);
            default:
              throw UnsupportedError('Unexpected secure-storage operation');
          }
        });
  }

  Future<void> destination(
    Directory device,
    LocalDataIdentity identity, {
    bool useProductionHooks = false,
    LocalDataPartitionHooks? hooks,
  }) async {
    _container?.dispose();
    await _database?.close();
    AppDirectories.clearCache();
    PathProviderPlatform.instance = _FakePathProviderPlatform(device.path);
    secureValues[SecureDatabaseEncryptionKeyStore().physicalKeyForTesting(
          identity,
        )] =
        '34' * 32;
    if (!useProductionHooks) _database = AppDatabase(identity: identity);
    _container = ProviderContainer(
      overrides: [
        if (useProductionHooks)
          databaseProvider.overrideWith((ref) {
            final value = _database = AppDatabase(identity: identity);
            ref.onDispose(() => unawaited(value.close()));
            return value;
          })
        else
          databaseProvider.overrideWithValue(database),
        ..._serviceOverrides,
        if (useProductionHooks)
          localDataPartitionHooksProvider.overrideWith(
            RiverpodLocalDataPartitionHooks.new,
          )
        else if (hooks != null)
          localDataPartitionHooksProvider.overrideWithValue(hooks),
      ],
    );
    container.read(localDataIdentityProvider.notifier).setForTesting(identity);
  }

  Future<void> reopen(LocalDataPartitionHooks hooks) async {
    _database = AppDatabase(
      identity: container.read(localDataIdentityProvider),
    );
    container.updateOverrides([
      databaseProvider.overrideWithValue(database),
      ..._serviceOverrides,
      localDataPartitionHooksProvider.overrideWithValue(hooks),
    ]);
  }

  Future<void> close() async {
    _container?.dispose();
    await _database?.close();
    if (_database != null) {
      await HermesMediaVault.releaseClosedPartition(database.localDataIdentity);
    }
    AppDirectories.clearCache();
    PathProviderPlatform.instance = _originalPaths;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
    if (await root.exists()) await root.delete(recursive: true);
  }
}
