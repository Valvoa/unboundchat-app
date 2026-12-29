// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/tasks/data/tasks_providers.dart';
import 'package:unboundchat/services/agent/agent_reminder_service.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/local_data/riverpod_local_data_partition_hooks.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';

import 'fake_departure_auth.dart';
import 'fake_supabase_adapter.dart';
import 'fake_sync_server.dart';
import 'memory_identity_persistence.dart';
import 'recording_browser_profile_engine.dart';

const s7AccountId = 'sync-owner';
final s7Account = LocalDataIdentity.authenticated(s7AccountId);
const s7Guest = LocalDataIdentity.guest();

final class _TestPaths extends PathProviderPlatform {
  _TestPaths(this.root);

  final Directory root;

  @override
  Future<String?> getApplicationSupportPath() async => root.path;
  @override
  Future<String?> getApplicationDocumentsPath() async => root.path;
  @override
  Future<String?> getTemporaryPath() async => root.path;
}

/// The build-434 tombstone as seen by a second device with a live session.
final class S7Fixture {
  S7Fixture._(this.container, this.server, this.client, this._databases);

  final ProviderContainer container;
  final FakeSyncServer server;
  final FakeSupabaseAdapter client;
  final List<AppDatabase> _databases;
  bool _databasesClosed = false;

  Future<void> closeDatabases() async {
    if (_databasesClosed) return;
    for (final database in _databases) {
      await database.close();
    }
    _databasesClosed = true;
  }

  static Future<S7Fixture> start({
    List<Override> overrides = const [],
    Map<String, Object> preferences = const {},
    GoTrueClient? sdkAuth,
    bool hasExistingCloudCopy = true,
  }) async {
    SharedPreferences.setMockInitialValues(preferences);
    FlutterSecureStorage.setMockInitialValues({});
    final root = await Directory.systemTemp.createTemp('s7-cutover-');
    final previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TestPaths(root);
    AppDirectories.clearCache();

    final server = FakeSyncServer.entitled();
    final updated = server.newClient(userId: s7AccountId);
    if (hasExistingCloudCopy) {
      await updated.writeProfile({
        'id': s7AccountId,
        'encryption_salt': 'AAECAwQFBgcICQoLDA0ODw==',
        'is_deleted': false,
      });
    }
    final client = sdkAuth == null
        ? FakeSupabaseAdapter(updated, userEmail: 'sync-owner@example.test')
        : AuthOverrideSupabaseAdapter(updated, (_) => sdkAuth);
    final files = sdkAuth == null
        ? null
        : {
            for (final identity in [s7Account, s7Guest])
              identity: await AppDatabase.getDatabaseFile(identity: identity),
          };
    final databases = <AppDatabase>[];
    late final ProviderContainer container;
    container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        supabaseClientProvider.overrideWithValue(client),
        connectivityStreamProvider.overrideWith(
          (_) => Stream.value(NetworkStatus.online),
        ),
        localDataIdentityPersistenceProvider.overrideWithValue(
          MemoryIdentityPersistence()..value = s7Account,
        ),
        localDataPartitionHooksProvider.overrideWith(
          RiverpodLocalDataPartitionHooks.new,
        ),
        agentBrowserSessionEngineProvider.overrideWithValue(
          RecordingBrowserProfileEngine(),
        ),
        taskReminderServiceProvider.overrideWithValue(
          AgentReminderService(
            channelName: () => 'Test reminders',
            channelDescription: () => 'Test reminders',
            platform: TargetPlatform.linux,
          ),
        ),
        databaseProvider.overrideWith((ref) {
          final identity = ref.watch(localDataIdentityProvider);
          // Widget fake time needs a synchronous SQLite executor. Both
          // executors bind to the same identity-derived on-disk paths.
          final file = files?[identity];
          final database = file == null
              ? AppDatabase.unencryptedForTesting(identity: identity)
              : AppDatabase.forTesting(
                  NativeDatabase(file),
                  localDataIdentity: identity,
                  databaseFileOverride: file,
                );
          databases.add(database);
          ref.onDispose(() => unawaited(database.close()));
          return database;
        }),
        syncAuthProvider.overrideWith((ref) {
          final coordinator = ref.watch(authDepartureCoordinatorProvider);
          final service = SyncAuthService(
            supabaseClient: client,
            onWipedAccountSignOut: ref
                .read(syncStoppedAccountFlagProvider.notifier)
                .recordWipedAccountSignOut,
            secureStorage: ref.watch(secureStorageProvider),
            accountReplacementCoordinator: coordinator,
            prepareAuthDeparture: coordinator.prepare,
            activateLocalDataIdentityWithAuthority:
                (userId, {required isCurrent}) => activateAuthLocalDataIdentity(
                  container.read,
                  userId,
                  isCurrent: isCurrent,
                ),
          );
          ref.onDispose(service.dispose);
          return service;
        }),
        ...overrides,
      ],
    );
    final fixture = S7Fixture._(container, server, client, databases);
    addTearDown(() async {
      container.dispose();
      await fixture.closeDatabases().timeout(const Duration(seconds: 5));
      if (sdkAuth == null) client.auth.dispose();
      AppDirectories.clearCache();
      PathProviderPlatform.instance = previousPaths;
      await root.delete(recursive: true);
    });
    await container
        .read(localDataIdentityProvider.notifier)
        .activate(s7Account);
    await container
        .read(localDataSyncConfirmationProvider.notifier)
        .activate(s7Account);
    container
        .read(authDepartureCoordinatorProvider)
        .followAuthenticatedIdentity(
          container.read(localDataPartitionControllerProvider.notifier),
          client.auth,
        );
    return fixture;
  }

  Future<void> applyBuild434Tombstone() async {
    final legacy = server.newClient(userId: s7AccountId);
    await legacy.writeProfileAsClient({
      'encryption_salt': 'DELETED',
      'is_deleted': true,
      'sync_version': 0,
      'failed_decryption_attempts': 0,
    });
  }
}
