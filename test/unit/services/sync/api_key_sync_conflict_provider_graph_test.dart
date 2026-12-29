// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/sync/api_key_sync_service.dart';
import 'package:unboundchat/services/sync/crypto_isolate.dart' as crypto;
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../../../helpers/mock_services.dart';
import '../../../helpers/sync_fixtures.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'account switch gives the new service a fresh conflict publisher',
    () async {
      // flutter test runs in debug mode: retired publication throws internally,
      // reconciliation reports failure, and the new account signal stays intact.
      expect(kDebugMode, isTrue);
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      await Supabase.initialize(
        url: 'http://127.0.0.1:1',
        publishableKey: 'fixture',
        authOptions: const FlutterAuthClientOptions(
          autoRefreshToken: false,
          detectSessionInUri: false,
        ),
        httpClient: MockClient((request) async {
          expect(request.method, 'GET');
          expect(request.url.path, '/rest/v1/user_sync_profiles');
          return http.Response(
            '{"api_keys_revision":1,"reset_generation":0}',
            200,
            headers: {'content-type': 'application/json'},
            request: request,
          );
        }),
      );
      addTearDown(() => Supabase.instance.dispose());

      var currentUser = 'account-a';
      SyncIdentityGuard guard() => SyncIdentityGuard(
        identity: LocalDataIdentity.authenticated(currentUser),
        currentSupabaseUserId: () => currentUser,
      );
      final auth = MockSyncAuthService();
      when(() => auth.isSyncEnabled()).thenAnswer((_) async => true);
      when(
        () => auth.ensureCurrentResetGeneration(),
      ).thenAnswer((_) async => true);
      when(() => auth.getStoredResetGeneration()).thenAnswer((_) async => 0);
      final storage = MockSecureStorageService();
      final oldPublicationReady = Completer<void>();
      final releaseOldPublication = Completer<void>();
      var oldExports = 0;
      when(() => storage.exportAllApiKeys()).thenAnswer((_) async {
        final keys = {
          currentUser == 'account-a' ? 'api_key_openai' : 'api_key_google':
              'fixture',
        };
        if (currentUser == 'account-a' && ++oldExports == 2) {
          // Pause after the last ownership check, before conflict publication.
          oldPublicationReady.complete();
          await releaseOldPublication.future;
        }
        return keys;
      });
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      when(() => storage.write(any(), any())).thenAnswer((_) async {});
      final encryptionOverride = syncEncryptionProvider.overrideWith(
        () => SyncEncryptionService(
          secureStorage: storage,
          argon2idParameters: const crypto.Argon2idParameters(
            memoryKiB: 64,
            iterations: 1,
            parallelism: 1,
          ),
        ),
      );
      final container = ProviderContainer(
        overrides: [
          encryptionOverride,
          syncAuthProvider.overrideWithValue(auth),
          secureStorageProvider.overrideWithValue(storage),
          syncIdentityGuardProvider.overrideWithValue(guard()),
        ],
      );
      addTearDown(container.dispose);
      await container
          .read(syncEncryptionProvider.notifier)
          .initializeWithPassphrase(kTestSyncPassphrase, Uint8List(32));
      final signals = <ApiKeySyncConflict?>[];
      container.listen(
        apiKeySyncConflictProvider,
        (_, next) => signals.add(next),
      );
      final oldService = container.read(apiKeySyncServiceProvider);
      final oldResult = oldService.reconcile();
      addTearDown(() async {
        if (!releaseOldPublication.isCompleted) {
          releaseOldPublication.complete();
        }
        await oldResult;
      });
      await oldPublicationReady.future.timeout(const Duration(seconds: 10));

      currentUser = 'account-b';
      container.updateOverrides([
        encryptionOverride,
        syncAuthProvider.overrideWithValue(auth),
        secureStorageProvider.overrideWithValue(storage),
        syncIdentityGuardProvider.overrideWithValue(guard()),
      ]);
      await container.pump();
      final newService = container.read(apiKeySyncServiceProvider);
      expect(newService, isNot(same(oldService)));
      expect(container.read(apiKeySyncConflictProvider), isNull);

      expect(await newService.reconcile(), ApiKeyPushResult.conflict);
      final newConflict = newService.conflict;
      expect(newConflict, isNotNull);
      expect(newConflict!.localProviders, {'api_key_google'});
      expect(container.read(apiKeySyncConflictProvider), same(newConflict));
      expect(signals, [same(newConflict)]);

      releaseOldPublication.complete();
      final lateResult = await oldResult;
      expect(oldService.conflict, isNotNull);
      expect(oldService.conflict!.localProviders, {'api_key_openai'});
      expect(container.read(apiKeySyncConflictProvider), same(newConflict));
      expect(signals, [same(newConflict)]);
      expect(lateResult, ApiKeyPushResult.failed);
      expect(logs, contains(contains('event=sync.push.failed')));
    },
  );
}
