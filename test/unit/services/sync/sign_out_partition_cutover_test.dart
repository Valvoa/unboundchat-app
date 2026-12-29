// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/tasks/data/tasks_providers.dart';
import 'package:unboundchat/features/tasks/data/tasks_repository.dart';
import 'package:unboundchat/main.dart' as startup;
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/backup/backup_service.dart';
import 'package:unboundchat/services/local_data/riverpod_local_data_partition_hooks.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/sync/remote_blob_store.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../../../helpers/mock_services.dart';

// Signing out could spin forever, and a force close then left the account
// signed in. The cutover removes the app, and Riverpod pauses
// every provider whose consumers left. The Sync settings pending count follows
// Drift table updates; once it parks on an update while paused, Drift cannot
// deliver its close, and the database close never finished. These fixtures run
// the production startup follower, coordinator, controller, sign-out and
// database close against a real Drift database with that parked observer.

final class _QualifiedTaskRepository extends Mock
    implements TasksRepository, TaskReminderReconciler {
  @override
  Future<TaskReminderReconciliationReport> reconcileTaskReminders() async =>
      const TaskReminderReconciliationReport();
}

final class _MockBackupService extends Mock implements BackupService {}

final class _MockBrowser extends Mock implements AgentBrowserSessionService {}

final class _MockBlobStore extends Mock implements RemoteBlobStore {}

final class _ScriptedClient extends Mock implements SupabaseClient {
  _ScriptedClient(this.auth);

  @override
  final GoTrueClient auth;
}

/// The SDK as the follower and the sign-out see it: one user, one stream.
final class _ScriptedAuth extends Mock implements GoTrueClient {
  _ScriptedAuth(String userId) : _user = _makeUser(userId);

  final changes = StreamController<AuthState>.broadcast(sync: true);
  User? _user;
  int signOutCount = 0;

  static User _makeUser(String id) => User(
    id: id,
    appMetadata: const {},
    userMetadata: const {},
    aud: 'authenticated',
    createdAt: '',
  );

  Session? get _session => _user == null
      ? null
      : Session(accessToken: 'synthetic', tokenType: 'bearer', user: _user!);

  void emit(AuthChangeEvent event) => changes.add(AuthState(event, _session));

  void switchUser(String id) {
    _user = _makeUser(id);
    emit(AuthChangeEvent.signedIn);
  }

  @override
  User? get currentUser => _user;

  @override
  Session? get currentSession => _session;

  @override
  Stream<AuthState> get onAuthStateChange => changes.stream;

  @override
  Future<void> signOut({SignOutScope scope = SignOutScope.local}) async {
    signOutCount++;
    _user = null;
    emit(AuthChangeEvent.signedOut);
  }
}

final class _MemoryIdentityPersistence implements LocalDataIdentityPersistence {
  LocalDataIdentity value = const LocalDataIdentity.guest();

  @override
  Future<LocalDataIdentity> read() async => value;

  @override
  Future<void> write(LocalDataIdentity identity) async => value = identity;
}

final class _NoErasureIntent
    implements LocalDataAccountErasureIntentPersistence {
  @override
  Future<LocalDataAccountErasureIntent?> read({
    bool mayBeAbandoned = false,
  }) async => null;

  @override
  Future<LocalDataAccountErasureIntent> create(
    LocalDataIdentity identity, {
    bool requireAbsent = false,
    void Function()? requireCurrent,
  }) async {
    requireCurrent?.call();
    return LocalDataAccountErasureIntent(
      identity: identity,
      capability: 'synthetic-capability',
    );
  }

  @override
  Future<void> clear(LocalDataAccountErasureIntent intent) async {}
}

/// Production's database close with every other boundary step inert: that
/// close is the await the device never got past.
final class _DatabaseCutoverHooks implements LocalDataPartitionHooks {
  _DatabaseCutoverHooks(this._ref)
    : _production = RiverpodLocalDataPartitionHooks(_ref);

  final Ref _ref;
  final RiverpodLocalDataPartitionHooks _production;
  final events = <String>[];

  @override
  Future<void> cancelChatStreamingIfActive() async {}

  @override
  Future<void> cancelAgentRunsIfActive() async {}

  @override
  Future<void> quiesceBackupsIfActive() async {}

  @override
  Future<void> quiesceSyncIfActive() async {}

  @override
  Future<void> closeDatabaseIfActive() async {
    events.add('close-database');
    await _production.closeDatabaseIfActive();
    events.add('database-closed');
  }

  @override
  Future<void> eraseActiveAccountData(LocalDataIdentity identity) async =>
      events.add('erase-active');

  @override
  Future<void> eraseClosedAccountDatabase(LocalDataIdentity identity) async =>
      events.add('erase-closed');

  @override
  Future<void> invalidateAndRebuild(LocalDataIdentity targetIdentity) async {
    events.add('rebuild-${targetIdentity.kind.name}');
    _ref.invalidate(databaseProvider);
  }
}

final class _Fixture {
  _Fixture._(this.container, this.auth, this.identities, this.databases);

  final ProviderContainer container;
  final _ScriptedAuth auth;
  final _MemoryIdentityPersistence identities;
  final List<AppDatabase> databases;
  final syncSettingsOpen = ValueNotifier<bool>(false);
  late final _DatabaseCutoverHooks hooks =
      container.read(localDataPartitionHooksProvider) as _DatabaseCutoverHooks;

  static Future<_Fixture> start(WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final auth = _ScriptedAuth('account-a');
    final identities = _MemoryIdentityPersistence()
      ..value = LocalDataIdentity.authenticated('account-a');
    final databases = <AppDatabase>[];
    final backup = _MockBackupService();
    when(backup.recoverPendingRestore).thenAnswer((_) async {});
    when(backup.protectCommittedMediaRestore).thenAnswer((_) async {});
    final browser = _MockBrowser();
    when(browser.forgetAgentBrowserData).thenAnswer((_) async {});
    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWith((ref) {
          final database = AppDatabase.forTesting(
            NativeDatabase.memory(),
            localDataIdentity: ref.watch(localDataIdentityProvider),
          );
          databases.add(database);
          ref.onDispose(() => unawaited(database.close()));
          return database;
        }),
        tasksRepositoryProvider.overrideWithValue(_QualifiedTaskRepository()),
        backupServiceProvider.overrideWithValue(backup),
        agentBrowserSessionServiceProvider.overrideWithValue(browser),
        localDataIdentityPersistenceProvider.overrideWithValue(identities),
        localDataAccountErasureIntentPersistenceProvider.overrideWithValue(
          _NoErasureIntent(),
        ),
        localDataPartitionHooksProvider.overrideWith(
          (ref) => _DatabaseCutoverHooks(ref),
        ),
      ],
    );
    final fixture = _Fixture._(container, auth, identities, databases);
    final initialization = startup.initializeStartupLocalDataIdentity(
      container,
      hasPendingSetAside: (_) async => false,
      allowPersistedFallback: false,
      restoredClient: _ScriptedClient(auth),
    );
    await tester.pumpWidget(startup.startupLoadingSurface(container));
    final identity = await tester.runAsync(
      () => initialization.timeout(const Duration(seconds: 5)),
    );
    expect(identity, LocalDataIdentity.authenticated('account-a'));
    await tester.pumpWidget(fixture._app());
    return fixture;
  }

  /// The root decision app.dart makes: a partition that is not ready shows
  /// its boundary instead of the router, which unmounts every screen.
  Widget _app() => UncontrolledProviderScope(
    container: container,
    child: MaterialApp(
      home: Consumer(
        builder: (context, ref, _) {
          final partition = ref.watch(localDataPartitionControllerProvider);
          if (!partition.isReady) return const SizedBox(key: Key('boundary'));
          return ValueListenableBuilder<bool>(
            valueListenable: syncSettingsOpen,
            builder: (context, open, _) =>
                open ? const _PendingCountProbe() : const Text('home'),
          );
        },
      ),
    ),
  );

  /// Opens Sync settings (its pending count follows every local change) and
  /// leaves; a synced folder then lands while that observer is paused.
  Future<void> leaveSyncSettingsBeforeAChange(WidgetTester tester) async {
    syncSettingsOpen.value = true;
    await tester.pump();
    await tester.runAsync(
      () => container
          .read(pendingSyncCountProvider.future)
          .timeout(const Duration(seconds: 5)),
    );
    await tester.pump();
    expect(container.exists(syncLocalChangeProvider), isTrue);
    syncSettingsOpen.value = false;
    await tester.pump();
    await tester.pump();
    final database = container.read(databaseProvider);
    await tester.runAsync(
      () => database
          .into(database.folders)
          .insert(FoldersCompanion.insert(name: 'Representative folder')),
    );
    await tester.pump();
  }

  SyncAuthService signOutService() {
    final storage = MockSecureStorageService();
    // A mocked store is no account partition: this sign-out departs Guest
    // and erases no device keys.
    when(
      () => storage.localDataIdentity,
    ).thenReturn(const LocalDataIdentity.guest());
    when(() => storage.read(any())).thenAnswer((_) async => null);
    when(() => storage.write(any(), any())).thenAnswer((_) async {});
    when(() => storage.delete(any())).thenAnswer((_) async {});
    final coordinator = container.read(authDepartureCoordinatorProvider);
    return SyncAuthService(
      supabaseClient: _ScriptedClient(auth),
      secureStorage: storage,
      deviceSessionProbe: () async => true,
      deviceRegistration: () async {},
      blobStore: _MockBlobStore(),
      legacyBlobStore: _MockBlobStore(),
      useDesktopGoogleSignIn: true,
      prepareAuthDeparture: coordinator.prepare,
      prepareReversibleAuthDeparture: coordinator.prepareReversible,
      accountReplacementCoordinator: coordinator,
      activateLocalDataIdentityWithAuthority: (userId, {required isCurrent}) =>
          activateAuthLocalDataIdentity(
            container.read,
            userId,
            isCurrent: isCurrent,
          ),
    );
  }

  /// Joins [operation] in real time while frames keep the boundary current.
  Future<T> settle<T>(WidgetTester tester, Future<T> operation) async {
    await tester.pump();
    final result = await tester.runAsync(
      () => operation.timeout(const Duration(seconds: 5)),
    );
    await tester.pump();
    return result as T;
  }

  Future<void> dispose(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    container.dispose();
    await tester.runAsync(() async {
      for (final database in databases) {
        await database.close().timeout(const Duration(seconds: 2));
      }
      await auth.changes.close();
    });
  }
}

final class _PendingCountProbe extends ConsumerWidget {
  const _PendingCountProbe();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final pending = ref.watch(pendingSyncCountProvider).value;
    return Text('pending ${pending ?? '-'}');
  }
}

// A hang must fail as a hang, not as a ten-minute runner stall.
const _bounded = Timeout(Duration(seconds: 90));

void main() {
  late List<String> logs;

  setUp(() {
    logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);

  testWidgets(
    'sign-out after Sync settings parked its observer ends at Guest',
    (tester) async {
      final fixture = await _Fixture.start(tester);
      final service = fixture.signOutService();
      addTearDown(service.dispose);
      await fixture.leaveSyncSettingsBeforeAChange(tester);
      final accountDatabase = fixture.databases.single;

      await fixture.settle(tester, service.signOut());

      final partition = fixture.container.read(
        localDataPartitionControllerProvider,
      );
      expect(partition.isReady, isTrue);
      expect(partition.activeIdentity, const LocalDataIdentity.guest());
      expect(fixture.identities.value, const LocalDataIdentity.guest());
      expect(fixture.auth.currentUser, isNull);
      expect(fixture.auth.signOutCount, 1);
      expect(service.isAuthenticated, isFalse);
      expect(fixture.hooks.events, [
        'close-database',
        'database-closed',
        'rebuild-guest',
      ]);
      final guestDatabase = fixture.container.read(databaseProvider);
      expect(guestDatabase.localDataIdentity, const LocalDataIdentity.guest());
      expect(identical(guestDatabase, accountDatabase), isFalse);
      expect(find.text('home'), findsOneWidget);
      expect(
        logs,
        contains(
          allOf(
            contains('event=storage.local_data_partition.ok'),
            contains('identityKind=guest'),
          ),
        ),
      );
      expect(
        logs,
        isNot(contains(contains('event=storage.database_close.degraded'))),
      );
      await fixture.dispose(tester);
    },
    timeout: _bounded,
  );

  testWidgets(
    'sign-out during a token refresh and a live reader ends at Guest',
    (tester) async {
      final fixture = await _Fixture.start(tester);
      final service = fixture.signOutService();
      addTearDown(service.dispose);
      await fixture.leaveSyncSettingsBeforeAChange(tester);
      // A background reader that is still live must keep receiving done.
      final database = fixture.container.read(databaseProvider);
      var readerDone = false;
      final reader = database
          .select(database.folders)
          .watch()
          .listen((_) {}, onDone: () => readerDone = true);
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      final browser = fixture.container.read(
        agentBrowserSessionServiceProvider,
      );
      // A background token refresh lands in the middle of the cutover.
      when(browser.forgetAgentBrowserData).thenAnswer((_) async {
        fixture.auth.emit(AuthChangeEvent.tokenRefreshed);
      });

      await fixture.settle(tester, service.signOut());

      final partition = fixture.container.read(
        localDataPartitionControllerProvider,
      );
      expect(partition.isReady, isTrue);
      expect(partition.activeIdentity, const LocalDataIdentity.guest());
      expect(fixture.auth.currentUser, isNull);
      expect(fixture.auth.signOutCount, 1);
      // The refresh named the departing account: no second cutover.
      expect(
        fixture.hooks.events.where((event) => event.startsWith('rebuild')),
        ['rebuild-guest'],
      );
      expect(readerDone, isTrue);
      await tester.runAsync(reader.cancel);
      await fixture.dispose(tester);
    },
    timeout: _bounded,
  );

  testWidgets(
    'account switch A to B with a parked observer ends ready on B',
    (tester) async {
      final fixture = await _Fixture.start(tester);
      await fixture.leaveSyncSettingsBeforeAChange(tester);
      final coordinator = fixture.container.read(
        authDepartureCoordinatorProvider,
      );
      final lease = coordinator.tryBeginAccountReplacement()!;
      // The SDK reports B before the sign-in verified it; the follower defers.
      fixture.auth.switchUser('account-b');
      await tester.pump();
      expect(fixture.hooks.events, isEmpty);

      final ready = await fixture.settle(
        tester,
        activateAuthLocalDataIdentity(
          fixture.container.read,
          'account-b',
          isCurrent: () => lease.isActive,
        ),
      );
      lease.release();
      await tester.pump();

      final partition = fixture.container.read(
        localDataPartitionControllerProvider,
      );
      final b = LocalDataIdentity.authenticated('account-b');
      expect(ready, isTrue);
      expect(partition.isReady, isTrue);
      expect(partition.activeIdentity, b);
      expect(fixture.identities.value, b);
      // The release reconcile names B, which is already ready: one cutover.
      expect(fixture.hooks.events, [
        'close-database',
        'database-closed',
        'rebuild-authenticated',
      ]);
      expect(logs, contains(contains('phase=identity_change_reconciled')));
      await fixture.dispose(tester);
    },
    timeout: _bounded,
  );

  testWidgets(
    'account deletion with a parked observer cuts over to Guest',
    (tester) async {
      final fixture = await _Fixture.start(tester);
      await fixture.leaveSyncSettingsBeforeAChange(tester);
      final a = LocalDataIdentity.authenticated('account-a');

      final partition = await fixture.settle(
        tester,
        fixture.container
            .read(localDataPartitionControllerProvider.notifier)
            .deleteActiveAccountAndSwitchToGuest(
              expectedIdentity: a,
              deleteRemoteAccount: () async {},
              clearAuthStorage: () async {},
              finalizeDeletion: () => fixture.auth.signOut(),
            ),
      );

      expect(partition.isReady, isTrue);
      expect(partition.activeIdentity, const LocalDataIdentity.guest());
      expect(fixture.identities.value, const LocalDataIdentity.guest());
      expect(fixture.auth.currentUser, isNull);
      expect(fixture.hooks.events, [
        'erase-active',
        'close-database',
        'database-closed',
        'erase-closed',
        'rebuild-guest',
      ]);
      await fixture.dispose(tester);
    },
    timeout: _bounded,
  );
}
