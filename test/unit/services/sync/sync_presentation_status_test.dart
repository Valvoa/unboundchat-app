// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/sync/sync_service.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';
import 'package:unboundchat/services/sync/sync_unlock_state.dart';
import '../../../helpers/deployment_fixtures.dart';
import '../../../helpers/test_database.dart';
import '../../../helpers/test_data_builders.dart';

void main() {
  setUp(() {
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
  });
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);
  for (final network in [NetworkStatus.online, NetworkStatus.offline]) {
    for (final local in [0, 2]) {
      test(
        'server cleanup stays out of unloaded queue count: $network/$local',
        () {
          final container = ProviderContainer(
            overrides: [
              networkStatusProvider.overrideWithValue(network),
              syncUnlockStateProvider.overrideWithValue(
                const SyncUnlockState.ready(),
              ),
              isSyncInProgressProvider.overrideWithValue(false),
              pendingSyncCountProvider.overrideWithValue(const AsyncLoading()),
              syncStatusProvider.overrideWithValue(
                AsyncData(
                  SyncStatus(
                    state: SyncState.idle,
                    pendingChanges: local + 7,
                    remainingWork: SyncRemainingWork(
                      localChanges: local,
                      serverCleanup: 7,
                    ),
                  ),
                ),
              ),
            ],
          );
          addTearDown(container.dispose);
          expect(
            container
                .read(syncPresentationStatusProvider)
                .value!
                .pendingChanges,
            local,
          );
        },
      );
    }
  }
  for (final (unlock, network, expected) in [
    (
      const SyncUnlockState.notApplicable(
        SyncUnlockNotApplicableReason.syncDisabled,
      ),
      NetworkStatus.offline,
      SyncState.disabled,
    ),
    (
      const SyncUnlockState.unlockRequired(SyncUnlockReason.keyMaterialAbsent),
      NetworkStatus.offline,
      SyncState.disabled,
    ),
    (
      const SyncUnlockState.setupRequired(),
      NetworkStatus.offline,
      SyncState.disabled,
    ),
    (
      const SyncUnlockState.unverified(),
      NetworkStatus.online,
      SyncState.disabled,
    ),
    (
      const SyncUnlockState.unverified(),
      NetworkStatus.offline,
      SyncState.offline,
    ),
  ]) {
    test('presentation preserves ${unlock.status} with $network', () {
      final container = ProviderContainer(
        overrides: [
          networkStatusProvider.overrideWithValue(network),
          syncUnlockStateProvider.overrideWithValue(unlock),
          isSyncInProgressProvider.overrideWithValue(false),
          pendingSyncCountProvider.overrideWithValue(const AsyncData(0)),
          syncStatusProvider.overrideWithValue(
            AsyncData(
              SyncStatus(
                state: SyncState.idle,
                reason: SyncStatusReason.complete,
              ),
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      expect(
        container.read(syncPresentationStatusProvider).value!.state,
        expected,
      );
      expect(container.read(syncUnlockStateProvider).isReady, isFalse);
    });
  }
  test('disconnect overrides a completed cycle; reconnect restores it', () {
    var network = NetworkStatus.online;
    final container = ProviderContainer(
      overrides: [
        networkStatusProvider.overrideWith((_) => network),
        syncUnlockStateProvider.overrideWithValue(
          const SyncUnlockState.ready(),
        ),
        isSyncInProgressProvider.overrideWithValue(false),
        pendingSyncCountProvider.overrideWithValue(const AsyncData(2)),
        syncStatusProvider.overrideWithValue(
          AsyncData(
            SyncStatus(
              state: SyncState.idle,
              reason: SyncStatusReason.complete,
            ),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    container.listen(syncPresentationStatusProvider, (_, _) {});
    expect(
      container.read(syncPresentationStatusProvider).value!.state,
      SyncState.idle,
    );
    network = NetworkStatus.offline;
    container.invalidate(networkStatusProvider);
    expect(
      container.read(syncPresentationStatusProvider).value!.state,
      SyncState.offline,
    );
    expect(
      container.read(syncPresentationStatusProvider).value!.pendingChanges,
      2,
    );
    network = NetworkStatus.online;
    container.invalidate(networkStatusProvider);
    expect(
      container.read(syncPresentationStatusProvider).value!.state,
      SyncState.idle,
    );
  });

  test('live local writes replace a stale completed pending count', () async {
    final db = createTestDatabase();
    final container = ProviderContainer(
      overrides: [
        networkStatusProvider.overrideWithValue(NetworkStatus.online),
        syncUnlockStateProvider.overrideWithValue(
          const SyncUnlockState.ready(),
        ),
        databaseProvider.overrideWithValue(db),
        isSyncInProgressProvider.overrideWithValue(false),
        syncStatusProvider.overrideWithValue(
          AsyncData(
            SyncStatus(
              state: SyncState.idle,
              reason: SyncStatusReason.complete,
              lastSyncTime: DateTime.utc(2026),
            ),
          ),
        ),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await db.close();
    });
    final changed = Completer<void>();
    container.listen(syncPresentationStatusProvider, (previous, next) {
      if (next.value?.pendingChanges == 2 && !changed.isCompleted) {
        changed.complete();
      }
    }, fireImmediately: true);
    await container.read(pendingSyncCountProvider.future);
    for (final id in [1, 2]) {
      await insertTestSyncQueueItem(db, entityType: 'folder', entityId: id);
    }
    await container.pump();
    await changed.future.timeout(const Duration(seconds: 5));
    expect(
      container.read(syncPresentationStatusProvider).value!.pendingChanges,
      2,
    );
  });
}
