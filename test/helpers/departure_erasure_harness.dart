// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
// ignore: depend_on_referenced_packages
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/departed_account_erasure.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/settings/data/providers/settings_backup_controller.dart';
import 'package:unboundchat/features/tasks/data/tasks_providers.dart';
import 'package:unboundchat/features/tasks/data/tasks_repository.dart';
import 'package:unboundchat/services/agent/agent_reminder_service.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/backup/backup_service.dart';
import 'package:unboundchat/services/e2e/device_key_store.dart';
import 'package:unboundchat/services/local_data/riverpod_local_data_partition_hooks.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/sync/bounded_postgrest.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import 'memory_identity_persistence.dart';
import 'mock_backup_scheduler.dart';
import 'mock_services.dart';
import 'recording_browser_profile_engine.dart';
import 'reminder_tasks_repository.dart';

final class _Paths extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
  @override
  Future<String?> getTemporaryPath() async => '$root/tmp';
}

/// Task reconciliation that a startup test can hold at its first call.
final class HeldStartupTasks extends ReminderTasksRepository {
  final entered = Completer<void>();
  final release = Completer<void>();
  bool hold = false;
  @override
  Future<TaskReminderReconciliationReport> reconcileTaskReminders() async {
    if (hold) {
      entered.complete();
      await release.future;
      hold = false;
    }
    return super.reconcileTaskReminders();
  }
}

/// In-memory secure storage whose next delete of one key can fail once.
final class DepartureSecureStorage extends TestFlutterSecureStoragePlatform {
  DepartureSecureStorage() : super({});

  /// The next delete of this key throws, then the key is forgotten.
  String? failNextDeleteOf;
  Future<void> Function(String key)? beforeDelete;

  @override
  Future<void> delete({
    required String key,
    required Map<String, String> options,
  }) async {
    if (beforeDelete case final callback?) await callback(key);
    if (key == failNextDeleteOf) {
      failNextDeleteOf = null;
      throw StateError('synthetic secure-storage failure');
    }
    await super.delete(key: key, options: options);
  }
}

final class DepartureSupabaseClient extends Mock implements SupabaseClient {}

final class DepartureGoTrueClient extends Mock implements GoTrueClient {}

final class DepartureGoTrueAdmin extends Mock implements GoTrueAdminApi {}

final class DepartureFunctionsClient extends Mock implements FunctionsClient {}

User _user(String id) => User(
  id: id,
  appMetadata: const {},
  userMetadata: const {},
  aud: 'authenticated',
  createdAt: '',
);

Session _sessionFor(User user) {
  final claims = base64UrlEncode(utf8.encode(jsonEncode({'exp': 1})));
  return Session(
    accessToken: 'fixture.$claims.fixture',
    tokenType: 'bearer',
    user: user,
  );
}

/// The production partition controller, hooks and SDK identity follower over
/// an in-memory database, mocked GoTrue and the mocked secure-storage plugin.
///
/// Seeds device keys and E2E records for the signed-in account [account],
/// another account [other] and Guest. Comparisons return booleans so a failing
/// test never prints private key records.
final class DepartureErasureHarness {
  final account = LocalDataIdentity.authenticated('synthetic-owner');
  final other = LocalDataIdentity.authenticated('synthetic-other');
  static const guest = LocalDataIdentity.guest();
  static const secure = FlutterSecureStorage();

  late Directory _root;
  late PathProviderPlatform _oldPaths;
  late ProviderContainer container;
  late DepartureSecureStorage storage;
  late HeldStartupTasks tasks;
  late DepartureGoTrueClient auth;
  late DepartureGoTrueAdmin admin;
  late DepartureSupabaseClient client;
  late StreamController<AuthState> changes;
  User? user;
  Session? session;
  late Map<String, String> accountRecords;
  late Map<String, String> otherRecords;
  late Map<String, String> guestRecords;
  late Map<String, String> retainedRecords;
  late List<String> logs;

  void loseAuth() {
    user = null;
    session = null;
    changes.add(const AuthState(AuthChangeEvent.signedOut, null));
  }

  void signInAs(LocalDataIdentity identity) {
    user = _user(identity.userId!);
    session = _sessionFor(user!);
    changes.add(AuthState(AuthChangeEvent.signedIn, session));
  }

  ProviderContainer _createContainer(List<Override> overrides) {
    final backup = MockBackupService();
    when(backup.recoverPendingRestore).thenAnswer((_) async {});
    when(backup.protectCommittedMediaRestore).thenAnswer((_) async {});
    final scheduler = MockBackupScheduler();
    when(scheduler.rebindActiveIdentity).thenAnswer((_) async {});
    when(scheduler.unbindActiveIdentity).thenAnswer((_) async {});
    return ProviderContainer(
      overrides: [
        agentBrowserSessionEngineProvider.overrideWithValue(
          RecordingBrowserProfileEngine(),
        ),
        localDataIdentityPersistenceProvider.overrideWithValue(
          MemoryIdentityPersistence()..value = account,
        ),
        localDataPartitionHooksProvider.overrideWith(
          RiverpodLocalDataPartitionHooks.new,
        ),
        databaseProvider.overrideWith((ref) {
          final db = AppDatabase.forTesting(
            NativeDatabase.memory(),
            localDataIdentity: ref.watch(localDataIdentityProvider),
          );
          ref.onDispose(() => unawaited(db.close()));
          return db;
        }),
        conversationRepositoryProvider.overrideWith(
          (ref) => ConversationRepositoryImpl(ref.watch(databaseProvider)),
        ),
        secureStorageProvider.overrideWith(
          (ref) => SecureStorageService(
            localDataIdentity: ref.watch(localDataIdentityProvider),
          ),
        ),
        tasksRepositoryProvider.overrideWithValue(tasks),
        taskReminderServiceProvider.overrideWithValue(
          AgentReminderService(
            channelName: () => 'test',
            channelDescription: () => 'test',
            platform: TargetPlatform.linux,
          ),
        ),
        backupServiceProvider.overrideWithValue(backup),
        settingsBackupSchedulerProvider.overrideWithValue(scheduler),
        ...overrides,
      ],
    );
  }

  Future<Map<String, String>> _seedRecords(LocalDataIdentity identity) async {
    await DeviceKeyStore(identity: identity).loadOrCreate(createOwnerKey: true);
    final prefix = identity.isGuest
        ? 'unboundchat.guest.'
        : 'unboundchat.${identity.namespace}.';
    for (final suffix in [
      'e2e_v1.test.authority',
      'e2e_v1.test.state',
      'e2e_gateways_v1',
    ]) {
      await secure.write(key: '$prefix$suffix', value: 'synthetic-record');
    }
    return {
      for (final entry in (await secure.readAll()).entries)
        if (entry.key.startsWith(prefix) ||
            (identity.isGuest && entry.key == 'e2e_device_keys_v1'))
          entry.key: entry.value,
    };
  }

  /// Attaches the production follower, as startup does (`main.dart`).
  void attachFollower([GoTrueClient? sdk]) {
    container
        .read(authDepartureCoordinatorProvider)
        .followAuthenticatedIdentity(
          container.read(localDataPartitionControllerProvider.notifier),
          sdk ?? auth,
        );
  }

  /// The account's own device-key record, the erasure's final delete.
  String get accountDeviceKey =>
      'unboundchat.${account.namespace}.e2e_device_keys_v1';

  Future<void> setUp({List<Override> overrides = const []}) async {
    SharedPreferences.setMockInitialValues({});
    storage = DepartureSecureStorage();
    FlutterSecureStoragePlatform.instance = storage;
    _root = await Directory.systemTemp.createTemp('departure-erasure-test-');
    _oldPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(_root.path);
    AppDirectories.clearCache();
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
    tasks = HeldStartupTasks();
    auth = DepartureGoTrueClient();
    admin = DepartureGoTrueAdmin();
    client = DepartureSupabaseClient();
    user = _user(account.userId!);
    session = _sessionFor(user!);
    changes = StreamController<AuthState>.broadcast(sync: true);
    when(() => client.auth).thenReturn(auth);
    when(() => auth.admin).thenReturn(admin);
    when(() => auth.currentUser).thenAnswer((_) => user);
    when(() => auth.currentSession).thenAnswer((_) => session);
    when(() => auth.onAuthStateChange).thenAnswer((_) => changes.stream);
    when(() => auth.signOut(scope: SignOutScope.local)).thenAnswer((_) async {
      loseAuth();
    });
    when(
      () => admin.signOut(any(), scope: SignOutScope.global),
    ).thenAnswer((_) async {});
    container = _createContainer(overrides);
    container.read(localDataIdentityProvider.notifier).setForTesting(account);
    accountRecords = await _seedRecords(account);
    otherRecords = await _seedRecords(other);
    guestRecords = await _seedRecords(guest);
    retainedRecords = {...otherRecords, ...guestRecords};
    expect(accountRecords, hasLength(4));
    expect(retainedRecords, hasLength(8));
  }

  Future<void> tearDown() async {
    container.dispose();
    await changes.close();
    AppLogger.instance.clearSessionSink();
    AppDirectories.clearCache();
    PathProviderPlatform.instance = _oldPaths;
    await _root.delete(recursive: true);
  }

  /// Lines the E2E identity sink writes when it erases a namespace.
  Iterable<String> get identityWipes => logs.where(
    (line) =>
        line.contains('api.e2e_binding_removal.') &&
        line.contains('stage=identity_wipe'),
  );

  Future<bool> accountKeysErased() async {
    final after = await secure.readAll();
    return accountRecords.keys.every((key) => !after.containsKey(key));
  }

  Future<bool> accountKeysKept() async {
    final after = await secure.readAll();
    return accountRecords.keys.every(
      (key) => after[key] == accountRecords[key],
    );
  }

  Future<bool> otherKeysKept() async {
    final after = await secure.readAll();
    return retainedRecords.keys.every(
      (key) => after[key] == retainedRecords[key],
    );
  }

  /// Whether every seeded record in [records] is gone.
  Future<bool> recordsErased(Map<String, String> records) async {
    final after = await secure.readAll();
    return records.keys.every((key) => !after.containsKey(key));
  }

  /// Whether every seeded record in [records] is unchanged.
  Future<bool> recordsKept(Map<String, String> records) async {
    final after = await secure.readAll();
    return records.keys.every((key) => after[key] == records[key]);
  }

  /// The other account's own device-key record.
  String get otherDeviceKey =>
      'unboundchat.${other.namespace}.e2e_device_keys_v1';

  /// Waits, bounded, until [records] are erased. A ledger erase that a
  /// partition transition starts runs after that transition's listeners.
  Future<bool> untilErased(Map<String, String> records) async {
    for (var attempt = 0; attempt < 200; attempt++) {
      if (await recordsErased(records)) return true;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    return recordsErased(records);
  }

  /// Lets pending ledger work run, so a "kept" check is not just early.
  Future<void> settleLedgerWork() async {
    for (var attempt = 0; attempt < 20; attempt++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  /// The production partition activation, as `syncAuthProvider` wires it.
  Future<bool> activateIdentity(
    String? userId, {
    required bool Function() isCurrent,
  }) => activateAuthLocalDataIdentity(
    container.read,
    userId,
    isCurrent: isCurrent,
  );

  /// The production deletion cutover, as `syncAuthProvider` wires it.
  Future<bool> deleteLocalAccount({
    required LocalDataIdentity expectedIdentity,
    required bool Function() isCurrent,
    required bool Function() canRetry,
    required Future<void> Function() deleteRemoteAccount,
    required LocalDataAccountErasureIntent? Function() confirmedRemoteIntent,
    required Future<void> Function() clearAuthStorage,
    required Future<void> Function() finalizeDeletion,
  }) async {
    final partition = await container
        .read(localDataPartitionControllerProvider.notifier)
        .deleteActiveAccountAndSwitchToGuest(
          expectedIdentity: expectedIdentity,
          isCurrent: isCurrent,
          canRetry: canRetry,
          requireConfirmedIntent: true,
          deleteRemoteAccount: deleteRemoteAccount,
          confirmedRemoteIntent: confirmedRemoteIntent,
          clearAuthStorage: clearAuthStorage,
          finalizeDeletion: finalizeDeletion,
        );
    return partition.isReady && partition.activeIdentity.isGuest;
  }

  /// A facade wired like `syncAuthProvider`, over mocked GoTrue.
  SyncAuthService authService({
    LocalDataIdentity? storageIdentity,
    FunctionsClient? deletionClient,
    SupabaseClient? supabase,
    DepartedAccountErasureLedger? ledger,
    SyncTimeouts timeouts = const SyncTimeouts(),
  }) {
    final persistence = container.read(
      localDataAccountErasureIntentPersistenceProvider,
    );
    final service = SyncAuthService(
      supabaseClient: supabase ?? client,
      timeouts: timeouts,
      secureStorage: SecureStorageService(
        localDataIdentity: storageIdentity ?? account,
      ),
      useDesktopGoogleSignIn: true,
      activateLocalDataIdentityWithAuthority: activateIdentity,
      departedAccountErasure:
          ledger ?? container.read(departedAccountErasureLedgerProvider),
      accountDeletionCapabilityClient: deletionClient,
      accountErasureIntents: persistence,
      deleteLocalAccountAndActivateGuest: deleteLocalAccount,
    );
    addTearDown(service.dispose);
    return service;
  }

  Future<void> whenReadyOn(LocalDataIdentity identity) {
    final current = container.read(localDataPartitionControllerProvider);
    if (current.isReady && current.activeIdentity == identity) {
      return Future.value();
    }
    final ready = Completer<void>();
    final subscription = container.listen(
      localDataPartitionControllerProvider,
      (_, next) {
        if (next.isReady &&
            next.activeIdentity == identity &&
            !ready.isCompleted) {
          ready.complete();
        }
      },
    );
    addTearDown(subscription.close);
    return ready.future.timeout(const Duration(seconds: 30));
  }
}
