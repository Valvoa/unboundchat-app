// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/sync/auth_departure_coordinator.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../helpers/mock_services.dart';

String _session(String token) => jsonEncode({
  'access_token': token,
  'refresh_token': 'fixture-refresh',
  'token_type': 'bearer',
  'expires_in': 3600,
  'user': {
    'id': 'fixture-user',
    'aud': 'authenticated',
    'created_at': '2026-10-02T00:00:00Z',
    'app_metadata': <String, dynamic>{},
    'user_metadata': <String, dynamic>{},
  },
});

class _HeldPartition extends LocalDataPartitionController {
  _HeldPartition(this.release);
  final Future<void> release;
  @override
  LocalDataPartitionState build() => LocalDataPartitionState.ready(
    LocalDataIdentity.authenticated('fixture-user'),
  );
  @override
  Future<LocalDataPartitionState> switchTo(
    LocalDataIdentity targetIdentity, {
    bool Function()? isCurrent,
  }) async {
    await release;
    return LocalDataPartitionState.ready(targetIdentity);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'fixture',
      authOptions: const FlutterAuthClientOptions(
        autoRefreshToken: false,
        detectSessionInUri: false,
      ),
      httpClient: MockClient((_) async => http.Response('{}', 200)),
    );
    await Supabase.instance.client.auth.setInitialSession(
      _session('session-a'),
    );
  });
  tearDown(() async => Supabase.instance.dispose());

  test(
    'global recovery retains local cleanup after SDK session removal',
    () async {
      final client = Supabase.instance.client;
      final storage = MockSecureStorageService();
      when(() => storage.delete(any())).thenAnswer((_) async {});
      var partitionAttempts = 0;
      final auth = SyncAuthService(
        supabaseClient: client,
        secureStorage: storage,
        activateLocalDataIdentityWithAuthority:
            (userId, {required isCurrent}) async {
              partitionAttempts++;
              return userId == null && isCurrent();
            },
      );
      final container = ProviderContainer(
        overrides: [
          supabaseClientProvider.overrideWithValue(client),
          syncAuthProvider.overrideWithValue(auth),
        ],
      );
      await client.auth.signOut(scope: SignOutScope.local);
      await recoverUnrecoverableAuthSession(container);
      expect(partitionAttempts, 1);
      expect(auth.currentState, SyncAuthState.unauthenticated);
      container.dispose();
      await auth.dispose();
    },
  );

  for (final replace in [true, false]) {
    for (final partitionReady in [true, false]) {
      test(
        'global recovery: replacement=$replace, partitionReady=$partitionReady',
        () async {
          final client = Supabase.instance.client;
          final coordinator = AuthDepartureCoordinator();
          final replacement = coordinator.tryBeginAccountReplacement()!;
          final release = Completer<void>();
          final storage = MockSecureStorageService();
          when(() => storage.delete(any())).thenAnswer((_) async {});
          final logs = <String>[];
          AppLogger.instance.installSessionSink(logs.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          var partitionAttempts = 0;
          final auth = SyncAuthService(
            supabaseClient: client,
            secureStorage: storage,
            accountReplacementCoordinator: coordinator,
            activateLocalDataIdentityWithAuthority:
                (userId, {required isCurrent}) async {
                  partitionAttempts++;
                  expect(userId, isNull);
                  return partitionReady && isCurrent();
                },
          );
          final container = ProviderContainer(
            overrides: [
              supabaseClientProvider.overrideWithValue(client),
              syncAuthProvider.overrideWithValue(auth),
              localDataPartitionControllerProvider.overrideWith(
                () => _HeldPartition(release.future),
              ),
            ],
          );
          final recovery = recoverUnrecoverableAuthSession(container);
          await Future<void>.delayed(Duration.zero);
          if (replace) {
            await client.auth.setInitialSession(_session('session-b'));
          }
          release.complete();
          replacement.release();
          await recovery;
          expect(
            client.auth.currentSession?.accessToken,
            replace ? 'session-b' : null,
          );
          expect(partitionAttempts, replace ? 0 : 1);
          if (!replace) {
            expect(
              logs.join(),
              contains(
                partitionReady
                    ? 'event=sync.auth_session.ok'
                    : 'event=sync.auth_session.failed',
              ),
            );
          }
          container.dispose();
          await auth.dispose();
        },
      );
    }
  }
}
