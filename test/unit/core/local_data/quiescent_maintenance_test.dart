// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:shared_preferences/shared_preferences.dart';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:drift/drift.dart' show Value;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/features/settings/presentation/providers/stats_provider.dart';
import '../../../helpers/test_database.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/local_data/partition_write_admission.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';

import '../../../helpers/recording_browser_profile_engine.dart';

final class _Persistence implements LocalDataIdentityPersistence {
  LocalDataIdentity identity = const LocalDataIdentity.guest();
  @override
  Future<LocalDataIdentity> read() async => identity;
  @override
  Future<void> write(LocalDataIdentity value) async => identity = value;
}

final class _Confirmation implements LocalDataSyncConfirmationPersistence {
  @override
  Future<void> clear(LocalDataIdentity identity) async {}
  @override
  Future<bool> isRequired(LocalDataIdentity identity) async => false;
  @override
  Future<void> setRequired(LocalDataIdentity identity) async {}
}

final class _Hooks implements LocalDataPartitionHooks {
  final events = <String>[];
  Future<void> Function(LocalDataIdentity)? rebuild;
  @override
  Future<void> cancelChatStreamingIfActive() async => events.add('chat');
  @override
  Future<void> cancelAgentRunsIfActive() async => events.add('agents');
  @override
  Future<void> quiesceBackupsIfActive() async => events.add('backups');
  @override
  Future<void> quiesceSyncIfActive() async => events.add('sync');
  @override
  Future<void> closeDatabaseIfActive() async => events.add('close');
  @override
  Future<void> invalidateAndRebuild(LocalDataIdentity identity) async {
    events.add('rebuild');
    await rebuild?.call(identity);
  }

  @override
  Future<void> eraseActiveAccountData(LocalDataIdentity identity) async =>
      events.add('erase-active');
  @override
  Future<void> eraseClosedAccountDatabase(LocalDataIdentity identity) async =>
      events.add('erase-closed');
}

ProviderContainer _container(_Hooks hooks, {AppDatabase? database}) =>
    ProviderContainer(
      overrides: [
        agentBrowserSessionServiceProvider.overrideWithValue(
          AgentBrowserSessionService(engine: RecordingBrowserProfileEngine()),
        ),
        if (database != null) databaseProvider.overrideWithValue(database),
        localDataIdentityPersistenceProvider.overrideWithValue(_Persistence()),
        localDataSyncConfirmationPersistenceProvider.overrideWithValue(
          _Confirmation(),
        ),
        localDataPartitionHooksProvider.overrideWithValue(hooks),
      ],
    );

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));
  test(
    'stats reset drains writers, fences newcomers, and survives repository rebuild',
    () async {
      final database = createTestDatabase();
      final hooks = _Hooks();
      final container = _container(hooks, database: database);
      addTearDown(() async {
        container.dispose();
        await database.close();
      });
      final repository = container.read(statsRepositoryProvider);
      final barrier = container.read(localDataWorkAdmissionBarrierProvider);
      final writer = PartitionWriteAdmission(
        identity: const LocalDataIdentity.guest(),
        barrier: barrier,
      );
      final entered = Completer<void>();
      final held = Completer<void>();
      final write = writer.run(() async {
        entered.complete();
        await held.future;
        await database
            .into(database.conversations)
            .insert(
              ConversationsCompanion.insert(
                title: 'drained writer',
                syncId: const Value('reset-drained'),
              ),
            );
      });
      await entered.future;
      hooks.rebuild = (_) async {
        expect(
          (await database.select(database.conversations).get())
              .single
              .isDeleted,
          isTrue,
        );
        container.invalidate(statsRepositoryProvider);
        expect(
          container.read(statsRepositoryProvider),
          isNot(same(repository)),
        );
      };
      final reset = repository.clearAllData();
      try {
        await Future<void>.delayed(Duration.zero);
        expect(await database.select(database.conversations).get(), isEmpty);
        await expectLater(
          writer.run(() async {}),
          throwsA(isA<LocalDataWorkAdmissionException>()),
        );
        held.complete();
        await write;
        await reset;
        expect(hooks.events, [
          'chat',
          'agents',
          'backups',
          'sync',
          'close',
          'rebuild',
        ]);
        expect(
          (await database.select(database.syncQueue).get()).single.syncId,
          'reset-drained',
        );
        expect(await repository.getTotalConversations(), 0);
      } finally {
        if (!held.isCompleted) held.complete();
        await write;
        await reset;
      }
    },
  );

  test(
    'maintenance drains admitted nested writes and exports before commit',
    () async {
      final hooks = _Hooks();
      final container = _container(hooks);
      addTearDown(container.dispose);
      const identity = LocalDataIdentity.guest();
      final controller = container.read(
        localDataPartitionControllerProvider.notifier,
      );
      final barrier = container.read(localDataWorkAdmissionBarrierProvider);
      final writer = PartitionWriteAdmission(
        identity: identity,
        barrier: barrier,
      );
      final entered = Completer<void>();
      final held = Completer<void>();
      final write = writer.run(() async {
        entered.complete();
        await held.future;
        // Closing prevents new writers, but this already registered operation
        // can finish its nested transaction without reacquiring admission.
        await writer.run(() async => hooks.events.add('write-finished'));
      });
      await entered.future;
      final export = container
          .read(localDataExportOperationBarrierProvider)
          .begin();
      var mutated = false;
      final maintenance = controller.runQuiescentMaintenance(
        expectedIdentity: identity,
        isCurrent: () => true,
        mutate: () async {
          mutated = true;
          hooks.events.add('mutate');
        },
        finalize: () async {
          expect(isQuiescentMaintenanceOwned(identity), isTrue);
          hooks.events.add('finalize');
        },
      );
      try {
        await Future<void>.delayed(Duration.zero);
        expect(mutated, isFalse);
        await expectLater(
          writer.run(() async {}),
          throwsA(isA<LocalDataWorkAdmissionException>()),
        );
        held.complete();
        await write;
        await Future<void>.delayed(Duration.zero);
        expect(mutated, isFalse);
        export.release();
        final result = await maintenance;
        expect(result.success, isTrue);
        expect(result.committed, isTrue);
        expect(result.rebuilt, isTrue);
        expect(hooks.events, [
          'write-finished',
          'chat',
          'agents',
          'backups',
          'sync',
          'mutate',
          'close',
          'rebuild',
          'finalize',
        ]);
        expect(isQuiescentMaintenanceOwned(identity), isFalse);
        await expectLater(
          writer.run(() async {}),
          throwsA(isA<LocalDataWorkAdmissionException>()),
        );
      } finally {
        if (!held.isCompleted) held.complete();
        export.release();
        await write;
        await maintenance;
      }
    },
  );

  test(
    'committed cleanup failure stays closed and retry never repeats mutation',
    () async {
      final hooks = _Hooks();
      final container = _container(hooks);
      addTearDown(container.dispose);
      const identity = LocalDataIdentity.guest();
      final controller = container.read(
        localDataPartitionControllerProvider.notifier,
      );
      var mutations = 0;
      var cleanups = 0;
      final result = await controller.runQuiescentMaintenance(
        expectedIdentity: identity,
        isCurrent: () => true,
        mutate: () async => mutations++,
        finalize: () async {
          if (++cleanups == 1) throw StateError('fixture cleanup refusal');
        },
      );
      expect(result.success, isFalse);
      expect(result.committed, isTrue);
      expect(result.rebuilt, isTrue);
      expect(
        container.read(localDataPartitionControllerProvider).status,
        LocalDataPartitionStatus.error,
      );
      expect(
        () => container
            .read(localDataWorkAdmissionBarrierProvider)
            .acquire(identity),
        throwsA(isA<LocalDataWorkAdmissionException>()),
      );
      expect(await controller.retryFailedOperation(), isTrue);
      expect(mutations, 1);
      expect(cleanups, 2);
      expect(hooks.events.where((event) => event == 'close'), hasLength(1));
      expect(
        container.read(localDataPartitionControllerProvider).isReady,
        isTrue,
      );
    },
  );

  test(
    'stale authority after actual commit never opens admission or calls finalizer',
    () async {
      final container = _container(_Hooks());
      addTearDown(container.dispose);
      var current = true;
      var finalized = false;
      final result = await container
          .read(localDataPartitionControllerProvider.notifier)
          .runQuiescentMaintenance(
            expectedIdentity: const LocalDataIdentity.guest(),
            isCurrent: () => current,
            mutate: () async => current = false,
            finalize: () async => finalized = true,
          );
      expect(result.success, isFalse);
      expect(result.committed, isTrue);
      expect(result.rebuilt, isFalse);
      expect(finalized, isFalse);
      expect(
        container.read(localDataPartitionControllerProvider).isReady,
        isFalse,
      );
    },
  );

  test(
    'switching to pending account grants recovery only during drained target rebuild',
    () async {
      final hooks = _Hooks();
      final container = _container(hooks);
      addTearDown(container.dispose);
      final target = LocalDataIdentity.authenticated('pending-reset-fixture');
      final entered = Completer<void>();
      final release = Completer<void>();
      hooks.rebuild = (identity) async {
        expect(identity, target);
        expect(isQuiescentMaintenanceOwned(target), isTrue);
        expect(
          container.read(localDataPartitionControllerProvider).isReady,
          isFalse,
        );
        entered.complete();
        await release.future;
      };
      final switching = container
          .read(localDataPartitionControllerProvider.notifier)
          .switchTo(target);
      try {
        await entered.future;
        expect(isQuiescentMaintenanceOwned(target), isFalse);
        expect(
          () => container
              .read(localDataWorkAdmissionBarrierProvider)
              .acquire(target),
          throwsA(isA<LocalDataWorkAdmissionException>()),
        );
        release.complete();
        expect((await switching).isReady, isTrue);
      } finally {
        if (!release.isCompleted) release.complete();
        await switching;
      }
    },
  );
}
