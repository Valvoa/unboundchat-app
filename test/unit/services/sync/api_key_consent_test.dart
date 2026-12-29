// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/sync/api_key_sync_service.dart';
import 'package:unboundchat/services/sync/auth/sync_preferences.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';

import '../../../helpers/fake_supabase_adapter.dart';
import '../../../helpers/fake_sync_server.dart';
import '../../../helpers/mock_services.dart';
import '../../../helpers/sync_fixtures.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final value in <String?>[null, 'false', 'unreadable']) {
    test('API-key sync consent=$value retains master missing-as-off', () async {
      final storage = MockSecureStorageService();
      when(() => storage.read('sync_enabled')).thenAnswer((_) async {
        if (value == 'unreadable') throw StateError('private-canary');
        return value;
      });
      final guard = SyncIdentityGuard(
        identity: LocalDataIdentity.authenticated('consent-user'),
        currentSupabaseUserId: () => 'consent-user',
      );
      final preferences = SyncPreferences(
        secureStorage: storage,
        ownershipGuard: guard,
        syncEnabledKey: 'sync_enabled',
        attachmentSyncEnabledKey: 'attachment_sync_enabled',
      );
      final auth = MockSyncAuthService();
      when(
        () => auth.isSyncEnabled(),
      ).thenAnswer((_) => preferences.isSyncEnabled());
      final adapter = FakeSupabaseAdapter(
        FakeSyncServer.entitled().newClient(userId: 'consent-user'),
      );
      final encryption = await initTestEncryption();
      addTearDown(encryption.clearKey);
      var readFailures = 0;
      final service = ApiKeySyncService(
        encryption: encryption,
        auth: auth,
        storage: storage,
        supabase: adapter,
        ownershipGuard: guard,
        onConsentReadFailure: () => readFailures++,
      );
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      expect(
        await service.pushApiKeysWithResult(),
        value == 'unreadable'
            ? ApiKeyPushResult.failed
            : ApiKeyPushResult.blocked,
      );
      expect(await service.pullApiKeys(), isFalse);
      expect(await service.hasCloudApiKeys(), isFalse);
      expect(adapter.requestedTables, isEmpty);
      expect(readFailures, value == 'unreadable' ? 3 : 0);
      expect(
        logs.where((line) => line.contains('event=sync.cycle.failed')),
        hasLength(value == 'unreadable' ? 1 : 0),
      );
      expect(logs.join(), isNot(contains('private-canary')));
      if (value == 'unreadable') {
        expect(logs.join(), isNot(contains('device_sync_disabled')));
      }
      verifyNever(() => storage.write('sync_enabled', any()));
    });
  }
}
