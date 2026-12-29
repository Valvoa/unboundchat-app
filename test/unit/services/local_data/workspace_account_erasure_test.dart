// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import '../../../helpers/recording_browser_profile_engine.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/services/local_data/riverpod_local_data_partition_hooks.dart';

final class _ErasurePaths extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _ErasurePaths(this.path);
  final String path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
  @override
  Future<String?> getApplicationDocumentsPath() async => path;
  @override
  Future<String?> getTemporaryPath() async => p.join(path, 'temp');
}

final class _ErasurePersistence implements LocalDataIdentityPersistence {
  _ErasurePersistence(this.identity);
  LocalDataIdentity identity;
  @override
  Future<LocalDataIdentity> read() async => identity;
  @override
  Future<void> write(LocalDataIdentity next) async => identity = next;
}

final class _ErasureHooks implements LocalDataPartitionHooks {
  _ErasureHooks(this.directory);
  final Directory directory;
  bool fail = true;
  @override
  Future<void> cancelChatStreamingIfActive() async {}
  @override
  Future<void> cancelAgentRunsIfActive() async {}
  @override
  Future<void> quiesceBackupsIfActive() async {}
  @override
  Future<void> quiesceSyncIfActive() async {}
  @override
  Future<void> closeDatabaseIfActive() async {}
  @override
  Future<void> eraseClosedAccountDatabase(LocalDataIdentity identity) async {}
  @override
  Future<void> invalidateAndRebuild(LocalDataIdentity identity) async {}
  @override
  Future<void> eraseActiveAccountData(LocalDataIdentity identity) async {
    if (fail) {
      throw const FileSystemException('synthetic workspace erase failure');
    }
    await eraseLocalDataAccountDirectories(
      identity,
      ownedDirectories: [directory],
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory appRoot;
  late PathProviderPlatform original;
  final account = LocalDataIdentity.authenticated('erased-user');
  final other = LocalDataIdentity.authenticated('retained-user');
  const fileUuid = '11111111-1111-4111-8111-111111111111';

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    appRoot = await Directory.systemTemp.createTemp('workspace-erasure-test-');
    original = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _ErasurePaths(appRoot.path);
    AppDirectories.clearCache();
  });
  tearDown(() async {
    AppDirectories.clearCache();
    PathProviderPlatform.instance = original;
    if (await appRoot.exists()) await appRoot.delete(recursive: true);
  });

  test(
    'default erasure removes current/history/orphan/temp account bytes',
    () async {
      final admission = LocalDataWorkAdmissionBarrier(account);
      final storage = await WorkspaceStoragePaths.forIdentity(
        account,
        admission: admission,
      );
      await storage.writeAtomic(fileUuid, 1, Uint8List.fromList([1]));
      await storage.writeAtomic(fileUuid, 2, Uint8List.fromList([2]));
      await storage.writeUnique(fileUuid, Uint8List.fromList([3]));
      await File(
        '${storage.pathFor(fileUuid, 3)}.interrupted.tmp',
      ).writeAsString('temp');
      final others = [
        (await WorkspaceStoragePaths.forIdentity(other)).root,
        (await WorkspaceStoragePaths.forIdentity(
          const LocalDataIdentity.guest(),
        )).root,
      ];
      for (final root in others) {
        await root.create(recursive: true);
        await File(
          p.join(root.path, 'retained.blob'),
        ).writeAsString('retained');
      }
      await admission.closeAndWait();
      await eraseLocalDataAccountDirectories(account);
      expect(await storage.root.exists(), isFalse);
      for (final root in others) {
        expect(
          await File(p.join(root.path, 'retained.blob')).readAsString(),
          'retained',
        );
      }
      expect(storage.root.path, endsWith(account.namespace!));
    },
  );

  test(
    'cutover drains admitted writes before erasure and denies stale writes',
    () async {
      final admission = LocalDataWorkAdmissionBarrier(account);
      final storage = await WorkspaceStoragePaths.forIdentity(
        account,
        admission: admission,
      );
      final entered = Completer<void>();
      final allowWrite = Completer<void>();
      final writer = storage.runAdmitted(() async {
        entered.complete();
        await allowWrite.future;
        return storage.writeAtomic(fileUuid, 1, Uint8List.fromList([1]));
      });
      await entered.future;
      var erased = false;
      final deletion = admission.closeAndWait().then((_) async {
        await eraseLocalDataAccountDirectories(
          account,
          ownedDirectories: [storage.root],
        );
        erased = true;
      });
      await Future<void>.delayed(Duration.zero);
      expect(erased, isFalse);
      await expectLater(
        storage.writeUnique(fileUuid, Uint8List.fromList([2])),
        throwsA(isA<LocalDataWorkAdmissionException>()),
      );
      allowWrite.complete();
      await writer;
      await deletion;
      admission.open(other);
      await admission.closeAndWait();
      admission.open(account);
      await expectLater(
        storage.writeAtomic(fileUuid, 2, Uint8List.fromList([3])),
        throwsA(isA<LocalDataWorkAdmissionException>()),
      );
      expect(await storage.root.exists(), isFalse);
    },
  );

  test(
    'already admitted child retains erase barrier after parent settles',
    () async {
      final admission = LocalDataWorkAdmissionBarrier(account);
      final storage = await WorkspaceStoragePaths.forIdentity(
        account,
        admission: admission,
      );
      final childEntered = Completer<void>();
      final releaseChild = Completer<void>();
      final releaseEscapedParent = Completer<void>();
      late Future<void> child;
      late Future<String> escapedParent;
      var rowCommitted = false;
      await storage.runAdmitted(() async {
        child = storage.runAdmitted(() async {
          childEntered.complete();
          await releaseChild.future;
          await storage.writeAtomic(fileUuid, 1, Uint8List.fromList([1]));
          rowCommitted = true;
        });
        escapedParent = releaseEscapedParent.future.then(
          (_) => storage.writeUnique(fileUuid, Uint8List.fromList([2])),
        );
        await childEntered.future;
      });
      // The child remains admitted, but the parent's own token is closed even
      // while its sibling holds the shared lease and admission is still open.
      final parentAssertion = expectLater(
        escapedParent,
        throwsA(isA<LocalDataWorkAdmissionException>()),
      );
      releaseEscapedParent.complete();
      await parentAssertion;
      var erased = false;
      final deletion = admission.closeAndWait().then((_) async {
        expect(rowCommitted, isTrue);
        await eraseLocalDataAccountDirectories(
          account,
          ownedDirectories: [storage.root],
        );
        erased = true;
      });
      await Future<void>.delayed(Duration.zero);
      expect(erased, isFalse);
      releaseChild.complete();
      await child;
      await deletion;
      expect(erased, isTrue);
      expect(await storage.root.exists(), isFalse);
    },
  );

  test(
    'unawaited descendants cannot reuse a released admission scope',
    () async {
      final admission = LocalDataWorkAdmissionBarrier(account);
      final storage = await WorkspaceStoragePaths.forIdentity(
        account,
        admission: admission,
      );
      final allowChild = Completer<void>();
      late Future<String> child;
      await storage.runAdmitted(() async {
        child = allowChild.future.then(
          (_) => storage.writeUnique(fileUuid, Uint8List(1)),
        );
      });
      await admission.closeAndWait();
      final assertion = expectLater(
        child,
        throwsA(isA<LocalDataWorkAdmissionException>()),
      );
      allowChild.complete();
      await assertion;
      expect(await storage.root.exists(), isFalse);
    },
  );
  test(
    'workspace erase failure blocks Guest and retry completes same cutover',
    () async {
      final storage = await WorkspaceStoragePaths.forIdentity(account);
      await storage.root.create(recursive: true);
      await File(
        p.join(storage.root.path, 'orphan.blob'),
      ).writeAsString('private');
      final hooks = _ErasureHooks(storage.root);
      final container = ProviderContainer(
        overrides: [
          agentBrowserSessionEngineProvider.overrideWithValue(
            RecordingBrowserProfileEngine(),
          ),
          localDataIdentityPersistenceProvider.overrideWithValue(
            _ErasurePersistence(account),
          ),
          localDataPartitionHooksProvider.overrideWithValue(hooks),
        ],
      );
      addTearDown(container.dispose);
      await container
          .read(localDataIdentityProvider.notifier)
          .activate(account);
      final controller = container.read(
        localDataPartitionControllerProvider.notifier,
      );
      var finalized = false;
      final failed = await controller.deleteActiveAccountAndSwitchToGuest(
        expectedIdentity: account,
        deleteRemoteAccount: () async {},
        clearAuthStorage: () async {},
        finalizeDeletion: () async => finalized = true,
      );
      expect(failed.isReady, isFalse);
      expect(container.read(localDataIdentityProvider), account);
      expect(finalized, isFalse);
      expect(await storage.root.exists(), isTrue);
      expect(
        () => container
            .read(localDataWorkAdmissionBarrierProvider)
            .acquire(account),
        throwsA(isA<LocalDataWorkAdmissionException>()),
      );
      hooks.fail = false;
      expect(await controller.retryFailedOperation(), isTrue);
      expect(finalized, isTrue);
      expect(await storage.root.exists(), isFalse);
      expect(
        container.read(localDataPartitionControllerProvider).isReady,
        isTrue,
      );
      expect(container.read(localDataIdentityProvider).isGuest, isTrue);
    },
  );
}
