// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/byoc/data/byoc_setup_providers.dart';
import 'package:unboundchat/features/byoc/domain/byoc_setup.dart';
import 'package:unboundchat/services/local_data/riverpod_local_data_partition_hooks.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';

import 'fixtures.dart';
import '../../../helpers/recording_browser_profile_engine.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';

void main() {
  for (final mode in ['sign_out', 'deletion', 'disposed_deletion']) {
    testWidgets('$mode times out without wiping and can retry the old write', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      final fixture = SetupFixture();
      final storage = _SlowStorage();
      final logs = <String>[];
      final steps = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final container = ProviderContainer(
        overrides: [
          agentBrowserSessionEngineProvider.overrideWithValue(
            RecordingBrowserProfileEngine(),
          ),
          byocSetupBindingsProvider.overrideWithValue(
            ByocSetupBindings(
              store: fixture.store,
              reachability: fixture.reachability,
              bootstrap: (_, _) async => '#cloud-config',
            ),
          ),
          secureStorageProvider.overrideWithValue(storage),
          localDataIdentityPersistenceProvider.overrideWithValue(
            _IdentityPersistence(),
          ),
          localDataPartitionHooksProvider.overrideWith(
            (ref) => _PartitionHooks(
              RiverpodLocalDataPartitionHooks(ref).quiesceSyncIfActive,
              storage,
              steps,
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      final identity = LocalDataIdentity.authenticated('account-a');
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(identity);
      final setup = container.read(byocSetupControllerProvider);
      setup.clients[CloudChoice.hetzner] = fixture.cloud;
      await setup.initialize();
      setup.choose(CloudChoice.hetzner);
      final save = setup.validateToken('test-token', remember: true);
      await storage.started.future;
      addTearDown(() {
        if (!storage.release.isCompleted) storage.release.complete();
      });
      if (mode == 'disposed_deletion') {
        container.invalidate(byocSetupControllerProvider);
        await tester.pump();
      }
      final partition = container.read(
        localDataPartitionControllerProvider.notifier,
      );
      LocalDataPartitionState? result;
      final cleanup = mode == 'sign_out'
          ? partition.switchTo(const LocalDataIdentity.guest())
          : partition.deleteActiveAccountAndSwitchToGuest(
              expectedIdentity: identity,
              deleteRemoteAccount: () async => steps.add('remote-delete'),
              clearAuthStorage: () async => steps.add('clear-auth'),
              finalizeDeletion: () async => steps.add('finalize'),
            );
      unawaited(cleanup.then((value) => result = value));
      await tester.pump();
      await tester.pump(const Duration(seconds: 29));
      expect(result, isNull);
      await tester.pump(const Duration(seconds: 1));
      expect(result?.status, LocalDataPartitionStatus.error);
      expect(result?.errorCode, AppErrorCode.providerTimeout);
      expect(steps, isEmpty);
      expect(storage.values, {'old-key': 'old-value'});
      expect(
        logs.any(
          (line) =>
              line.contains('operation=byoc_retire') &&
              line.contains('timed_out') &&
              line.contains('retryable=true') &&
              line.contains('errorType=') &&
              line.contains('errorCode=byoc_unknown'),
        ),
        isTrue,
      );

      // A retry must still join this same write, even after provider disposal.
      bool? retried;
      unawaited(partition.retryFailedOperation().then((v) => retried = v));
      await tester.pump();
      expect(retried, isNull);
      expect(steps, isEmpty);
      storage.release.complete();
      await tester.pump();
      await save;
      expect(retried, isTrue);
      expect(
        container.read(localDataPartitionControllerProvider).isReady,
        isTrue,
      );
      if (mode != 'sign_out') {
        expect(storage.values, isEmpty);
        expect(steps.first, 'remote-delete');
        expect(steps, containsAll(['clear-auth', 'wipe', 'finalize']));
      } else {
        expect(storage.values.containsKey('byoc_hetzner_token'), isTrue);
      }
      expect(
        logs.any((l) => l.contains('byoc_retire') && l.contains('state=ok')),
        isTrue,
      );
      expect(logs.join(), isNot(contains('test-token')));
      expect(logs.join(), isNot(contains('old-value')));
    });
  }

  for (final mode in ['sign_out', 'deletion', 'disposed_deletion']) {
    test('$mode joins a slow token save before storage cleanup', () async {
      final fixture = SetupFixture();
      final storage = _SlowStorage();
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final container = ProviderContainer(
        overrides: [
          agentBrowserSessionEngineProvider.overrideWithValue(
            RecordingBrowserProfileEngine(),
          ),
          byocSetupBindingsProvider.overrideWithValue(
            ByocSetupBindings(
              store: fixture.store,
              reachability: fixture.reachability,
              bootstrap: (_, _) async => '#cloud-config',
            ),
          ),
          secureStorageProvider.overrideWithValue(storage),
          localDataPartitionHooksProvider.overrideWith(
            RiverpodLocalDataPartitionHooks.new,
          ),
        ],
      );
      addTearDown(container.dispose);
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(LocalDataIdentity.authenticated('account-a'));
      final controller = container.read(byocSetupControllerProvider);
      controller.clients[CloudChoice.hetzner] = fixture.cloud;
      await controller.initialize();
      controller.choose(CloudChoice.hetzner);
      final save = controller.validateToken('test-token', remember: true);
      await storage.started.future;
      if (mode == 'disposed_deletion') {
        container.invalidate(byocSetupControllerProvider);
        await container.pump();
      }
      var cleaned = false;
      final cleanup = () async {
        await container
            .read(localDataPartitionHooksProvider)
            .quiesceSyncIfActive();
        if (mode != 'sign_out') await storage.deleteAccountNamespace();
        cleaned = true;
      }();
      await Future<void>.delayed(Duration.zero);
      final waited = !cleaned;
      storage.release.complete();
      await save;
      await cleanup;
      expect(
        waited,
        isTrue,
        reason: 'Cleanup must join the real storage write',
      );
      expect(
        storage.values.containsKey('byoc_hetzner_token'),
        mode == 'sign_out',
      );
      if (mode != 'sign_out') expect(storage.values, isEmpty);
      await controller.validateToken('late-token', remember: true);
      await chooseFixtureModel(controller);
      container.invalidate(byocSetupControllerProvider);
      final replacement = container.read(byocSetupControllerProvider);
      replacement.clients[CloudChoice.hetzner] = fixture.cloud;
      await replacement.initialize();
      await replacement.validateToken('late-token', remember: true);
      await chooseFixtureModel(replacement);
      expect(storage.writes, 1);
      expect(
        logs.any(
          (l) => l.contains('byoc_token') && l.contains('state=blocked'),
        ),
        isTrue,
      );
      expect(
        logs.any((l) => l.contains('byoc_retire') && l.contains('state=ok')),
        isTrue,
      );
      expect(logs.join(), isNot(contains('test-token')));
    });
  }
}

class _IdentityPersistence implements LocalDataIdentityPersistence {
  @override
  Future<LocalDataIdentity> read() async => const LocalDataIdentity.guest();
  @override
  Future<void> write(LocalDataIdentity identity) async {}
}

class _PartitionHooks implements LocalDataPartitionHooks {
  _PartitionHooks(this.quiesce, this.storage, this.steps);
  final Future<void> Function() quiesce;
  final _SlowStorage storage;
  final List<String> steps;
  @override
  Future<void> quiesceSyncIfActive() => quiesce();
  @override
  Future<void> cancelAgentRunsIfActive() async {}
  @override
  Future<void> cancelChatStreamingIfActive() async {}
  @override
  Future<void> quiesceBackupsIfActive() async {}
  @override
  Future<void> closeDatabaseIfActive() async => steps.add('close');
  @override
  Future<void> eraseActiveAccountData(LocalDataIdentity identity) async {
    steps.add('wipe');
    await storage.deleteAccountNamespace();
  }

  @override
  Future<void> eraseClosedAccountDatabase(LocalDataIdentity identity) async =>
      steps.add('erase-closed');
  @override
  Future<void> invalidateAndRebuild(LocalDataIdentity identity) async =>
      steps.add('rebuild');
}

class _SlowStorage extends SecureStorageService {
  final started = Completer<void>();
  final release = Completer<void>();
  final values = <String, String>{'old-key': 'old-value'};
  var writes = 0;

  @override
  Future<void> write(String key, String value) async {
    // Model Windows' read-modify-write of the complete secure-storage map.
    final snapshot = {...values, key: value};
    writes++;
    started.complete();
    await release.future;
    values
      ..clear()
      ..addAll(snapshot);
  }

  @override
  Future<void> deleteAccountNamespace() async => values.clear();
}
