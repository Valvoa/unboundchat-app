// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/sync/auth/sync_preferences.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';

import '../../../helpers/mock_secure_storage_service.dart';
import '../../../helpers/fake_supabase_adapter.dart';
import '../../../helpers/fake_sync_server.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late MockSecureStorageService storage;
  late SyncPreferences preferences;

  setUp(() {
    storage = MockSecureStorageService();
    preferences = SyncPreferences(
      secureStorage: storage,
      ownershipGuard: SyncIdentityGuard(
        identity: const LocalDataIdentity.guest(),
        currentSupabaseUserId: () => null,
      ),
      syncEnabledKey: 'sync_enabled',
      attachmentSyncEnabledKey: 'attachment_sync_enabled',
    );
  });

  for (final value in [null, 'true', 'false', 'unrecognized']) {
    test('raw consent preserves $value without requiring ownership', () async {
      when(() => storage.read('sync_enabled')).thenAnswer((_) async => value);
      expect(await preferences.readSyncEnabledRaw(), value);
      verify(() => storage.read('sync_enabled')).called(1);
      verifyNoMoreInteractions(storage);
    });
  }

  test(
    'auth facade reads the injected storage without requiring ownership',
    () async {
      when(() => storage.read('sync_enabled')).thenAnswer((_) async => 'false');
      final auth = SyncAuthService(
        secureStorage: storage,
        supabaseClient: FakeSupabaseAdapter(
          FakeSyncServer.entitled().newClient(userId: 'owner'),
        ),
      );
      addTearDown(auth.dispose);
      expect(await auth.readSyncEnabledRaw(), 'false');
      verify(() => storage.read('sync_enabled')).called(1);
      verifyNoMoreInteractions(storage);
    },
  );

  test(
    'departure deletes only device consent without requiring ownership',
    () async {
      when(() => storage.delete('sync_enabled')).thenAnswer((_) async {});
      await preferences.clearSyncEnabled();
      verify(() => storage.delete('sync_enabled')).called(1);
      verifyNoMoreInteractions(storage);
    },
  );

  test(
    'account deletion deletes only attachment consent without requiring ownership',
    () async {
      when(
        () => storage.delete('attachment_sync_enabled'),
      ).thenAnswer((_) async {});
      await preferences.clearAttachmentSyncEnabled();
      verify(() => storage.delete('attachment_sync_enabled')).called(1);
      verifyNoMoreInteractions(storage);
    },
  );

  test(
    'raw read and both deletes propagate storage failures unchanged',
    () async {
      final failure = StateError('storage unavailable');
      when(
        () => storage.read('sync_enabled'),
      ).thenAnswer((_) async => throw failure);
      when(
        () => storage.delete('sync_enabled'),
      ).thenAnswer((_) async => throw failure);
      when(
        () => storage.delete('attachment_sync_enabled'),
      ).thenAnswer((_) async => throw failure);
      await expectLater(
        preferences.readSyncEnabledRaw(),
        throwsA(same(failure)),
      );
      await expectLater(preferences.clearSyncEnabled(), throwsA(same(failure)));
      await expectLater(
        preferences.clearAttachmentSyncEnabled(),
        throwsA(same(failure)),
      );
    },
  );
}
