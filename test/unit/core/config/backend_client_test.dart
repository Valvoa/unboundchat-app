// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show ProviderException;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';

import '../../../helpers/deployment_fixtures.dart';

void main() {
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);

  // Order matters: the SDK singleton can only be initialized once per isolate.
  test('a build without a backend is signed out and stays off the network', () {
    BackendBuildProfile.debugSelectedOverride =
        BackendBuildProfile.unconfigured;
    return HttpOverrides.runWithHttpOverrides(() async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final client = container.read(supabaseClientProvider);
      expect(client, same(backendClient()));
      expect(container.read(supabaseReadyProvider), isFalse);
      expect(client.auth.currentUser, isNull);
      expect(client.auth.currentSession, isNull);
      await client.auth.signOut(scope: SignOutScope.local);
      for (final request in <Future<Object?> Function()>[
        () => client.from('conversations').select(),
        () => client.rpc('can_user_sync'),
        () => client.functions.invoke('delete-user'),
        () =>
            client.auth.signInWithPassword(email: 'a@b.invalid', password: 'x'),
        () => client.storage.from('files').list(),
      ]) {
        await expectLater(request(), throwsA(isA<Exception>()));
      }
      // The library repeats what it takes for a passing fault. This is none.
      await expectLater(
        client.auth.refreshSession('token'),
        throwsA(isNot(isA<AuthRetryableFetchException>())),
      );
      expect(
        client.realtime.reconnectAfterMs(1),
        greaterThan(const Duration(days: 1).inMilliseconds),
      );
    }, _NoSockets());
  });

  test('a configured build still fails loudly before Supabase is ready', () {
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
    final container = ProviderContainer();
    addTearDown(container.dispose);
    expect(backendClient, throwsAssertionError);
    expect(
      () => container.read(supabaseClientProvider),
      throwsA(
        isA<ProviderException>().having(
          (error) => error.exception,
          'cause',
          isA<AssertionError>(),
        ),
      ),
    );
    expect(container.read(supabaseReadyProvider), isFalse);
  });

  test('a configured build uses the initialized Supabase client', () async {
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'fixture',
      authOptions: const FlutterAuthClientOptions(
        autoRefreshToken: false,
        detectSessionInUri: false,
        localStorage: EmptyLocalStorage(),
      ),
      debug: false,
    );
    addTearDown(Supabase.instance.dispose);
    final container = ProviderContainer();
    addTearDown(container.dispose);
    expect(backendClient(), same(Supabase.instance.client));
    expect(
      container.read(supabaseClientProvider),
      same(Supabase.instance.client),
    );
    expect(container.read(supabaseReadyProvider), isTrue);

    // A started client wins in a build without a profile too.
    BackendBuildProfile.debugSelectedOverride =
        BackendBuildProfile.unconfigured;
    final local = ProviderContainer();
    addTearDown(local.dispose);
    expect(local.read(supabaseClientProvider), same(Supabase.instance.client));
    expect(local.read(supabaseReadyProvider), isFalse);
  });
}

class _NoSockets extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      throw StateError('A build without a backend opened a connection');
}
