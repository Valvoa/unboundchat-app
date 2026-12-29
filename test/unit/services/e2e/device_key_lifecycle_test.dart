// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/services/backup/backup_service.dart';
import 'package:unboundchat/services/e2e/device_key_store.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/local_data/riverpod_local_data_partition_hooks.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  // A partition cutover only quiesces. Only Sign out, Sign out
  // everywhere and account deletion erase the departing account's keys.
  for (final sameOwner in [false, true]) {
    test('production cutover keeps departing keys before the target graph '
        'starts; sameOwner=$sameOwner', () async {
      final departing = LocalDataIdentity.authenticated('departing');
      final target = sameOwner ? departing : const LocalDataIdentity.guest();
      final store = DeviceKeyStore(identity: departing);
      final keys = await store.loadOrCreate(createOwnerKey: true);
      final protocol = SecureProtocolStore(
        identity: departing,
        binding: 'gw-lifecycle',
        requireCurrent: () {},
      );
      final authority = SecureProtocolStore(
        identity: departing,
        binding: 'gw-lifecycle',
        record: ProtocolRecord.authority,
        requireCurrent: () {},
      );
      await BindingKeys(authority).create(owner: true);
      await protocol.transaction((s) async {
        s['privateContent'] = 'test-only';
      });
      final barrier = StateError('intentional target-start barrier');
      final backup = _StoppedBackup();
      when(backup.recoverPendingRestore).thenThrow(barrier);
      final container = ProviderContainer(
        overrides: [
          localDataPartitionHooksProvider.overrideWith(
            RiverpodLocalDataPartitionHooks.new,
          ),
          backupServiceProvider.overrideWithValue(backup),
        ],
      );
      addTearDown(container.dispose);
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(departing);
      final hooks = container.read(localDataPartitionHooksProvider);
      // No database or backup runtime needs to be built just to drain keys.
      await hooks.closeDatabaseIfActive();
      container.read(localDataIdentityProvider.notifier).setForTesting(target);
      await expectLater(
        hooks.invalidateAndRebuild(target),
        throwsA(same(barrier)),
      );
      expect((await store.publicKeys()).signingKey, keys.signingKey);
      expect((await protocol.readSnapshot())['privateContent'], 'test-only');
    });
  }
}

class _StoppedBackup extends Mock implements BackupService {}
