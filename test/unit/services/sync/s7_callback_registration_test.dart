// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/tasks/data/tasks_providers.dart';
import 'package:unboundchat/services/agent/agent_reminder_service.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/local_data/riverpod_local_data_partition_hooks.dart';
import 'package:unboundchat/services/storage/secure_supabase_auth_storage.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../../../helpers/memory_identity_persistence.dart';
import '../../../helpers/password_recovery_sdk_fixture.dart'
    show RecoverySdkSecrets;
import '../../../helpers/recording_browser_profile_engine.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('shipped syncAuthProvider records the wipe sign-out on Guest', () async {
    const accountId = 'fixture-owner';
    final account = LocalDataIdentity.authenticated(accountId);
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    final root = await Directory.systemTemp.createTemp('s7-registration-');
    final previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TestPaths(root);
    AppDirectories.clearCache();
    addTearDown(() async {
      AppDirectories.clearCache();
      PathProviderPlatform.instance = previousPaths;
      await root.delete(recursive: true);
    });

    final logoutScopes = <String?>[];
    final storage = SecureSupabaseAuthStorage(
      legacySessionKey: 's7-registration-fixture',
      secretStore: RecoverySdkSecrets(),
    );
    await Supabase.initialize(
      url: 'https://fixture.invalid',
      publishableKey: 'fixture',
      authOptions: FlutterAuthClientOptions(
        autoRefreshToken: false,
        detectSessionInUri: false,
        localStorage: storage,
        pkceAsyncStorage: storage,
      ),
      httpClient: MockClient((request) async {
        final String body;
        switch (request.url.path) {
          case '/auth/v1/logout':
            logoutScopes.add(request.url.queryParameters['scope']);
            body = '{}';
          case '/rest/v1/rpc/bootstrap_sync_ciphertext_session_v4':
            body = '"ok"';
          case '/rest/v1/user_sync_profiles':
            expect(request.url.queryParameters['id'], 'eq.$accountId');
            body =
                '[{"encryption_salt":"DELETED","is_deleted":true,"reset_generation":0}]';
          default:
            return http.Response('{}', 503);
        }
        return http.Response(
          body,
          200,
          headers: {'content-type': 'application/json'},
          request: request,
        );
      }),
    );
    addTearDown(() => Supabase.instance.dispose());
    final sdkAuth = Supabase.instance.client.auth;
    final claims = base64UrlEncode(
      utf8.encode(jsonEncode({'exp': 4102444800})),
    );
    await sdkAuth.setInitialSession(
      jsonEncode(
        Session(
          accessToken: 'fixture.$claims.fixture',
          refreshToken: 'fixture',
          tokenType: 'bearer',
          user: const User(
            id: accountId,
            appMetadata: {},
            userMetadata: {},
            aud: 'authenticated',
            createdAt: '',
          ),
        ).toJson(),
      ),
    );

    final closing = <Future<void>>[];
    final container = ProviderContainer(
      overrides: [
        localDataIdentityPersistenceProvider.overrideWithValue(
          MemoryIdentityPersistence()..value = account,
        ),
        localDataPartitionHooksProvider.overrideWith(
          RiverpodLocalDataPartitionHooks.new,
        ),
        databaseProvider.overrideWith((ref) {
          final db = AppDatabase.unencryptedForTesting(
            identity: ref.watch(localDataIdentityProvider),
          );
          ref.onDispose(() => closing.add(db.close()));
          return db;
        }),
        agentBrowserSessionEngineProvider.overrideWithValue(
          RecordingBrowserProfileEngine(),
        ),
        taskReminderServiceProvider.overrideWithValue(
          AgentReminderService(
            channelName: () => 'Test reminders',
            channelDescription: () => 'Test reminders',
            platform: TargetPlatform.linux,
          ),
        ),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await Future.wait(closing);
    });
    await container.read(localDataIdentityProvider.notifier).activate(account);
    await container
        .read(localDataSyncConfirmationProvider.notifier)
        .activate(account);
    container
        .read(authDepartureCoordinatorProvider)
        .followAuthenticatedIdentity(
          container.read(localDataPartitionControllerProvider.notifier),
          sdkAuth,
        );

    final auth = container.read(syncAuthProvider);
    expect(auth.isAuthenticated, isTrue);
    expect(container.read(syncStoppedAccountFlagProvider), isNull);
    expect(await auth.ensureCurrentResetGeneration(), isFalse);
    expect(logoutScopes, ['local']);
    expect(sdkAuth.currentUser, isNull);
    final partition = container.read(localDataPartitionControllerProvider);
    expect(partition.isReady, isTrue);
    expect(partition.activeIdentity.isGuest, isTrue);
    expect(
      container.read(syncStoppedAccountFlagProvider),
      SyncStoppedAccountFlag.oldBuildWipe,
    );
  });
}

final class _TestPaths extends PathProviderPlatform {
  _TestPaths(this.root);

  final Directory root;

  @override
  Future<String?> getApplicationSupportPath() async => root.path;

  @override
  Future<String?> getApplicationDocumentsPath() async => root.path;

  @override
  Future<String?> getTemporaryPath() async => root.path;
}
