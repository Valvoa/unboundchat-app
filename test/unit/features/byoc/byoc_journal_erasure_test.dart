// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/byoc/data/account_provisioning_store.dart';
import 'package:unboundchat/features/byoc/data/byoc_setup_providers.dart';
import 'package:unboundchat/features/byoc/domain/byoc_setup.dart';
import 'package:unboundchat/services/local_data/riverpod_local_data_partition_hooks.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/byoc/provisioning_state.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';

import 'fixtures.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getTemporaryPath() async => p.join(root, 'temp');
}

class _UnavailablePaths extends PathProviderPlatform {
  @override
  Future<String?> getApplicationSupportPath() async =>
      throw const FileSystemException('private-path-canary');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  FlutterSecureStorage.setMockInitialValues({});
  test(
    'Guest journal erasure removes only Guest and logs completion',
    () async {
      final root = await Directory('build').createTemp('guest-erasure-');
      final original = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _Paths(root.absolute.path);
      addTearDown(() async {
        PathProviderPlatform.instance = original;
        await root.delete(recursive: true);
      });
      final guest = Directory(p.join(root.path, 'byoc', 'guest'));
      final account = Directory(p.join(root.path, 'byoc', 'accounts', 'other'));
      await guest.create(recursive: true);
      await account.create(recursive: true);
      await File(
        p.join(guest.path, 'provisioning.json'),
      ).writeAsString('guest');
      await File(
        p.join(account.path, 'provisioning.json'),
      ).writeAsString('account');
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await eraseByocAccountJournal(const LocalDataIdentity.guest());
      expect(await guest.exists(), isFalse);
      expect(
        await File(p.join(account.path, 'provisioning.json')).readAsString(),
        'account',
      );
      expect(
        logs.any(
          (l) => l.contains('byoc_journal_erase') && l.contains('state=ok'),
        ),
        isTrue,
      );
    },
  );
  test(
    'Guest erasure joins late receipt writes and fences old handles',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final root = await Directory('build').createTemp('guest-late-write-');
      final original = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _Paths(root.absolute.path);
      addTearDown(() async {
        PathProviderPlatform.instance = original;
        await root.delete(recursive: true);
      });
      final store = AccountProvisioningStore(
        identity: const LocalDataIdentity.guest(),
        requireCurrent: () {},
      );
      final started = Completer<void>(), release = Completer<void>();
      final state = ProvisioningState(
        plan: ProvisioningPlan(
          operationId: '0123456789abcdef',
          provider: ByocProvider.hetzner,
          location: 'fsn1',
          serverType: 'cx23',
          image: 'ubuntu-24.04',
        ),
      );
      final write = store.exclusive(() async {
        started.complete();
        await release.future;
        await store.save(state);
      });
      await started.future;
      var erased = false;
      final erase = eraseByocAccountJournal(
        const LocalDataIdentity.guest(),
      ).then((_) => erased = true);
      await Future<void>.delayed(Duration.zero);
      expect(erased, isFalse);
      await expectLater(
        eraseByocAccountJournal(const LocalDataIdentity.guest()),
        throwsStateError,
      );
      expect(
        logs.any(
          (l) =>
              l.contains('byoc_journal_erase') &&
              l.contains('state=failed') &&
              l.contains('errorCode=operation_invalid_state'),
        ),
        isTrue,
      );
      release.complete();
      await write;
      await erase;
      expect(
        await Directory(p.join(root.path, 'byoc', 'guest')).exists(),
        isFalse,
      );
      await expectLater(store.exclusive(store.read), throwsStateError);
    },
  );

  test('journal erasure failure is logged and blocks cleanup', () async {
    final original = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _UnavailablePaths();
    addTearDown(() => PathProviderPlatform.instance = original);
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await expectLater(
      eraseByocAccountJournal(LocalDataIdentity.authenticated('account-a')),
      throwsA(isA<FileSystemException>()),
    );
    expect(
      logs.any(
        (l) =>
            l.contains('byoc_journal_erase') &&
            l.contains('state=failed') &&
            l.contains('errorCode=operation_file_system_failed') &&
            l.contains('causeType='),
      ),
      isTrue,
    );
    expect(logs.join(), isNot(contains('private-path-canary')));
  });
  test('deletion joins journal writes and erases only its account', () async {
    final root = await Directory('build').createTemp('p9-journal-erasure-');
    final oldPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(root.absolute.path);
    AppDirectories.clearCache();
    addTearDown(() async {
      AppDirectories.clearCache();
      PathProviderPlatform.instance = oldPaths;
      await root.delete(recursive: true);
    });
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final account = LocalDataIdentity.authenticated('account-a');
    final other = LocalDataIdentity.authenticated('account-b');
    final otherJournal = File(
      p.join(
        root.path,
        'byoc',
        'accounts',
        other.namespace!,
        'provisioning.json',
      ),
    );
    await otherJournal.parent.create(recursive: true);
    await otherJournal.writeAsString('other-account-receipt');
    var current = true;
    final store = AccountProvisioningStore(
      identity: account,
      requireCurrent: () {
        if (!current) throw StateError('retired');
      },
    );
    final fixture = SetupFixture();
    final started = Completer<void>();
    final release = Completer<void>();
    fixture.cloud.boot = () async {
      started.complete();
      await release.future;
    };
    final container = ProviderContainer(
      overrides: [
        byocSetupBindingsProvider.overrideWithValue(
          ByocSetupBindings(
            store: store,
            reachability: fixture.reachability,
            bootstrap: (_, _) async => '#cloud-config',
          ),
        ),
        secureStorageProvider.overrideWithValue(SecureStorageService()),
        localDataPartitionHooksProvider.overrideWith(
          RiverpodLocalDataPartitionHooks.new,
        ),
      ],
    );
    addTearDown(container.dispose);
    container.read(localDataIdentityProvider.notifier).setForTesting(account);
    final controller = container.read(byocSetupControllerProvider);
    controller.clients[CloudChoice.hetzner] = fixture.cloud;
    await controller.initialize();
    controller.choose(CloudChoice.hetzner);
    await controller.validateToken('test-token', remember: true);
    await chooseFixtureModel(controller);
    final operation = controller.confirmCreate(confirmed: true);
    await started.future;
    current = false;
    var erased = false;
    final deletion = () async {
      await container
          .read(localDataPartitionHooksProvider)
          .quiesceSyncIfActive();
      await eraseLocalDataAccountDirectories(account);
      erased = true;
    }();
    await Future<void>.delayed(Duration.zero);
    final waited = !erased;
    release.complete();
    await operation;
    await deletion;
    expect(waited, isTrue);
    expect(
      await Directory(
        p.join(root.path, 'byoc', 'accounts', account.namespace!),
      ).exists(),
      isFalse,
    );
    expect(await otherJournal.readAsString(), 'other-account-receipt');
    await expectLater(store.exclusive(store.read), throwsStateError);
    expect(
      logs.any(
        (l) => l.contains('byoc_journal_erase') && l.contains('state=ok'),
      ),
      isTrue,
    );
  });
}
