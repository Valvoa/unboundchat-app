// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/sync/api_key_sync_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/sync/sync_service.dart';

import 'fake_supabase_adapter.dart';
import 'fake_sync_server.dart';
import 'mock_secure_storage_service.dart';
import 'mock_services.dart' hide MockSecureStorageService;
import 'staged_sync_encryption.dart';

/// Offline activation dependencies for a staged account.
List<Override> activationOverrides(
  MockSyncAuthService auth,
  MockSyncService sync,
) {
  final server = FakeSupabaseAdapter(
    FakeSyncServer.entitled().newClient(userId: auth.userId!),
  );
  addTearDown(() => (server.auth as dynamic).dispose());
  bool? enabled;
  when(auth.resetFailedDecryptionAttempts).thenAnswer((_) async {});
  when(auth.ensureCurrentResetGeneration).thenAnswer((_) async => false);
  when(auth.readSyncEnabledRaw).thenAnswer((_) async => enabled?.toString());
  when(auth.isSyncEnabled).thenAnswer((_) async => enabled ?? false);
  when(() => auth.setSyncEnabled(any())).thenAnswer(
    (call) async => enabled = call.positionalArguments.single as bool,
  );
  when(sync.subscribeToRealtimeUpdates).thenAnswer((_) async => true);
  when(sync.sync).thenAnswer((_) async => SyncResult.success());
  return [
    syncServiceProvider.overrideWithValue(sync),
    apiKeySyncServiceProvider.overrideWith(
      (ref) => ApiKeySyncService(
        encryption: ref.read(syncEncryptionProvider.notifier),
        auth: auth,
        storage: ref.read(secureStorageProvider),
        supabase: server,
      ),
    ),
  ];
}

/// A signed-in 12-word account whose key only waits to be installed.
final class StagedAnonymousAccount {
  final auth = MockSyncAuthService();
  final sync = MockSyncService();
  final storage = MockSecureStorageService();
  final encryption = StagedSyncEncryption();
  final salt = Uint8List.fromList(List.filled(16, 7));
  late final MockEncryptionIdentityOperation operation;
  late final ProviderContainer container;
  SettingsSyncController get controller =>
      container.read(settingsSyncControllerProvider);

  StagedAnonymousAccount({
    bool pending = false,
    bool? syncChosen = true,
    List<Override> overrides = const [],
  }) {
    const owner = 'fixture-user';
    const email = 'fixture@anon.unboundchat.app';
    when(() => storage.read(any())).thenAnswer((_) async => null);
    when(storage.readPendingAnonymousAccountSetup).thenAnswer(
      (_) async => jsonEncode({
        'version': 1,
        'syncChosen': ?syncChosen,
        'email': email,
        'password': 'fixture-password',
        'salt': base64Encode(salt),
      }),
    );
    when(storage.deletePendingAnonymousAccountSetup).thenAnswer((_) async {});
    when(() => auth.isAuthenticated).thenReturn(true);
    when(() => auth.isAnonymousAccount).thenReturn(true);
    when(() => auth.userEmail).thenReturn(email);
    when(() => auth.userId).thenReturn(owner);
    operation = auth.stubEncryptionIdentityOperation(
      owner: owner,
      hasPendingJournal: pending,
    );
    when(auth.getStoredSalt).thenAnswer((_) async => salt);
    when(auth.isArgon2idSyncWriteEnabled).thenAnswer((_) async => false);
    when(
      () => auth.getPendingEncryptionIdentity(operation: operation),
    ).thenAnswer((_) async => null);
    when(sync.verifyPassphrase).thenAnswer((_) async => true);
    container = ProviderContainer(
      overrides: [
        syncAuthProvider.overrideWithValue(auth),
        secureStorageProvider.overrideWithValue(storage),
        syncEncryptionProvider.overrideWith(() => encryption),
        ...activationOverrides(auth, sync),
        ...overrides,
      ],
    );
    when(
      () => storage.read('sync_enabled'),
    ).thenAnswer((_) => auth.readSyncEnabledRaw());
    addTearDown(container.dispose);
  }
}
