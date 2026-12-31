// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/main.dart' as startup;
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/app.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/core/database/database_encryption.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/local_data/startup_recovery_controller.dart';
import 'package:unboundchat/features/folders/presentation/providers/folder_provider.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/settings/data/providers/settings_backup_controller.dart';
import 'package:unboundchat/services/backup/backup_scheduler.dart';
import 'package:unboundchat/services/backup/backup_service.dart';
import 'package:unboundchat/services/local_data/riverpod_local_data_partition_hooks.dart';
import 'package:unboundchat/services/local_data/startup_wait_controller.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/subscription/subscription_sync_service.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/voice/audio_recorder_providers.dart';
import 'package:unboundchat/features/tasks/data/tasks_providers.dart';
import 'package:unboundchat/features/tasks/data/tasks_repository.dart';

import '../../../helpers/local_data_boundary_router_harness.dart';
import '../../../helpers/mock_secure_storage_service.dart';
import '../../../helpers/recording_browser_profile_engine.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_profile_gate.dart';

// These auth/erasure fixtures own their synthetic consumer graph. Native task
// effects have separate real-DB/plugin-inventory startup fixtures below.
final class _QualifiedTaskRepository extends Mock
    implements TasksRepository, TaskReminderReconciler {
  @override
  Future<TaskReminderReconciliationReport> reconcileTaskReminders() async =>
      const TaskReminderReconciliationReport();
}

final class _MockStartupClient extends Mock implements SupabaseClient {}

final class _MockStartupAuth extends Mock implements GoTrueClient {}

final class _MockAppDatabase extends Mock implements AppDatabase {}

final class _MockSubscriptionSyncService extends Mock
    implements SubscriptionSyncService {}

final class _MockBackupService extends Mock implements BackupService {}

final class _MockBackupScheduler extends Mock implements BackupScheduler {}

final class _ResettableModelsNotifier extends ModelsNotifier {
  _ResettableModelsNotifier(this.readInitialState);

  final ModelsState Function() readInitialState;

  @override
  ModelsState build() {
    super.build();
    return readInitialState();
  }
}

final class _MemoryIdentityPersistence implements LocalDataIdentityPersistence {
  LocalDataIdentity value = const LocalDataIdentity.guest();

  @override
  Future<LocalDataIdentity> read() async => value;

  @override
  Future<void> write(LocalDataIdentity identity) async {
    value = identity;
  }
}

final class _MemoryErasureIntent
    implements LocalDataAccountErasureIntentPersistence {
  _MemoryErasureIntent(this.value, this.events);

  LocalDataAccountErasureIntent? value;
  final List<String> events;
  Object? readError;

  /// The next this-many reads fail once each, then reads succeed again.
  int failNextReads = 0;

  @override
  Future<LocalDataAccountErasureIntent?> read({
    bool mayBeAbandoned = false,
  }) async {
    if (readError case final error?) throw error;
    if (failNextReads > 0) {
      failNextReads--;
      throw StateError('synthetic intent read failure');
    }
    return value;
  }

  @override
  Future<LocalDataAccountErasureIntent> create(
    LocalDataIdentity identity, {
    bool requireAbsent = false,
    void Function()? requireCurrent,
  }) async {
    requireCurrent?.call();
    if (requireAbsent && value != null) {
      throw StateError('Intent already exists');
    }
    return value ??= LocalDataAccountErasureIntent(
      identity: identity,
      capability: 'test-capability',
    );
  }

  @override
  Future<void> clear(LocalDataAccountErasureIntent intent) async {
    // Like production: an absent intent is a no-op, a different one refuses.
    if (value == null) return;
    if (value != intent) throw StateError('wrong identity');
    events.add('clear-intent');
    value = null;
  }
}

final class _FakePartitionHooks implements LocalDataPartitionHooks {
  _FakePartitionHooks(
    this.events, {
    this.failClosedDatabaseErase = false,
    this.onQuiesceSync,
    this.eraseFiles,
  });

  final List<String> events;
  final bool failClosedDatabaseErase;
  final Future<void> Function()? eraseFiles;

  /// Runs after the cold path's first intent read and before any send.
  final void Function()? onQuiesceSync;

  @override
  Future<void> cancelAgentRunsIfActive() async => events.add('cancel-agent');

  @override
  Future<void> cancelChatStreamingIfActive() async => events.add('cancel-chat');

  @override
  Future<void> closeDatabaseIfActive() async => events.add('close-database');

  @override
  Future<void> eraseActiveAccountData(LocalDataIdentity identity) async =>
      events.add('erase-active');

  @override
  Future<void> eraseClosedAccountDatabase(LocalDataIdentity identity) async {
    events.add('erase-closed');
    await eraseFiles?.call();
    if (failClosedDatabaseErase) throw const FileSystemException('forced');
  }

  @override
  Future<void> invalidateAndRebuild(LocalDataIdentity targetIdentity) async =>
      events.add('rebuild-guest');

  @override
  Future<void> quiesceBackupsIfActive() async => events.add('quiesce-backups');

  @override
  Future<void> quiesceSyncIfActive() async {
    events.add('quiesce-sync');
    onQuiesceSync?.call();
  }
}

ProviderContainer _buildContainer({
  required _MemoryErasureIntent intent,
  required LocalDataPartitionHooks hooks,
  BackupService? backup,
}) {
  return ProviderContainer(
    overrides: [
      agentBrowserSessionEngineProvider.overrideWithValue(
        RecordingBrowserProfileEngine(),
      ),
      databaseProvider.overrideWith((ref) {
        final db = AppDatabase.forTesting(
          NativeDatabase.memory(),
          localDataIdentity: ref.watch(localDataIdentityProvider),
        );
        ref.onDispose(() => unawaited(db.close()));
        return db;
      }),
      tasksRepositoryProvider.overrideWithValue(_QualifiedTaskRepository()),
      if (backup != null) backupServiceProvider.overrideWithValue(backup),
      localDataIdentityPersistenceProvider.overrideWithValue(
        _MemoryIdentityPersistence(),
      ),
      localDataAccountErasureIntentPersistenceProvider.overrideWithValue(
        intent,
      ),
      localDataPartitionHooksProvider.overrideWithValue(hooks),
    ],
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test(
    'no intent leaves admission to the restored account selection',
    () async {
      final events = <String>[];
      final process = _buildContainer(
        intent: _MemoryErasureIntent(null, events),
        hooks: _FakePartitionHooks(events),
      );
      final owner = createStartupAccountRecovery(process);
      await owner.retry();
      expect(owner.isReady, isTrue);
      final account = LocalDataIdentity.authenticated('restored');
      await process
          .read(localDataIdentityProvider.notifier)
          .initializeFromRestoredSession(account.userId);
      expect(
        process.read(localDataPartitionControllerProvider).activeIdentity,
        account,
      );
      final lease = process
          .read(localDataWorkAdmissionBarrierProvider)
          .acquire(account);
      lease.release();
      expect(events, isEmpty);
      owner.dispose();
      process.dispose();
    },
  );

  for (final mode in ['missing', 'corrupt', 'offline', 'unknown', 'hung']) {
    testWidgets('startup owner fences $mode without erasure or Guest', (
      tester,
    ) async {
      final events = <String>[];
      final identity = LocalDataIdentity.authenticated('blocked');
      final saved = LocalDataAccountErasureIntent(
        identity: identity,
        capability: 'test',
      );
      final intent = _MemoryErasureIntent(saved, events);
      if (mode == 'corrupt') intent.readError = const FormatException();
      final process = _buildContainer(
        intent: intent,
        hooks: _FakePartitionHooks(events),
      );
      final remote = Completer<void>();
      var calls = 0;
      final owner = createStartupAccountRecovery(
        process,
        deleteRemoteAccount: mode == 'missing'
            ? null
            : (_, {required bool retryHermesCleanup}) async {
                calls++;
                if (mode == 'offline') throw const SocketException('offline');
                if (mode == 'unknown') throw StateError('unknown');
                await remote.future;
              },
      );
      unawaited(owner.retry());
      await tester.pump();
      await tester.pump(const Duration(seconds: 21));
      expect(
        owner.state.status,
        mode == 'offline'
            ? StartupRecoveryStatus.offline
            : StartupRecoveryStatus.unresolved,
      );
      expect(intent.value, saved);
      expect(events, isNot(contains('erase-active')));
      expect(events, isNot(contains('rebuild-guest')));
      expect(
        process.read(localDataPartitionAccessProvider),
        isNot(LocalDataPartitionAccess.ready),
      );
      expect(
        () => process
            .read(localDataWorkAdmissionBarrierProvider)
            .acquire(identity),
        throwsA(isA<LocalDataWorkAdmissionException>()),
      );
      if (mode == 'hung') {
        unawaited(owner.retry());
        await tester.pump();
        expect(calls, 1);
      }
      owner.dispose();
      // A late server success after disposal cannot start local erasure.
      remote.complete();
      await tester.pump();
      expect(events, isNot(contains('erase-active')));
      expect(intent.value, saved);
      process.dispose();
    });
  }

  test('an unreadable intent shows the restart notice at once; a later read '
      'of no intent becomes ready', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final events = <String>[];
    final intent = _MemoryErasureIntent(null, events)
      ..readError = PlatformException(code: 'synthetic-read-failure');
    final process = _buildContainer(
      intent: intent,
      hooks: _FakePartitionHooks(events),
    );
    addTearDown(process.dispose);
    final owner = createStartupAccountRecovery(process);
    addTearDown(owner.dispose);

    await owner.retry();
    expect(owner.isReady, isFalse);
    expect(owner.state.status, StartupRecoveryStatus.unresolved);
    expect(owner.state.retryUnavailable, isTrue);
    expect(
      process.read(localDataPartitionAccessProvider),
      isNot(LocalDataPartitionAccess.ready),
    );
    expect(events, isEmpty);
    expect(
      logs,
      contains(
        allOf(
          contains('event=storage.account_deletion_cutover.failed'),
          contains('stage=intent_read'),
          contains('errorCode=local_account_deletion_persistence_unavailable'),
        ),
      ),
    );

    intent.readError = null;
    await owner.retry();
    expect(owner.isReady, isTrue);
    expect(owner.state.retryUnavailable, isFalse);
    expect(events, isEmpty);
  });

  test(
    'an invalid stored intent stays blocked without the restart notice',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final events = <String>[];
      final intent = _MemoryErasureIntent(null, events)
        ..readError = StateError('Local account erasure intent is invalid');
      final process = _buildContainer(
        intent: intent,
        hooks: _FakePartitionHooks(events),
      );
      addTearDown(process.dispose);
      final owner = createStartupAccountRecovery(process);
      addTearDown(owner.dispose);

      await owner.retry();
      expect(owner.isReady, isFalse);
      expect(owner.state.status, StartupRecoveryStatus.unresolved);
      expect(owner.state.retryUnavailable, isFalse);
      expect(
        process.read(localDataPartitionAccessProvider),
        isNot(LocalDataPartitionAccess.ready),
      );
      expect(events, isEmpty);
      expect(
        logs,
        contains(
          allOf(
            contains('event=storage.account_deletion_cutover.failed'),
            contains('errorType=StateError'),
            isNot(contains('stage=intent_read')),
          ),
        ),
      );
      expect(logs.join('\n'), isNot(contains('intent is invalid')));
    },
  );

  testWidgets(
    'owner alone schedules pending retries and retains cleanup order',
    (tester) async {
      final events = <String>[];
      final identity = LocalDataIdentity.authenticated('pending-owner');
      final intent = _MemoryErasureIntent(
        LocalDataAccountErasureIntent(identity: identity, capability: 'test'),
        events,
      );
      final process = _buildContainer(
        intent: intent,
        hooks: _FakePartitionHooks(events),
      );
      var calls = 0;
      final owner = createStartupAccountRecovery(
        process,
        deleteRemoteAccount: (_, {required bool retryHermesCleanup}) async {
          calls++;
          if (calls < 3) {
            throw const RemoteAccountDeletionPending(
              retryDelay: Duration(days: 1),
            );
          }
        },
      );
      unawaited(owner.retry());
      await tester.pump();
      expect(owner.state.status, StartupRecoveryStatus.retrying);
      expect(calls, 1);
      expect(owner.hasScheduledRetry, isTrue);
      await tester.pump(const Duration(days: 1));
      expect(calls, 2);
      expect(intent.value, isNotNull);
      expect(events, isNot(contains('erase-active')));
      await tester.pump(const Duration(days: 1));
      expect(calls, 3);
      expect(owner.isReady, isTrue);
      expect(intent.value, isNull);
      expect(events.where((event) => event == 'cancel-chat'), hasLength(1));
      expect(events.where((event) => event == 'erase-active'), hasLength(1));
      expect(
        events,
        containsAllInOrder([
          'erase-active',
          'close-database',
          'erase-closed',
          'clear-intent',
          'rebuild-guest',
        ]),
      );
      owner.dispose();
      process.dispose();
    },
  );

  testWidgets(
    'restart during quiescence remains in progress without startup failure',
    (tester) async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final events = <String>[];
      final identity = LocalDataIdentity.authenticated('restored-anonymous');
      final saved = LocalDataAccountErasureIntent(
        identity: identity,
        capability: 'same-capability',
      );
      final intent = _MemoryErasureIntent(saved, events);
      var calls = 0;
      final requests = <LocalDataAccountErasureIntent>[];
      Future<void> remote(
        LocalDataAccountErasureIntent value, {
        required bool retryHermesCleanup,
      }) async {
        requests.add(value);
        calls++;
        if (calls < 3) {
          throw const RemoteAccountDeletionPending(
            retryDelay: Duration(minutes: 18),
          );
        }
      }

      final first = _buildContainer(
        intent: intent,
        hooks: _FakePartitionHooks(events),
      );
      final firstOwner = createStartupAccountRecovery(
        first,
        deleteRemoteAccount: remote,
      );
      unawaited(firstOwner.retry());
      await tester.pump();
      firstOwner.dispose();
      first.dispose();
      final restarted = _buildContainer(
        intent: intent,
        hooks: _FakePartitionHooks(events),
      );
      addTearDown(restarted.dispose);
      final owner = createStartupAccountRecovery(
        restarted,
        deleteRemoteAccount: remote,
      );
      addTearDown(owner.dispose);
      unawaited(owner.retry());
      await tester.pump();
      expect(owner.state.status, StartupRecoveryStatus.retrying);
      final partition = restarted.read(localDataPartitionControllerProvider);
      expect(partition.status, LocalDataPartitionStatus.switching);
      expect(partition.errorCode, 'remote_account_deletion_pending');
      expect(owner.hasScheduledRetry, isTrue);
      expect(intent.value, saved);
      expect(events, isNot(contains('erase-active')));
      expect(
        logs.join('\n'),
        isNot(contains('event=storage.account_deletion_cutover.failed')),
      );
      expect(
        logs,
        contains(
          allOf(
            contains('event=storage.account_deletion_cutover.progress'),
            contains('errorCode=remote_account_deletion_pending'),
          ),
        ),
      );
      await tester.pump(const Duration(minutes: 18));
      expect(await owner.whenReady, isTrue);
      expect(owner.isReady, isTrue);
      expect(intent.value, isNull);
      expect(calls, 3);
      expect(requests, [saved, saved, saved]);
      expect(events.where((event) => event == 'erase-active'), hasLength(1));
    },
  );

  testWidgets('owner sends exhausted retry intent once then polls without it', (
    tester,
  ) async {
    final events = <String>[];
    final intent = _MemoryErasureIntent(
      LocalDataAccountErasureIntent(
        identity: LocalDataIdentity.authenticated('exhausted-owner'),
        capability: 'test',
      ),
      events,
    );
    final process = _buildContainer(
      intent: intent,
      hooks: _FakePartitionHooks(events),
    );
    final requests = <bool>[];
    final owner = createStartupAccountRecovery(
      process,
      deleteRemoteAccount: (_, {required bool retryHermesCleanup}) async {
        requests.add(retryHermesCleanup);
        if (requests.length == 1) {
          throw const RemoteAccountDeletionPending(
            retryable: false,
            pausedReason:
                RemoteAccountDeletionPausedReason.automaticRetriesExhausted,
          );
        }
        if (requests.length == 2) {
          throw const RemoteAccountDeletionPending();
        }
      },
    );
    unawaited(owner.retry());
    await tester.pump();
    expect(
      owner.state.pausedReason,
      StartupRecoveryPausedReason.automaticRetriesExhausted,
    );
    expect(owner.hasScheduledRetry, isFalse);
    unawaited(owner.retry());
    await tester.pump();
    expect(requests, [false, true]);
    await tester.pump(RemoteAccountDeletionPending.defaultRetryDelay);
    expect(requests, [false, true, false]);
    expect(owner.isReady, isTrue);
    owner.dispose();
    process.dispose();
  });

  for (final mode in ['deleted', 'not-deleted', 'A-B-A', 'sign-out']) {
    testWidgets('auth switch drops late deletion: $mode', (tester) async {
      final events = <String>[];
      final intent = _MemoryErasureIntent(
        LocalDataAccountErasureIntent(
          identity: LocalDataIdentity.authenticated('A'),
          capability: 'test',
        ),
        events,
      );
      final backup = _MockBackupService();
      var backupStarts = 0;
      when(() => backup.recoverPendingRestore()).thenAnswer((_) async {
        backupStarts++;
      });
      final process = _buildContainer(
        intent: intent,
        hooks: _FakePartitionHooks(events),
        backup: backup,
      );
      final auth = _MockStartupAuth();
      final client = _MockStartupClient();
      final changes = StreamController<AuthState>.broadcast(sync: true);
      User makeUser(String id) => User(
        id: id,
        appMetadata: const {},
        userMetadata: const {},
        aud: 'authenticated',
        createdAt: '',
      );
      User? user = makeUser('A');
      void changeUser(String? id) {
        user = id == null ? null : makeUser(id);
        changes.add(
          AuthState(
            id == null ? AuthChangeEvent.signedOut : AuthChangeEvent.signedIn,
            user == null
                ? null
                : Session(
                    accessToken: 'test',
                    tokenType: 'bearer',
                    user: user!,
                  ),
          ),
        );
      }

      when(() => client.auth).thenReturn(auth);
      when(() => auth.currentUser).thenAnswer((_) => user);
      when(() => auth.onAuthStateChange).thenAnswer((_) => changes.stream);
      when(() => auth.signOut(scope: SignOutScope.local)).thenAnswer((_) async {
        events.add('sign-out');
        changeUser(null);
      });
      final replies = <Completer<void>>[];
      var consumers = 0;
      LocalDataIdentity? completedIdentity;
      final initialization = startup
          .initializeStartupLocalDataIdentity(
            process,
            // This fixture owns an in-memory DB, with no disk recovery plan.
            hasPendingSetAside: (_) async => false,
            allowPersistedFallback: false,
            restoredClient: client,
            deleteRemoteAccount: (_, {required bool retryHermesCleanup}) {
              final reply = Completer<void>();
              replies.add(reply);
              return reply.future;
            },
          )
          .then((identity) {
            consumers++;
            completedIdentity = identity;
          });
      unawaited(initialization);
      await tester.pumpWidget(startup.startupLoadingSurface(process));
      expect(replies, hasLength(1));
      changeUser(mode == 'sign-out' ? null : 'B');
      await tester.pump();
      if (mode == 'A-B-A') {
        changeUser('A');
        await tester.pump();
      }
      // A deadline cannot release A's live cutover or start overlapping work.
      await tester.pump(const Duration(seconds: 30));
      expect(replies, hasLength(1));
      expect(consumers, 0);
      expect(backupStarts, 0);
      if (mode == 'not-deleted') {
        replies.first.completeError(
          const RemoteAccountDeletionPending(retryDelay: Duration(days: 1)),
        );
      } else {
        replies.first.complete();
      }
      await tester.pump();
      expect(replies, hasLength(2));
      expect(
        user?.id,
        mode == 'sign-out'
            ? null
            : mode == 'A-B-A'
            ? 'A'
            : 'B',
      );
      expect(events, isNot(contains('sign-out')));
      expect(events, isNot(contains('erase-active')));
      expect(consumers, 0);
      expect(backupStarts, 0);
      expect(intent.value, isNotNull);
      expect(
        () => process
            .read(localDataWorkAdmissionBarrierProvider)
            .acquire(LocalDataIdentity.authenticated('A')),
        throwsA(isA<Exception>()),
      );
      expect(find.byType(LocalDataBoundary), findsOneWidget);
      expect(find.byType(ChatApp), findsNothing);

      // Only the newest gate's own reply may complete the durable cutover.
      replies.last.complete();
      await tester.pump();
      await tester.runAsync(
        () => initialization.timeout(const Duration(seconds: 5)),
      );
      final identity = completedIdentity!;
      final expectedUser = mode == 'deleted' || mode == 'not-deleted'
          ? 'B'
          : null;
      expect(user?.id, expectedUser);
      expect(identity.userId, expectedUser);
      expect(
        process.read(localDataPartitionControllerProvider).activeIdentity,
        identity,
      );
      expect(consumers, 1);
      expect(backupStarts, 1);
      expect(events.where((event) => event == 'erase-active'), hasLength(1));
      expect(
        events.where((event) => event == 'sign-out'),
        hasLength(mode == 'A-B-A' ? 1 : 0),
      );
      expect(intent.value, isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      process.dispose();
      final closed = changes.close();
      await tester.pump();
      await closed;
    });
  }

  testWidgets('failed local sign-out keeps the same cutover retryable', (
    tester,
  ) async {
    final events = <String>[];
    final intent = _MemoryErasureIntent(
      LocalDataAccountErasureIntent(
        identity: LocalDataIdentity.authenticated('A'),
        capability: 'test',
      ),
      events,
    );
    final backup = _MockBackupService();
    when(() => backup.recoverPendingRestore()).thenAnswer((_) async {});
    final process = _buildContainer(
      intent: intent,
      hooks: _FakePartitionHooks(events),
      backup: backup,
    );
    final auth = _MockStartupAuth();
    final client = _MockStartupClient();
    final changes = StreamController<AuthState>.broadcast(sync: true);
    User? user = const User(
      id: 'A',
      appMetadata: {},
      userMetadata: {},
      aud: 'authenticated',
      createdAt: '',
    );
    when(() => client.auth).thenReturn(auth);
    when(() => auth.currentUser).thenAnswer((_) => user);
    when(() => auth.onAuthStateChange).thenAnswer((_) => changes.stream);
    var signOuts = 0;
    when(() => auth.signOut(scope: SignOutScope.local)).thenAnswer((_) async {
      signOuts++;
      if (signOuts == 1) throw StateError('local auth storage unavailable');
      user = null;
      changes.add(const AuthState(AuthChangeEvent.signedOut, null));
    });
    late StartupRecoveryController owner;
    var consumers = 0;
    var remoteCalls = 0;
    final initialization = startup
        .initializeStartupLocalDataIdentity(
          process,
          // This fixture owns an in-memory DB, with no disk recovery plan.
          hasPendingSetAside: (_) async => false,
          allowPersistedFallback: false,
          restoredClient: client,
          onRecoveryCreated: (value) => owner = value,
          deleteRemoteAccount: (_, {required bool retryHermesCleanup}) async {
            remoteCalls++;
          },
        )
        .then((_) => consumers++);
    unawaited(initialization);
    await tester.pump();
    final failedState = owner.state.status;
    final retainedIntent = intent.value;
    final blockedConsumers = consumers;
    unawaited(owner.retry());
    await tester.pump();
    await tester.runAsync(
      () => initialization.timeout(const Duration(seconds: 5)),
    );
    final completedAfterRetry = consumers;
    final remoteCallsAfterRetry = remoteCalls;
    final erasuresAfterRetry = events.where((e) => e == 'erase-active').length;
    // Tear down even on the red implementation, through the real auth stream.
    if (consumers == 0) {
      user = const User(
        id: 'B',
        appMetadata: {},
        userMetadata: {},
        aud: 'authenticated',
        createdAt: '',
      );
      changes.add(
        AuthState(
          AuthChangeEvent.signedIn,
          Session(accessToken: 'test', tokenType: 'bearer', user: user!),
        ),
      );
      await tester.pump();
    }
    process.dispose();
    final closed = changes.close();
    await tester.pump();
    await closed;
    expect(failedState, StartupRecoveryStatus.unresolved);
    expect(retainedIntent, isNotNull);
    expect(blockedConsumers, 0);
    expect(completedAfterRetry, 1);
    expect(remoteCallsAfterRetry, 1);
    expect(erasuresAfterRetry, 1);
    expect(signOuts, 2);
  });

  // The server refuses A's pending intent without A's own verified session.
  // A restored account B must start; only A stays blocked on it.
  for (final restored in ['B', 'A']) {
    testWidgets(
      'refused intent of account A with $restored restored '
      '${restored == 'B' ? 'defers the deletion and starts B' : 'stays blocked'}',
      (tester) async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final events = <String>[];
        final saved = LocalDataAccountErasureIntent(
          identity: LocalDataIdentity.authenticated('A'),
          capability: 'test',
        );
        final intent = _MemoryErasureIntent(saved, events);
        final backup = _MockBackupService();
        when(() => backup.recoverPendingRestore()).thenAnswer((_) async {});
        final changes = StreamController<AuthState>.broadcast(sync: true);
        addTearDown(changes.close);
        var signOuts = 0;
        SupabaseClient clientFor(String id) {
          final auth = _MockStartupAuth();
          final client = _MockStartupClient();
          User? user = User(
            id: id,
            appMetadata: const {},
            userMetadata: const {},
            aud: 'authenticated',
            createdAt: '',
          );
          when(() => client.auth).thenReturn(auth);
          when(() => auth.currentUser).thenAnswer((_) => user);
          when(() => auth.onAuthStateChange).thenAnswer((_) => changes.stream);
          when(() => auth.signOut(scope: SignOutScope.local)).thenAnswer((
            _,
          ) async {
            signOuts++;
            user = null;
            changes.add(const AuthState(AuthChangeEvent.signedOut, null));
          });
          return client;
        }

        final process = _buildContainer(
          intent: intent,
          hooks: _FakePartitionHooks(events),
          backup: backup,
        );
        addTearDown(process.dispose);
        var remoteCalls = 0;
        late StartupRecoveryController owner;
        LocalDataIdentity? started;
        Object? failure;
        final initialization = startup
            .initializeStartupLocalDataIdentity(
              process,
              // This fixture owns an in-memory DB, with no disk recovery plan.
              hasPendingSetAside: (_) async => false,
              allowPersistedFallback: false,
              restoredClient: clientFor(restored),
              onRecoveryCreated: (value) => owner = value,
              deleteRemoteAccount:
                  (_, {required bool retryHermesCleanup}) async {
                    remoteCalls++;
                    throw const AccountDeletionException(
                      AppErrorCode.remoteAccountDeletionAuthorizationRequired,
                    );
                  },
            )
            .then<void>(
              (identity) => started = identity,
              onError: (Object error) => failure = error,
            );
        unawaited(initialization);
        await tester.pump();
        final deferred = logs.where(
          (line) =>
              line.contains(
                'event=storage.account_deletion_cutover.progress',
              ) &&
              line.contains('stage=remote_delete_deferred'),
        );
        if (restored == 'A') {
          // Control: A's own refused intent keeps today's blocked, retryable
          // startup. Nothing is deferred, erased or signed out.
          final partition = process.read(localDataPartitionControllerProvider);
          expect(started, isNull);
          expect(owner.state.status, StartupRecoveryStatus.unresolved);
          expect(partition.status, LocalDataPartitionStatus.error);
          expect(partition.activeIdentity, saved.identity);
          expect(
            partition.errorCode,
            AppErrorCode.remoteAccountDeletionAuthorizationRequired,
          );
          expect(deferred, isEmpty);
          expect(intent.value, saved);
          expect(signOuts, 0);
          expect(remoteCalls, 1);
          // Retire the blocked startup so its lifecycle listener is released.
          changes.addError(StateError('fixture teardown'));
          await tester.pump();
          expect(failure, isA<StateError>());
          return;
        }
        await tester.runAsync(
          () => initialization.timeout(const Duration(seconds: 5)),
        );
        final identityB = LocalDataIdentity.authenticated('B');
        expect(started, identityB);
        final partition = process.read(localDataPartitionControllerProvider);
        expect(partition.isReady, isTrue);
        expect(partition.activeIdentity, identityB);
        expect(intent.value, saved);
        expect(signOuts, 0);
        expect(remoteCalls, 1);
        expect(events, isNot(contains('erase-active')));
        expect(events, isNot(contains('erase-closed')));
        expect(deferred, hasLength(1));
        expect(
          deferred.single,
          allOf(
            contains('reason=deletion_deferred_other_account'),
            contains(
              'errorCode=remote_account_deletion_authorization_required',
            ),
            isNot(contains('userId')),
          ),
        );

        // The next startup restores A: the kept intent completes its deletion.
        final restarted = _buildContainer(
          intent: intent,
          hooks: _FakePartitionHooks(events),
          backup: backup,
        );
        addTearDown(restarted.dispose);
        final sent = <LocalDataAccountErasureIntent>[];
        final resumed = startup.initializeStartupLocalDataIdentity(
          restarted,
          hasPendingSetAside: (_) async => false,
          allowPersistedFallback: false,
          restoredClient: clientFor('A'),
          deleteRemoteAccount:
              (value, {required bool retryHermesCleanup}) async {
                sent.add(value);
              },
        );
        await tester.pump();
        await tester.runAsync(
          () => resumed.timeout(const Duration(seconds: 5)),
        );
        expect(sent, [saved]);
        expect(intent.value, isNull);
        expect(events.where((event) => event == 'erase-active'), hasLength(1));
        expect(signOuts, 1);
      },
    );
  }

  for (final mode in ['pending', 'paused', 'hung', 'no-intent']) {
    testWidgets('production startup gate holds consumers: $mode', (
      tester,
    ) async {
      final events = <String>[];
      final intent = _MemoryErasureIntent(
        mode == 'no-intent'
            ? null
            : LocalDataAccountErasureIntent(
                identity: LocalDataIdentity.authenticated('startup-gate'),
                capability: 'test',
              ),
        events,
      );
      final backup = _MockBackupService();
      var backupStarts = 0;
      when(() => backup.recoverPendingRestore()).thenAnswer((_) async {
        backupStarts++;
      });
      final process = _buildContainer(
        intent: intent,
        hooks: _FakePartitionHooks(events),
        backup: backup,
      );
      final remote = Completer<void>();
      var calls = 0;
      var permitDeletion = false;
      final owner = createStartupAccountRecovery(
        process,
        clock: tester.binding.clock.now,
        deleteRemoteAccount: (_, {required bool retryHermesCleanup}) async {
          calls++;
          if (mode == 'hung') return remote.future;
          if (!permitDeletion && mode == 'paused') {
            throw const RemoteAccountDeletionPending(
              retryable: false,
              pausedReason:
                  RemoteAccountDeletionPausedReason.inventoryUnqualified,
            );
          }
          if (!permitDeletion) {
            throw const RemoteAccountDeletionPending(
              retryDelay: Duration(days: 1),
            );
          }
        },
      );
      await tester.pumpWidget(startup.startupLoadingSurface(process));
      var consumerStarts = 0;
      final continuation = startup
          .initializeStartupLocalDataIdentity(
            process,
            // This fixture owns an in-memory DB, with no disk recovery plan.
            hasPendingSetAside: (_) async => false,
            allowPersistedFallback: true,
            recovery: owner,
          )
          .then((_) => consumerStarts++);
      await tester.pump();
      await tester.pump(const Duration(seconds: 30));
      expect(find.byType(LocalDataBoundary), findsOneWidget);
      expect(find.byType(ChatApp), findsNothing);
      expect(process.exists(databaseProvider), mode == 'no-intent');
      if (mode != 'no-intent') {
        expect(backupStarts, 0);
        expect(consumerStarts, 0);
        expect(intent.value, isNotNull);
        expect(events, isNot(contains('erase-active')));
        if (mode == 'pending') {
          await tester.pump(const Duration(days: 1));
          expect(calls, 2);
          expect(backupStarts, 0);
          owner.pause();
          await tester.pump(const Duration(days: 2));
          expect(calls, 2);
          permitDeletion = true;
          unawaited(owner.retry());
        } else if (mode == 'paused') {
          expect(owner.state.status, StartupRecoveryStatus.paused);
          await tester.pump(const Duration(days: 2));
          expect(calls, 1);
          expect(backupStarts, 0);
          permitDeletion = true;
          unawaited(owner.retry());
        } else {
          expect(owner.state.status, StartupRecoveryStatus.unresolved);
          unawaited(owner.retry());
          expect(calls, 1);
          remote.complete();
        }
      }
      await tester.pump();
      await tester.runAsync(
        () => continuation.timeout(const Duration(seconds: 5)),
      );
      expect(consumerStarts, 1);
      expect(backupStarts, 1);
      expect(consumerStarts, 1);
      expect(intent.value, isNull);
      expect(
        events.where((value) => value == 'erase-active'),
        hasLength(mode == 'no-intent' ? 0 : 1),
      );
      await tester.pumpWidget(const SizedBox.shrink());
      process.dispose();
    });
  }

  for (final (survives, background) in [
    (true, false),
    (false, false),
    (true, true),
  ]) {
    testWidgets('an activity detach during startup recovery '
        '${background
            ? 'can finish a cold background wake'
            : survives
            ? 'is background on Android'
            : 'ends authority elsewhere'}', (tester) async {
      final events = <String>[];
      final intent = _MemoryErasureIntent(
        LocalDataAccountErasureIntent(
          identity: LocalDataIdentity.authenticated('startup-detach'),
          capability: 'test',
        ),
        events,
      );
      final backup = _MockBackupService();
      when(() => backup.recoverPendingRestore()).thenAnswer((_) async {});
      final process = _buildContainer(
        intent: intent,
        hooks: _FakePartitionHooks(events),
        backup: backup,
      );
      final remote = Completer<void>();
      final owner = createStartupAccountRecovery(
        process,
        clock: tester.binding.clock.now,
        deleteRemoteAccount: (_, {required bool retryHermesCleanup}) =>
            remote.future,
      );
      var identities = 0;
      Object? failure;
      if (background) {
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.detached,
        );
      }
      final continuation = startup
          .initializeStartupLocalDataIdentity(
            process,
            // This fixture owns an in-memory DB, with no disk recovery plan.
            hasPendingSetAside: (_) async => false,
            allowPersistedFallback: true,
            recovery: owner,
            isolateSurvivesActivityDetach: survives,
            allowBackgroundRecovery: background,
          )
          .then<void>(
            (_) => identities++,
            onError: (Object error) => failure = error,
          );
      await tester.pump();
      // Home under Don't keep activities: the Activity is destroyed while
      // the remote deletion is still in flight.
      if (!background) {
        for (final state in [
          AppLifecycleState.inactive,
          AppLifecycleState.hidden,
          AppLifecycleState.paused,
          AppLifecycleState.detached,
        ]) {
          tester.binding.handleAppLifecycleStateChanged(state);
          await tester.pump();
        }
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
      }
      remote.complete();
      await tester.pump();
      await tester.runAsync(
        () => continuation.timeout(const Duration(seconds: 5)),
      );
      if (survives) {
        // The retained isolate keeps its authority and finishes recovery.
        expect(failure, isNull);
        expect(identities, 1);
        expect(intent.value, isNull);
        expect(events.where((value) => value == 'erase-active'), hasLength(1));
      } else {
        expect(failure, isA<StateError>());
        expect(identities, 0);
      }
      process.dispose();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    });
  }

  for (final mode in ['auth-change', 'unchanged', 'detached', 'encryption']) {
    testWidgets('a startup step refused mid-attempt: $mode', (tester) async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final events = <String>[];
      final auth = _MockStartupAuth();
      final client = _MockStartupClient();
      final changes = StreamController<AuthState>.broadcast(sync: true);
      User makeUser(String id) => User(
        id: id,
        appMetadata: const {},
        userMetadata: const {},
        aud: 'authenticated',
        createdAt: '',
      );
      var user = makeUser('A');
      when(() => client.auth).thenReturn(auth);
      when(() => auth.currentUser).thenAnswer((_) => user);
      when(() => auth.onAuthStateChange).thenAnswer((_) => changes.stream);
      final backup = _MockBackupService();
      var backupStarts = 0;
      when(() => backup.recoverPendingRestore()).thenAnswer((_) async {
        if (++backupStarts > 1) return;
        // The account changes (in one mode the app detaches too) while this
        // step runs, and the step is refused before startup rechecks its own
        // authority.
        if (mode == 'detached') {
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.detached,
          );
        }
        if (mode != 'unchanged') {
          user = makeUser('B');
          changes.add(
            AuthState(
              AuthChangeEvent.signedIn,
              Session(accessToken: 'test', tokenType: 'bearer', user: user),
            ),
          );
        }
        throw mode == 'encryption'
            ? const DatabaseEncryptionException('synthetic')
            : const LocalDataWorkAdmissionException();
      });
      final process = _buildContainer(
        intent: _MemoryErasureIntent(null, events),
        hooks: _FakePartitionHooks(events),
        backup: backup,
      );
      LocalDataIdentity? identity;
      Object? failure;
      final initialization = startup
          .initializeStartupLocalDataIdentity(
            process,
            // This fixture owns an in-memory DB, with no disk recovery plan.
            hasPendingSetAside: (_) async => false,
            allowPersistedFallback: false,
            restoredClient: client,
            isolateSurvivesActivityDetach: false,
          )
          .then<void>(
            (value) => identity = value,
            onError: (Object error) => failure = error,
          );
      await tester.pumpWidget(startup.startupLoadingSurface(process));
      await tester.runAsync(
        () => initialization.timeout(const Duration(seconds: 5)),
      );
      final retired = logs.where(
        (line) => line.contains('reason=auth_epoch_changed'),
      );
      if (mode == 'auth-change') {
        // The successor attempt owns startup and converges on the new account.
        expect(failure, isNull);
        expect(identity, LocalDataIdentity.authenticated('B'));
        expect(
          process.read(localDataPartitionControllerProvider).activeIdentity,
          identity,
        );
        expect(backupStarts, 2);
        expect(retired, hasLength(1));
        expect(
          retired.single,
          allOf(
            contains('event=performance.bounded_operation.cancelled'),
            contains('stage=startup_local_data'),
            contains('errorCode=local_data_work_admission_blocked'),
          ),
        );
      } else {
        // A real failure, a detach and a database failure end startup as is.
        expect(
          failure,
          mode == 'encryption'
              ? isA<DatabaseEncryptionException>()
              : isA<LocalDataWorkAdmissionException>(),
        );
        expect(identity, isNull);
        expect(backupStarts, 1);
        expect(retired, isEmpty);
      }
      await tester.pumpWidget(const SizedBox.shrink());
      process.dispose();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      final closed = changes.close();
      await tester.pump();
      await closed;
    });
  }

  testWidgets('startup consumer cannot continue with a pending identity', (
    tester,
  ) async {
    final events = <String>[];
    final identity = LocalDataIdentity.authenticated('pending-consumer');
    final intent = _MemoryErasureIntent(
      LocalDataAccountErasureIntent(identity: identity, capability: 'test'),
      events,
    );
    final process = _buildContainer(
      intent: intent,
      hooks: _FakePartitionHooks(events),
    );
    var consumerStarts = 0;
    Object? blocked;
    unawaited(
      resumePendingLocalAccountErasure(
        process,
        deleteRemoteAccount: (_, {required bool retryHermesCleanup}) async {
          throw const RemoteAccountDeletionPending(
            retryDelay: Duration(days: 1),
          );
        },
      ).then<void>(
        (_) => consumerStarts++,
        onError: (Object error) => blocked = error,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 30));
    expect(consumerStarts, 0);
    expect(blocked, isA<RemoteAccountDeletionPending>());
    expect(intent.value, isNotNull);
    expect(events, isNot(contains('erase-active')));
    process.dispose();
  });

  testWidgets('pending day delay exposes a bounded blocked result', (
    tester,
  ) async {
    final events = <String>[];
    final identity = LocalDataIdentity.authenticated('pending');
    final intent = _MemoryErasureIntent(
      LocalDataAccountErasureIntent(identity: identity, capability: 'test'),
      events,
    );
    final process = _buildContainer(
      intent: intent,
      hooks: _FakePartitionHooks(events),
    );
    final releaseWait = Completer<void>();
    var completed = false;
    var calls = 0;
    unawaited(
      resumePendingLocalAccountErasure(
        process,
        returnBlockedIdentity: true,
        deleteRemoteAccount: (_, {required bool retryHermesCleanup}) async {
          if (++calls == 1) {
            throw const RemoteAccountDeletionPending(
              retryDelay: Duration(days: 1),
            );
          }
        },
        waitBeforePendingRetry: (_) => releaseWait.future,
      ).then((_) => completed = true),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 30));
    final exposed = completed;
    final retained = intent.value != null;
    final erased = events.contains('erase-active');
    releaseWait.complete();
    await tester.pump();
    process.dispose();
    expect(exposed, isTrue);
    expect(retained, isTrue);
    expect(erased, isFalse);
  });

  test(
    'database close completes after the final folder stream consumer unmounts',
    () async {
      final database = AppDatabase.forTesting(NativeDatabase.memory());
      final container = ProviderContainer(
        overrides: [databaseProvider.overrideWithValue(database)],
      );
      final subscription = container.listen(
        foldersProvider,
        (_, _) {},
        fireImmediately: true,
      );
      await container.read(foldersProvider.future);

      // LocalDataBoundary removes the router subtree before the authoritative
      // database close. A provider left alive with no consumers pauses its
      // Drift subscription, and Drift cannot deliver its close event to a
      // paused listener.
      subscription.close();
      final close = database.close();
      addTearDown(() async {
        container.invalidate(foldersProvider);
        await container.pump();
        await close;
        container.dispose();
      });

      // The authoritative close may already be waiting when Riverpod performs
      // its scheduled disposal at the next lifecycle pump.
      await container.pump();
      await expectLater(close.timeout(const Duration(seconds: 1)), completes);
    },
  );

  test('a database that keeps its agent traces is not closed', () async {
    final database = _MockAppDatabase();
    when(
      () => database.localDataIdentity,
    ).thenReturn(const LocalDataIdentity.guest());
    when(() => database.hasOpened).thenReturn(true);
    when(database.settledOpenFailure).thenAnswer((_) async => null);
    final failure = StateError('traces stay');
    when(database.clearPrivateAgentTraces).thenThrow(failure);
    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(database),
        localDataPartitionHooksProvider.overrideWith(
          RiverpodLocalDataPartitionHooks.new,
        ),
      ],
    );
    addTearDown(container.dispose);
    container.read(databaseProvider);

    await expectLater(
      container.read(localDataPartitionHooksProvider).closeDatabaseIfActive(),
      throwsA(same(failure)),
    );

    verifyNever(database.close);
  });

  test('an open database that cannot close stops the switch', () async {
    final database = _MockAppDatabase();
    when(
      () => database.localDataIdentity,
    ).thenReturn(const LocalDataIdentity.guest());
    when(() => database.hasOpened).thenReturn(true);
    when(database.settledOpenFailure).thenAnswer((_) async => null);
    when(database.clearPrivateAgentTraces).thenAnswer((_) async {});
    final failure = StateError('the file is busy');
    when(database.close).thenThrow(failure);
    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(database),
        localDataPartitionHooksProvider.overrideWith(
          RiverpodLocalDataPartitionHooks.new,
        ),
      ],
    );
    addTearDown(container.dispose);
    container.read(databaseProvider);

    await expectLater(
      container.read(localDataPartitionHooksProvider).closeDatabaseIfActive(),
      throwsA(same(failure)),
    );
  });

  test('database close drains subscription writes first', () async {
    final events = <String>[];
    final database = _MockAppDatabase();
    when(
      () => database.localDataIdentity,
    ).thenReturn(const LocalDataIdentity.guest());
    // An open database clears its traces before closing.
    when(() => database.hasOpened).thenReturn(true);
    when(database.settledOpenFailure).thenAnswer((_) async => null);
    final subscriptionSync = _MockSubscriptionSyncService();
    when(subscriptionSync.quiesce).thenAnswer((_) async {
      events.add('subscription-quiesce');
    });
    when(database.clearPrivateAgentTraces).thenAnswer((_) async {
      events.add('trace-clear');
    });
    when(database.close).thenAnswer((_) async {
      events.add('database-close');
    });
    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(database),
        subscriptionSyncServiceProvider.overrideWithValue(subscriptionSync),
        localDataPartitionHooksProvider.overrideWith(
          RiverpodLocalDataPartitionHooks.new,
        ),
      ],
    );
    addTearDown(container.dispose);
    container.read(databaseProvider);
    container.read(subscriptionSyncServiceProvider);

    await container
        .read(localDataPartitionHooksProvider)
        .closeDatabaseIfActive();

    expect(events, ['subscription-quiesce', 'trace-clear', 'database-close']);
  });

  test('partition rebuild resets the model catalog and selection', () async {
    final target = LocalDataIdentity.authenticated('next-model-account');
    final database = AppDatabase.forTesting(
      NativeDatabase.memory(),
      localDataIdentity: target,
    );
    addTearDown(database.close);
    final storage = MockSecureStorageService();
    final backupService = _MockBackupService();
    final backupScheduler = _MockBackupScheduler();
    when(() => storage.localDataIdentity).thenReturn(target);
    when(backupService.recoverPendingRestore).thenAnswer((_) async {});
    when(backupScheduler.rebindActiveIdentity).thenAnswer((_) async {});
    var catalogBuilds = 0;
    final container = ProviderContainer(
      overrides: [
        tasksRepositoryProvider.overrideWithValue(_QualifiedTaskRepository()),
        databaseProvider.overrideWithValue(database),
        secureStorageProvider.overrideWithValue(storage),
        backupServiceProvider.overrideWithValue(backupService),
        settingsBackupSchedulerProvider.overrideWithValue(backupScheduler),
        modelsNotifierProvider.overrideWith(
          () => _ResettableModelsNotifier(() {
            catalogBuilds++;
            return catalogBuilds == 1
                ? const ModelsState(
                    models: [
                      UnifiedModel(
                        id: 'old-model',
                        name: 'Old account model',
                        provider: ApiProviderType.selfHosted,
                      ),
                    ],
                  )
                : const ModelsState();
          }),
        ),
        localDataPartitionHooksProvider.overrideWith(
          RiverpodLocalDataPartitionHooks.new,
        ),
      ],
    );
    addTearDown(container.dispose);
    container.read(localDataIdentityProvider.notifier).setForTesting(target);
    expect(container.read(modelsNotifierProvider).models, hasLength(1));
    container.read(selectedModelKeyProvider.notifier).state =
        'selfHosted:old-model';

    await container
        .read(localDataPartitionHooksProvider)
        .invalidateAndRebuild(target);

    expect(container.read(modelsNotifierProvider).models, isEmpty);
    expect(container.read(selectedModelKeyProvider), isNull);
    verify(backupService.recoverPendingRestore).called(1);
    verify(backupScheduler.rebindActiveIdentity).called(1);
  });

  test(
    "partition rebuild releases every conversation's transcription state",
    () async {
      final target = LocalDataIdentity.authenticated('next-voice-account');
      final database = AppDatabase.forTesting(
        NativeDatabase.memory(),
        localDataIdentity: target,
      );
      addTearDown(database.close);
      final storage = MockSecureStorageService();
      final backupService = _MockBackupService();
      final backupScheduler = _MockBackupScheduler();
      when(() => storage.localDataIdentity).thenReturn(target);
      when(backupService.recoverPendingRestore).thenAnswer((_) async {});
      when(backupScheduler.rebindActiveIdentity).thenAnswer((_) async {});
      final container = ProviderContainer(
        overrides: [
          tasksRepositoryProvider.overrideWithValue(_QualifiedTaskRepository()),
          databaseProvider.overrideWithValue(database),
          secureStorageProvider.overrideWithValue(storage),
          backupServiceProvider.overrideWithValue(backupService),
          settingsBackupSchedulerProvider.overrideWithValue(backupScheduler),
          localDataPartitionHooksProvider.overrideWith(
            RiverpodLocalDataPartitionHooks.new,
          ),
        ],
      );
      addTearDown(container.dispose);
      container.read(localDataIdentityProvider.notifier).setForTesting(target);
      container.listen(transcriptionStateProvider(7), (_, _) {});
      for (final id in [7, null]) {
        container.read(transcriptionStateProvider(id).notifier).state =
            TranscriptionState.transcribing;
      }

      await container
          .read(localDataPartitionHooksProvider)
          .invalidateAndRebuild(target);

      for (final id in [7, null]) {
        expect(
          container.read(transcriptionStateProvider(id)),
          TranscriptionState.idle,
          reason: 'conversation $id',
        );
      }
    },
  );

  test('restart resumes pending erase and finalizes before Guest', () async {
    final identity = LocalDataIdentity.authenticated('deleted-account');
    final events = <String>[];
    final pendingIntent = LocalDataAccountErasureIntent(
      identity: identity,
      capability: 'test-capability',
    );
    final intent = _MemoryErasureIntent(pendingIntent, events);
    final failedProcess = _buildContainer(
      intent: intent,
      hooks: _FakePartitionHooks(events, failClosedDatabaseErase: true),
    );

    await expectLater(
      resumePendingLocalAccountErasure(
        failedProcess,
        deleteRemoteAccount: (_, {required bool retryHermesCleanup}) async {
          expect(retryHermesCleanup, isFalse);
          events.add('remote-delete');
        },
      ),
      throwsA(
        isA<AccountDeletionException>().having(
          (error) => error.errorCode,
          'errorCode',
          'account_deletion_failed',
        ),
      ),
    );
    expect(intent.value, pendingIntent);
    expect(failedProcess.read(localDataIdentityProvider), identity);
    expect(events, isNot(contains('clear-intent')));
    failedProcess.dispose();

    events.clear();
    final restartedProcess = _buildContainer(
      intent: intent,
      hooks: _FakePartitionHooks(events),
    );
    final resumed = await resumePendingLocalAccountErasure(
      restartedProcess,
      deleteRemoteAccount: (_, {required bool retryHermesCleanup}) async {
        expect(retryHermesCleanup, isFalse);
        events.add('remote-delete');
      },
      clearRestoredAuthStorage: (_) async => events.add('clear-auth'),
    );

    expect(resumed, const LocalDataIdentity.guest());
    expect(restartedProcess.read(localDataIdentityProvider).isGuest, isTrue);
    expect(intent.value, isNull);
    expect(events, [
      'cancel-chat',
      'cancel-agent',
      'quiesce-backups',
      'quiesce-sync',
      'remote-delete',
      'erase-active',
      'close-database',
      'erase-closed',
      'clear-auth',
      'clear-intent',
      'rebuild-guest',
    ]);
    restartedProcess.dispose();
  });

  test('restart exposes pending before an explicit retained retry', () async {
    final identity = LocalDataIdentity.authenticated('deleting-account');
    final events = <String>[];
    final pendingIntent = LocalDataAccountErasureIntent(
      identity: identity,
      capability: 'test-capability',
    );
    final intent = _MemoryErasureIntent(pendingIntent, events);
    final process = _buildContainer(
      intent: intent,
      hooks: _FakePartitionHooks(events),
    );
    addTearDown(process.dispose);
    var remoteAttempts = 0;

    final resumed = await resumePendingLocalAccountErasure(
      process,
      returnBlockedIdentity: true,
      deleteRemoteAccount: (_, {required bool retryHermesCleanup}) async {
        expect(retryHermesCleanup, isFalse);
        remoteAttempts++;
        events.add('remote-attempt-$remoteAttempts');
        if (remoteAttempts == 1) {
          throw const RemoteAccountDeletionPending();
        }
      },
      waitBeforePendingRetry: (delay) async {
        expect(delay, RemoteAccountDeletionPending.defaultRetryDelay);
        events.add('retry-wait');
      },
    );

    expect(resumed, identity);
    expect(intent.value, pendingIntent);
    expect(
      await process
          .read(localDataPartitionControllerProvider.notifier)
          .retryFailedOperation(),
      isTrue,
    );
    expect(intent.value, isNull);
    expect(process.read(localDataIdentityProvider).isGuest, isTrue);
    expect(remoteAttempts, 2);
    expect(
      events,
      containsAllInOrder([
        'remote-attempt-1',
        'remote-attempt-2',
        'erase-active',
        'clear-intent',
        'rebuild-guest',
      ]),
    );
  });

  test(
    'stable pending deletion stays fenced without a hidden retry loop',
    () async {
      final identity = LocalDataIdentity.authenticated(
        'stable-pending-account',
      );
      final events = <String>[];
      final pendingIntent = LocalDataAccountErasureIntent(
        identity: identity,
        capability: 'test-capability',
      );
      final intent = _MemoryErasureIntent(pendingIntent, events);
      final process = _buildContainer(
        intent: intent,
        hooks: _FakePartitionHooks(events),
      );
      addTearDown(process.dispose);
      var remoteAttempts = 0;
      var retryWaits = 0;

      final resumed = await resumePendingLocalAccountErasure(
        process,
        returnBlockedIdentity: true,
        deleteRemoteAccount: (_, {required bool retryHermesCleanup}) async {
          expect(retryHermesCleanup, isFalse);
          remoteAttempts++;
          if (remoteAttempts == 1) {
            throw const RemoteAccountDeletionPending(
              retryDelay: Duration(milliseconds: 1),
            );
          }
        },
        waitBeforePendingRetry: (_) async => retryWaits++,
      );

      expect(resumed, identity);
      expect(remoteAttempts, 1);
      expect(retryWaits, 0);
      expect(
        process.read(localDataPartitionControllerProvider).isReady,
        isFalse,
      );
      expect(process.read(localDataIdentityProvider), identity);
    },
  );

  test(
    'paused deletion returns the blocked account for explicit Retry',
    () async {
      final identity = LocalDataIdentity.authenticated('paused-account');
      final events = <String>[];
      final pendingIntent = LocalDataAccountErasureIntent(
        identity: identity,
        capability: 'same-capability',
      );
      final intent = _MemoryErasureIntent(pendingIntent, events);
      final process = _buildContainer(
        intent: intent,
        hooks: _FakePartitionHooks(events),
      );
      addTearDown(process.dispose);
      var remoteAttempts = 0;
      var retryWaits = 0;
      final requestIntents = <bool>[];

      final resumed = await resumePendingLocalAccountErasure(
        process,

        deleteRemoteAccount:
            (resumedIntent, {required bool retryHermesCleanup}) async {
              expect(resumedIntent.capability, 'same-capability');
              requestIntents.add(retryHermesCleanup);
              remoteAttempts++;
              if (remoteAttempts == 1) {
                throw const RemoteAccountDeletionPending(
                  retryDelay: Duration(seconds: 5),
                  retryable: false,
                  pausedReason:
                      RemoteAccountDeletionPausedReason.inventoryUnqualified,
                );
              }
            },
        waitBeforePendingRetry: (_) async => retryWaits++,
      );

      expect(resumed, identity);
      expect(retryWaits, 0);
      expect(intent.value, pendingIntent);
      expect(process.read(localDataIdentityProvider), identity);
      expect(
        process.read(localDataPartitionControllerProvider).status,
        LocalDataPartitionStatus.error,
      );
      expect(
        process.read(localDataPartitionAccessProvider),
        LocalDataPartitionAccess.error,
      );

      final controller = process.read(
        localDataPartitionControllerProvider.notifier,
      );
      expect(await controller.retryFailedOperation(), isTrue);
      expect(remoteAttempts, 2);
      expect(requestIntents, [false, false]);
      expect(intent.value, isNull);
      expect(process.read(localDataIdentityProvider).isGuest, isTrue);
    },
  );

  test(
    'exhausted startup Retry sends one POST intent then resumes GET polling',
    () async {
      final identity = LocalDataIdentity.authenticated('exhausted-account');
      final events = <String>[];
      final pendingIntent = LocalDataAccountErasureIntent(
        identity: identity,
        capability: 'same-capability',
      );
      final intent = _MemoryErasureIntent(pendingIntent, events);
      final process = _buildContainer(
        intent: intent,
        hooks: _FakePartitionHooks(events),
      );
      addTearDown(process.dispose);
      final requestIntents = <bool>[];
      var retryWaits = 0;

      final resumed = await resumePendingLocalAccountErasure(
        process,

        deleteRemoteAccount:
            (resumedIntent, {required bool retryHermesCleanup}) async {
              expect(resumedIntent.capability, 'same-capability');
              requestIntents.add(retryHermesCleanup);
              if (requestIntents.length == 1) {
                throw const RemoteAccountDeletionPending(
                  retryable: false,
                  pausedReason: RemoteAccountDeletionPausedReason
                      .automaticRetriesExhausted,
                );
              }
              if (requestIntents.length == 2) {
                throw const RemoteAccountDeletionPending(
                  retryDelay: Duration(milliseconds: 1),
                );
              }
            },
        waitBeforePendingRetry: (_) async => retryWaits++,
      );

      expect(resumed, identity);
      final controller = process.read(
        localDataPartitionControllerProvider.notifier,
      );
      expect(await controller.retryFailedOperation(), isTrue);
      expect(requestIntents, [false, true]);
      expect(intent.value, pendingIntent);
      expect(await controller.retryFailedOperation(), isTrue);
      expect(requestIntents, [false, true, false]);
      expect(retryWaits, 0);
      expect(intent.value, isNull);
      expect(process.read(localDataIdentityProvider).isGuest, isTrue);
    },
  );

  test(
    'preference erase covers every P135 scheme and preserves Guest',
    () async {
      final identity = LocalDataIdentity.authenticated('deleted-account');
      final other = LocalDataIdentity.authenticated('other-account');
      final namespace = identity.namespace!;
      final accountKeys = <String>{
        localDataPreferenceKey(identity, 'api_key_sync_last_pushed_hash'),
        localDataPreferenceKey(identity, 'settings_last_pushed_hash_models'),
        localDataPreferenceKey(identity, 'legacy_guest_workspace_choice_v1'),
        'api_keys_last_pushed_hash.$namespace',
        'api_key_sync_last_pushed_hash.$namespace',
        'api_key_sync_last_pushed_hash_$namespace',
        'settings_last_pushed_hash_$namespace.models',
        'legacy_guest_workspace_choice_v1.$namespace',
        localDataSyncConfirmationPreferenceKey(identity),
      };
      SharedPreferences.setMockInitialValues({
        for (final key in accountKeys) key: 'account',
        'api_key_sync_last_pushed_hash': 'guest',
        AgentBrowserProfileGate.pendingKey: 'pending:0:1',
        localDataPreferenceKey(other, 'api_key_sync_last_pushed_hash'): 'other',
      });
      final preferences = await SharedPreferences.getInstance();

      await eraseLocalDataAccountPreferences(
        identity,
        preferences: preferences,
      );

      expect(preferences.getKeys().intersection(accountKeys), isEmpty);
      expect(preferences.getString('api_key_sync_last_pushed_hash'), 'guest');
      expect(
        preferences.getString(AgentBrowserProfileGate.pendingKey),
        'pending:0:1',
        reason: 'Account erasure must preserve the device-wide browser latch',
      );
      expect(
        preferences.getString(
          localDataPreferenceKey(other, 'api_key_sync_last_pushed_hash'),
        ),
        'other',
      );
    },
  );

  test(
    'account directory erase removes backup temp root and preserves Guest',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'account-directory-erase-test-',
      );
      addTearDown(() async {
        if (await root.exists()) await root.delete(recursive: true);
      });
      final identity = LocalDataIdentity.authenticated('deleted-account');
      final accountTemp = localDataAccountBackupTemporaryDirectory(
        identity,
        root,
      );
      final guestTemp = Directory(
        p.join(root.path, 'unboundchat_backup', 'guest'),
      );
      await accountTemp.create(recursive: true);
      await File(
        p.join(accountTemp.path, 'restore-preflight'),
      ).writeAsString('account');
      await guestTemp.create(recursive: true);
      await File(p.join(guestTemp.path, 'quarantine')).writeAsString('guest');

      await eraseLocalDataAccountDirectories(
        identity,
        ownedDirectories: [accountTemp],
      );

      expect(await accountTemp.exists(), isFalse);
      expect(accountTemp.path, contains(identity.namespace!));
      expect(await guestTemp.exists(), isTrue);
    },
  );

  test(
    'custom backup erase removes only the deleted account namespace',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'custom-account-backup-erase-test-',
      );
      addTearDown(() async {
        if (await root.exists()) await root.delete(recursive: true);
      });
      final identity = LocalDataIdentity.authenticated('deleted-account');
      final other = LocalDataIdentity.authenticated('other-account');
      final account = localDataAccountCustomBackupDirectory(
        identity,
        root.path,
      );
      final otherAccount = localDataAccountCustomBackupDirectory(
        other,
        root.path,
      );
      final guest = Directory(p.join(root.path, 'guest-backups'));
      await account.create(recursive: true);
      await otherAccount.create(recursive: true);
      await guest.create(recursive: true);
      await File(p.join(account.path, 'deleted.ubak')).writeAsString('deleted');
      await File(
        p.join(otherAccount.path, 'other.ubak'),
      ).writeAsString('other');
      await File(p.join(guest.path, 'guest.ubak')).writeAsString('guest');

      await eraseLocalDataAccountDirectories(
        identity,
        ownedDirectories: [account],
      );

      expect(await account.exists(), isFalse);
      expect(await otherAccount.exists(), isTrue);
      expect(await guest.exists(), isTrue);
    },
  );

  group('account archive erasure', () {
    final owner = LocalDataIdentity.authenticated('deleted-account');
    final baseName = 'chatapp.account.${owner.namespace}.sqlite';
    late Directory root, generation;
    late bool keyErased;
    final logs = <String>[];
    setUp(() async {
      keyErased = false;
      root = await Directory.systemTemp.createTemp('account-archive-');
      addTearDown(() => root.delete(recursive: true));
      generation = await Directory(
        p.join(root.path, 'set-aside', 'old'),
      ).create(recursive: true);
      logs.clear();
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
    });

    Future<void> erase() => eraseLocalDataAccountDatabaseArtifacts(
      owner,
      databaseFileResolver: (_) async => File(p.join(root.path, baseName)),
      encryptionKeyEraser: (_) async => keyErased = true,
    );

    if (Platform.isLinux) {
      Future<void> restrict(Directory directory, String mode) async {
        Future<void> chmod(String value) async {
          final result = await Process.run('chmod', [value, directory.path]);
          expect(result.exitCode, 0);
        }

        addTearDown(() => chmod('700'));
        await chmod(mode);
      }

      for (final target in ['generation', 'set-aside', 'empty']) {
        test('denied archive access to $target permits erasure', () async {
          final live = await File(p.join(root.path, baseName)).create();
          if (target == 'generation') {
            await File(p.join(generation.path, 'chatapp.sqlite')).create();
          }
          await restrict(
            target == 'generation' ? generation : generation.parent,
            target == 'empty' ? '500' : '000',
          );
          await erase();
          expect(keyErased, isTrue);
          expect(live.existsSync(), isFalse);
          expect(
            logs.where((line) => line.contains('source=set_aside_directory')),
            hasLength(1),
          );
        });
      }

      test(
        'an unreadable archive permits two launches and another account',
        () async {
          await File(p.join(generation.path, baseName)).create();
          await restrict(generation, '000');
          final events = <String>[];
          final intent = _MemoryErasureIntent(null, events);
          await intent.create(owner);
          ProviderContainer launch() {
            final process = _buildContainer(
              intent: intent,
              hooks: _FakePartitionHooks(events, eraseFiles: erase),
            );
            addTearDown(process.dispose);
            return process;
          }

          final first = launch();
          expect(
            await resumePendingLocalAccountErasure(
              first,
              deleteRemoteAccount:
                  (_, {required bool retryHermesCleanup}) async {},
            ),
            const LocalDataIdentity.guest(),
          );
          expect(
            first.read(localDataPartitionControllerProvider).isReady,
            isTrue,
          );
          expect(intent.value, isNull);
          expect(keyErased, isTrue);
          final second = launch();
          expect(await resumePendingLocalAccountErasure(second), isNull);
          expect(
            second
                .read(localDataPartitionControllerProvider)
                .activeIdentity
                .isGuest,
            isTrue,
          );
          final other = LocalDataIdentity.authenticated('second');
          final switched = await second
              .read(localDataPartitionControllerProvider.notifier)
              .switchTo(other);
          expect(switched.isReady, isTrue);
          expect(switched.activeIdentity, other);
          expect(
            events.where((event) => event == 'erase-closed'),
            hasLength(1),
          );
          expect(
            logs.where((line) => line.contains('source=set_aside_directory')),
            hasLength(1),
          );
        },
      );

      test(
        'verification retries a temporarily unreadable generation',
        () async {
          final db = await File(p.join(generation.path, baseName)).create();
          final guest = await File(
            p.join(generation.path, 'chatapp.sqlite'),
          ).create();
          await restrict(generation, '000');
          AppLogger.instance.installSessionSink((line) {
            logs.add(line);
            if (line.contains('source=set_aside_directory')) {
              Process.runSync('chmod', ['700', generation.path]);
            }
          });
          await expectLater(erase(), throwsA(isA<FileSystemException>()));
          expect(db.existsSync(), isTrue);
          expect(keyErased, isFalse);
          await erase();
          expect(db.existsSync(), isFalse);
          expect(guest.existsSync(), isTrue);
          expect(keyErased, isTrue);
        },
      );

      for (final restart in [false, true]) {
        testWidgets(
          'confirmed deletion with a blocked archive, restart=$restart',
          (tester) async {
            PackageInfo.setMockInitialValues(
              appName: 'Test',
              packageName: 'test',
              version: '1',
              buildNumber: '1',
              buildSignature: '',
            );
            final events = <String>[];
            final intent = _MemoryErasureIntent(null, events);
            final saved = await intent.create(owner);
            final db = File(p.join(generation.path, baseName));
            ProviderContainer launch() => _buildContainer(
              intent: intent,
              hooks: _FakePartitionHooks(events, eraseFiles: erase),
            );
            final live = launch();
            addTearDown(live.dispose);
            await tester.runAsync(() async {
              await db.create();
              await restrict(generation, '500');
              live
                  .read(localDataIdentityProvider.notifier)
                  .setForTesting(owner);
              final result = await live
                  .read(localDataPartitionControllerProvider.notifier)
                  .deleteActiveAccountAndSwitchToGuest(
                    expectedIdentity: owner,
                    requireConfirmedIntent: true,
                    deleteRemoteAccount: () async => events.add('confirmed'),
                    confirmedRemoteIntent: () => saved,
                    clearAuthStorage: () async {},
                    finalizeDeletion: () => intent.clear(saved),
                  );
              expect(result.errorCode, AppErrorCode.accountDeletionFailed);
            });
            expect(events, containsAllInOrder(['confirmed', 'erase-closed']));
            late final StartupRecoveryController recovery;
            late final Future<bool> completion;
            if (restart) {
              final cold = launch();
              addTearDown(cold.dispose);
              recovery = createStartupAccountRecovery(
                cold,
                deleteRemoteAccount:
                    (value, {required bool retryHermesCleanup}) async {
                      expect(value, saved);
                      events.add('confirmed again');
                    },
              );
              addTearDown(recovery.dispose);
              final wait = StartupWaitController()..observeRecovery(recovery);
              addTearDown(wait.dispose);
              await tester.runAsync(recovery.retry);
              expect(recovery.state.status, StartupRecoveryStatus.unresolved);
              expect(
                events,
                containsAllInOrder(['confirmed again', 'erase-closed']),
              );
              completion = wait.wait('local_data', () => recovery.whenReady);
              await tester.pumpWidget(
                startup.startupLoadingSurface(cold, startup: wait),
              );
              await tester.pump(const Duration(seconds: 10));
              expect(wait.state, StartupWaitState.failed);
            } else {
              final harness = LocalDataBoundaryRouterHarness(isError: true);
              addTearDown(harness.dispose);
              await tester.pumpWidget(
                UncontrolledProviderScope(
                  container: live,
                  child: harness.app(),
                ),
              );
            }
            try {
              await tester.pumpAndSettle();
              expect(intent.value, saved);
              expect(db.existsSync(), isTrue);
              expect(keyErased, isFalse);
              expect(
                logs,
                contains(
                  allOf(
                    contains('event=storage.account_deletion_cutover.failed'),
                    contains('errorCode=account_deletion_failed'),
                  ),
                ),
              );
              final l = AppLocalizationsEn();
              expect(
                find.byKey(const ValueKey('startup_retry')),
                findsOneWidget,
              );
              expect(find.text(l.startupNothingDeleted), findsNothing);
              expect(find.text(l.startupFailedFact), findsNothing);
              expect(
                find.text(l.syncAccountWipeHandlingFailed),
                findsOneWidget,
              );
              expect(
                logs,
                contains(
                  allOf(
                    contains('event=ui.startup_failure.observed'),
                    contains('errorCode=account_deletion_failed'),
                    contains(restart ? 'step=local_data' : 'step=partition'),
                  ),
                ),
              );
              if (restart) {
                recovery.setForeground(false);
                await tester.pumpAndSettle();
                expect(
                  find.text(l.syncAccountWipeHandlingFailed),
                  findsOneWidget,
                );
              }
            } finally {
              await tester.pumpWidget(const SizedBox.shrink());
              if (restart) {
                recovery.invalidate();
                await tester.pump();
                expect(await completion, isFalse);
              }
            }
          },
        );
      }

      test('denied archive access to an owned file stops erasure', () async {
        final db = await File(p.join(generation.path, baseName)).create();
        await restrict(generation, '500');
        await expectLater(erase(), throwsA(isA<FileSystemException>()));
        expect(db.existsSync(), isTrue);
        expect(keyErased, isFalse);
      });
    }

    test('an unreadable unrelated receipt does not block erasure', () async {
      final receipt = await File(
        p.join(generation.path, 'receipt.json'),
      ).writeAsBytes([0xff]);
      final live = await File(p.join(root.path, baseName)).create();
      await erase();
      expect(await live.exists(), isFalse);
      expect(await receipt.readAsBytes(), [0xff]);
      expect(logs.join(), contains('reason=invalid_receipt'));
    });

    test('a damaged receipt follows its named account database', () async {
      await File(p.join(generation.path, 'receipt.json')).writeAsString('{');
      await File(p.join(generation.path, baseName)).create();
      await erase();
      expect(await generation.exists(), isFalse);
      expect(logs.join(), contains('reason=invalid_receipt'));
    });

    test('an already empty generation is removed', () async {
      await erase();
      expect(await generation.exists(), isFalse);
    });
  });

  test('database erase removes all derived artifacts but keeps Guest', () async {
    final root = await Directory.systemTemp.createTemp('account-erase-test-');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final identity = LocalDataIdentity.authenticated('deleted-account');
    final other = LocalDataIdentity.authenticated('other-account');
    final baseName = 'chatapp.account.${identity.namespace}.sqlite';
    final accountArtifacts = <String>[
      baseName,
      '$baseName-wal',
      '$baseName-shm',
      '$baseName-journal',
      '$baseName.restore-staged-token',
      '$baseName.restore-rollback-token',
      '$baseName.restore-rollback-token-wal',
      '$baseName.snapshot-staging-token',
      'chatapp.legacy-guest.${identity.namespace}.snapshot.sqlite',
      'chatapp.legacy-guest.${identity.namespace}.snapshot.sqlite.snapshot-staging-token',
    ];
    for (final name in accountArtifacts) {
      await File(p.join(root.path, name)).writeAsString('account');
    }
    final guest = File(p.join(root.path, 'chatapp.sqlite'));
    final otherAccount = File(
      p.join(root.path, 'chatapp.account.${other.namespace}.sqlite'),
    );
    await guest.writeAsString('quarantined-guest');
    await otherAccount.writeAsString('other');

    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final unknown = File(
      p.join(root.path, 'set-aside', 'unknown', 'receipt.json'),
    );
    await unknown.create(recursive: true);
    await unknown.writeAsString('{');
    final archived = <File>[];
    final retained = <File>[];
    final owned = await Directory(
      p.join(root.path, 'set-aside', '2026-10-24T12-00-00-000Z'),
    ).create(recursive: true);
    Future<File> receipt(Directory folder, String database) => File(
      p.join(folder.path, 'receipt.json'),
    ).writeAsString(jsonEncode({'database': database}));
    await receipt(owned, baseName);
    await File(p.join(owned.path, baseName)).create();
    late File guestReceipt;
    for (final stamp in [
      '2026-10-25T12-00-00-000Z',
      '2026-10-26T12-00-00-000Z',
    ]) {
      final folder = await Directory(
        p.join(root.path, 'set-aside', stamp),
      ).create(recursive: true);
      if (stamp.startsWith('2026-10-25')) {
        archived.add(await receipt(folder, baseName));
      } else {
        guestReceipt = await receipt(folder, p.basename(guest.path));
      }
      for (final suffix in [
        '',
        '-wal',
        '-shm',
        '-journal',
        '.encryption-staging-wal',
        '.encryption-rollback',
      ]) {
        archived.add(
          await File(
            p.join(folder.path, '$baseName$suffix'),
          ).writeAsString('archived'),
        );
        for (final kept in [guest, otherAccount]) {
          retained.add(
            await File(
              p.join(folder.path, '${p.basename(kept.path)}$suffix'),
            ).writeAsString('retained'),
          );
        }
      }
    }
    var encryptionKeyDeleted = false;
    await eraseLocalDataAccountDatabaseArtifacts(
      identity,
      databaseFileResolver: (_) async => File(p.join(root.path, baseName)),
      encryptionKeyEraser: (erasedIdentity) async {
        expect(erasedIdentity, identity);
        encryptionKeyDeleted = true;
      },
    );

    for (final name in accountArtifacts) {
      expect(await File(p.join(root.path, name)).exists(), isFalse);
    }
    expect(await guest.readAsString(), 'quarantined-guest');
    expect(await otherAccount.readAsString(), 'other');
    expect(await owned.exists(), isFalse);
    expect(await unknown.readAsString(), '{');
    expect(logs.join(), contains('reason=invalid_receipt'));
    expect(
      jsonDecode(await guestReceipt.readAsString())['database'],
      p.basename(guest.path),
    );
    for (final file in archived) {
      expect(await file.exists(), isFalse);
    }
    for (final file in retained) {
      expect(await file.readAsString(), 'retained');
    }
    expect(encryptionKeyDeleted, isTrue);
  });

  group('cold start rereads the deletion intent before each step', () {
    final account = LocalDataIdentity.authenticated('intent-owner');
    final sent = LocalDataAccountErasureIntent(
      identity: account,
      capability: 'sent-capability',
    );
    late List<String> logs;

    setUp(() {
      logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
    });

    Iterable<String> recheckLines({required String step, String? state}) =>
        logs.where(
          (line) =>
              line.contains('event=storage.account_deletion_cutover.') &&
              line.contains('stage=intent_recheck') &&
              line.contains('step=$step') &&
              (state == null || line.contains('intentState=$state')),
        );

    Iterable<String> failedLines({
      required String step,
      required String state,
    }) => logs.where(
      (line) =>
          line.contains('event=storage.account_deletion_cutover.failed') &&
          line.contains('step=$step') &&
          line.contains('intentState=$state'),
    );

    test('cold start: an intent cleared during A\'s confirmed send still '
        'erases A, logs intentState absent, and reaches Guest', () async {
      final events = <String>[];
      final intent = _MemoryErasureIntent(sent, events);
      final process = _buildContainer(
        intent: intent,
        hooks: _FakePartitionHooks(events),
      );
      addTearDown(process.dispose);
      final requests = <LocalDataAccountErasureIntent>[];

      final resumed = await resumePendingLocalAccountErasure(
        process,
        deleteRemoteAccount: (value, {required bool retryHermesCleanup}) async {
          requests.add(value);
          intent.value = null;
        },
      );

      expect(resumed, const LocalDataIdentity.guest());
      expect(requests, [sent]);
      expect(events.where((e) => e == 'erase-active'), hasLength(1));
      expect(events.where((e) => e == 'erase-closed'), hasLength(1));
      expect(events, isNot(contains('clear-intent')));
      expect(intent.value, isNull);
      expect(process.read(localDataIdentityProvider).isGuest, isTrue);
      expect(recheckLines(step: 'remote_send', state: 'absent'), isNotEmpty);
      expect(logs.join('\n'), isNot(contains(account.userId!)));
    });

    for (final (name, replacement, state) in [
      (
        'A\'s capability replaced',
        LocalDataAccountErasureIntent(
          identity: account,
          capability: 'replacement-capability',
        ),
        'replaced',
      ),
      (
        'another account\'s intent written',
        LocalDataAccountErasureIntent(
          identity: LocalDataIdentity.authenticated('intent-other'),
          capability: 'other-capability',
        ),
        'other_account',
      ),
    ]) {
      test('cold start: $name during the confirmed send erases nothing and '
          'keeps the new intent', () async {
        final events = <String>[];
        final intent = _MemoryErasureIntent(sent, events);
        final process = _buildContainer(
          intent: intent,
          hooks: _FakePartitionHooks(events),
        );
        addTearDown(process.dispose);
        var sends = 0;

        final resumed = await resumePendingLocalAccountErasure(
          process,
          returnBlockedIdentity: true,
          deleteRemoteAccount: (_, {required bool retryHermesCleanup}) async {
            sends++;
            // Written raw: the production create refuses to replace.
            intent.value = replacement;
          },
        );

        expect(resumed, account);
        expect(sends, 1);
        expect(events, isNot(contains('erase-active')));
        expect(events, isNot(contains('erase-closed')));
        expect(events, isNot(contains('clear-intent')));
        expect(intent.value, replacement);
        expect(process.read(localDataIdentityProvider), account);
        expect(
          process.read(localDataPartitionControllerProvider).status,
          LocalDataPartitionStatus.error,
        );
        expect(failedLines(step: 'remote_send', state: state), isNotEmpty);
      });
    }

    test('cold start: the pin read fails once; Retry erases A with one '
        'server send', () async {
      final events = <String>[];
      final intent = _MemoryErasureIntent(sent, events);
      final process = _buildContainer(
        intent: intent,
        hooks: _FakePartitionHooks(events),
      );
      addTearDown(process.dispose);
      final replies = <LocalDataAccountErasureIntent>[];

      final resumed = await resumePendingLocalAccountErasure(
        process,
        returnBlockedIdentity: true,
        deleteRemoteAccount: (value, {required bool retryHermesCleanup}) async {
          replies.add(value);
          // The first read after this confirmed send is the pin read.
          intent.failNextReads = 1;
        },
      );

      expect(resumed, account);
      expect(events, isNot(contains('erase-active')));
      expect(intent.value, sent);
      expect(failedLines(step: 'remote_send', state: 'unreadable'), isNotEmpty);
      logs.clear();

      expect(
        await process
            .read(localDataPartitionControllerProvider.notifier)
            .retryFailedOperation(),
        isTrue,
      );
      expect(replies, [sent]);
      expect(events.where((e) => e == 'erase-active'), hasLength(1));
      expect(events.where((e) => e == 'erase-closed'), hasLength(1));
      expect(intent.value, isNull);
      expect(process.read(localDataIdentityProvider).isGuest, isTrue);
      // The Retry took the pin it missed, before any erase.
      expect(recheckLines(step: 'remote_send'), isNotEmpty);
    });

    test('cold start: the pin read fails once, then the capability is '
        'replaced before Retry; Retry erases nothing and keeps the new '
        'intent', () async {
      final events = <String>[];
      final intent = _MemoryErasureIntent(sent, events);
      final process = _buildContainer(
        intent: intent,
        hooks: _FakePartitionHooks(events),
      );
      addTearDown(process.dispose);
      var sends = 0;

      await resumePendingLocalAccountErasure(
        process,
        returnBlockedIdentity: true,
        deleteRemoteAccount: (_, {required bool retryHermesCleanup}) async {
          sends++;
          intent.failNextReads = 1;
        },
      );
      expect(events, isNot(contains('erase-active')));
      final replacement = LocalDataAccountErasureIntent(
        identity: account,
        capability: 'replacement-capability',
      );
      intent.value = replacement;

      expect(
        await process
            .read(localDataPartitionControllerProvider.notifier)
            .retryFailedOperation(),
        isTrue,
      );
      expect(sends, 1);
      expect(events, isNot(contains('erase-active')));
      expect(events, isNot(contains('erase-closed')));
      expect(intent.value, replacement);
      expect(process.read(localDataIdentityProvider), account);
      expect(failedLines(step: 'remote_send', state: 'replaced'), isNotEmpty);
    });

    test('cold start: a timed-out send pins nothing and erases nothing; '
        'Retry sends the same intent', () async {
      final events = <String>[];
      final intent = _MemoryErasureIntent(sent, events);
      final process = _buildContainer(
        intent: intent,
        hooks: _FakePartitionHooks(events),
      );
      addTearDown(process.dispose);
      final requests = <LocalDataAccountErasureIntent>[];

      final resumed = await resumePendingLocalAccountErasure(
        process,
        returnBlockedIdentity: true,
        deleteRemoteAccount: (value, {required bool retryHermesCleanup}) async {
          requests.add(value);
          if (requests.length == 1) throw TimeoutException('synthetic');
        },
      );

      expect(resumed, account);
      expect(requests, [sent]);
      expect(events, isNot(contains('erase-active')));
      expect(intent.value, sent);
      expect(recheckLines(step: 'remote_send'), isEmpty);

      expect(
        await process
            .read(localDataPartitionControllerProvider.notifier)
            .retryFailedOperation(),
        isTrue,
      );
      expect(requests, [sent, sent]);
      expect(events.where((e) => e == 'erase-active'), hasLength(1));
      expect(intent.value, isNull);
      expect(process.read(localDataIdentityProvider).isGuest, isTrue);
    });

    test('cold start: an intent cleared before the first send sends '
        'nothing, and the next Retry admits the restored account', () async {
      final events = <String>[];
      late final _MemoryErasureIntent intent;
      intent = _MemoryErasureIntent(sent, events);
      final process = _buildContainer(
        intent: intent,
        hooks: _FakePartitionHooks(
          events,
          // After startup's own intent read, before the send.
          onQuiesceSync: () => intent.value = null,
        ),
      );
      addTearDown(process.dispose);
      var sends = 0;
      final owner = createStartupAccountRecovery(
        process,
        deleteRemoteAccount: (_, {required bool retryHermesCleanup}) async {
          sends++;
        },
      );
      addTearDown(owner.dispose);

      await owner.retry();
      expect(sends, 0);
      expect(events, contains('quiesce-sync'));
      expect(events, isNot(contains('erase-active')));
      expect(events, isNot(contains('erase-closed')));
      expect(owner.isReady, isFalse);
      expect(failedLines(step: 'pre_send', state: 'absent'), isNotEmpty);

      await owner.retry();
      expect(owner.isReady, isTrue);
      expect(sends, 0);
      final partition = await process
          .read(localDataPartitionControllerProvider.notifier)
          .finishStartupRecovery(account, isCurrent: () => true);
      expect(partition.isReady, isTrue);
      expect(partition.activeIdentity, account);
      expect(
        process.read(localDataPartitionControllerProvider).activeIdentity,
        account,
      );
      process
          .read(localDataWorkAdmissionBarrierProvider)
          .acquire(account)
          .release();
      expect(events, isNot(contains('erase-active')));
    });

    test('cold start: attempt 1 fails before the send, then the intent is '
        'cleared; Retry sends nothing, and the next Retry admits the '
        'restored account', () async {
      final events = <String>[];
      late final _MemoryErasureIntent intent;
      intent = _MemoryErasureIntent(sent, events);
      var armed = false;
      final process = _buildContainer(
        intent: intent,
        hooks: _FakePartitionHooks(
          events,
          // Once: after startup's own intent read, fail the pre-send read.
          onQuiesceSync: () {
            if (armed) return;
            armed = true;
            intent.failNextReads = 1;
          },
        ),
      );
      addTearDown(process.dispose);
      var sends = 0;
      final owner = createStartupAccountRecovery(
        process,
        deleteRemoteAccount: (_, {required bool retryHermesCleanup}) async {
          sends++;
        },
      );
      addTearDown(owner.dispose);

      await owner.retry();
      expect(sends, 0);
      expect(owner.isReady, isFalse);
      expect(intent.value, sent);
      expect(failedLines(step: 'pre_send', state: 'unreadable'), isNotEmpty);

      intent.value = null;
      logs.clear();
      await owner.retry();
      expect(sends, 0);
      expect(owner.isReady, isFalse);
      expect(failedLines(step: 'pre_send', state: 'absent'), isNotEmpty);

      await owner.retry();
      expect(owner.isReady, isTrue);
      expect(sends, 0);
      final partition = await process
          .read(localDataPartitionControllerProvider.notifier)
          .finishStartupRecovery(account, isCurrent: () => true);
      expect(partition.isReady, isTrue);
      expect(partition.activeIdentity, account);
      process
          .read(localDataWorkAdmissionBarrierProvider)
          .acquire(account)
          .release();
      expect(events, isNot(contains('erase-active')));
      expect(events, isNot(contains('erase-closed')));
    });

    for (final (name, firstReply) in [
      (
        'a pending reply',
        const RemoteAccountDeletionPending(retryDelay: Duration(days: 1)),
      ),
      ('a timed-out send', TimeoutException('synthetic')),
    ]) {
      test('cold start: an intent cleared after $name keeps sending the same '
          'intent, logs absent, and erases A once completed', () async {
        final events = <String>[];
        final intent = _MemoryErasureIntent(sent, events);
        final process = _buildContainer(
          intent: intent,
          hooks: _FakePartitionHooks(events),
        );
        addTearDown(process.dispose);
        final requests = <LocalDataAccountErasureIntent>[];

        final resumed = await resumePendingLocalAccountErasure(
          process,
          returnBlockedIdentity: true,
          deleteRemoteAccount:
              (value, {required bool retryHermesCleanup}) async {
                requests.add(value);
                if (requests.length == 1) {
                  intent.value = null;
                  throw firstReply;
                }
              },
        );
        expect(resumed, account);
        expect(events, isNot(contains('erase-active')));

        expect(
          await process
              .read(localDataPartitionControllerProvider.notifier)
              .retryFailedOperation(),
          isTrue,
        );
        expect(requests, [sent, sent]);
        expect(events.where((e) => e == 'erase-active'), hasLength(1));
        expect(events.where((e) => e == 'erase-closed'), hasLength(1));
        expect(process.read(localDataIdentityProvider).isGuest, isTrue);
        // The Retry's pre-send reread saw the absent record and still sent.
        expect(recheckLines(step: 'pre_send', state: 'absent'), isNotEmpty);
      });
    }
  });
}
