// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/services/sync/crypto_isolate.dart'
    as crypto_isolate;
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../../../helpers/fake_connector_secure_account_store.dart';
import '../../../helpers/mock_services.dart';

const _testArgon2idParameters = crypto_isolate.Argon2idParameters(
  memoryKiB: 64,
  iterations: 1,
  parallelism: 1,
);

void main() {
  late InMemorySecureStorageService storage;
  late MockSyncAuthService auth;
  late MockSyncService sync;
  late ProviderContainer container;
  late SyncUnlockController unlock;
  final salt = Uint8List.fromList(List<int>.generate(32, (i) => i));

  SyncEncryptionService encryptionOnSameStorage() => SyncEncryptionService(
    secureStorage: storage,
    argon2idParameters: _testArgon2idParameters,
  );

  // A second notifier on the same storage is the app after a kill.
  Future<SyncKeyRestoreOutcome> restoreAfterRestart() {
    final restarted = ProviderContainer();
    addTearDown(restarted.dispose);
    return restarted
        .read(
          NotifierProvider<SyncEncryptionService, SyncEncryptionState>(
            encryptionOnSameStorage,
          ).notifier,
        )
        .tryRestoreKey();
  }

  setUp(() {
    storage = InMemorySecureStorageService();
    auth = MockSyncAuthService();
    sync = MockSyncService();
    when(() => auth.isLockedOut()).thenAnswer((_) async => false);
    when(() => auth.getStoredSalt()).thenAnswer((_) async => salt);
    when(
      () => auth.incrementFailedDecryptionAttempts(),
    ).thenAnswer((_) async => 1);
    container = ProviderContainer(
      overrides: [
        syncAuthProvider.overrideWithValue(auth),
        syncServiceProvider.overrideWithValue(sync),
        syncEncryptionProvider.overrideWith(encryptionOnSameStorage),
      ],
    );
    addTearDown(container.dispose);
    unlock = SyncUnlockController(
      container.read(settingsSyncControllerProvider),
      startBackgroundSync: () {},
    );
  });

  test(
    'a wrong passphrase never writes the candidate key to secure storage',
    () async {
      final verifierReached = Completer<void>();
      final verifierAnswer = Completer<bool>();
      when(() => sync.verifyPassphrase()).thenAnswer((_) {
        verifierReached.complete();
        return verifierAnswer.future;
      });

      final attempt = unlock.verifyPassphrase('wrong');
      await verifierReached.future;

      // A kill here, before the verifier answers, must leave nothing behind.
      expect(storage.values, isEmpty);
      expect(await restoreAfterRestart(), SyncKeyRestoreOutcome.materialAbsent);

      verifierAnswer.complete(false);
      final result = await attempt;

      expect(result.status, SyncUnlockAttemptStatus.wrongPassphrase);
      expect(storage.values, isEmpty);
      expect(container.read(syncEncryptionProvider).isInitialized, isFalse);
    },
  );

  test('a verified passphrase stores the key for the next start', () async {
    when(() => sync.verifyPassphrase()).thenAnswer((_) async => true);

    final result = await unlock.verifyPassphrase('right');

    expect(result.status, SyncUnlockAttemptStatus.verified);
    expect(
      storage.values.keys,
      containsAll(<String>[
        'sync_key_material_v2',
        'sync_derived_key',
        'sync_key_salt',
      ]),
    );
    expect(container.read(syncEncryptionProvider).isInitialized, isTrue);
    expect(await restoreAfterRestart(), SyncKeyRestoreOutcome.restored);
  });
}
