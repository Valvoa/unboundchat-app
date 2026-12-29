// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/e2e/data/hermes_binding_migration_registry_provider.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/storage/secure_storage_read_cache.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SecureStorageReadCache.clearAll();
    FlutterSecureStorage.setMockInitialValues({});
  });

  test('Guest never constructs an account Supabase client', () {
    final container = ProviderContainer(
      overrides: [
        localDataIdentityProvider.overrideWith(
          () => _Identity(const LocalDataIdentity.guest()),
        ),
        supabaseClientProvider.overrideWith(
          (_) => throw StateError('No client'),
        ),
      ],
    );
    addTearDown(container.dispose);
    expect(container.read(hermesBindingMigrationRegistryProvider), isNull);
  });

  test(
    'account gateway store uses the account migration registry provider',
    () {
      final container = ProviderContainer(
        overrides: [
          localDataIdentityProvider.overrideWith(
            () => _Identity(LocalDataIdentity.authenticated('account-a')),
          ),
          supabaseReadyProvider.overrideWithValue(false),
        ],
      );
      addTearDown(container.dispose);
      final registry = container.read(hermesBindingMigrationRegistryProvider);
      expect(registry, isNotNull);
      expect(
        container.read(hermesE2eGatewayStoreProvider).bindingMigrations,
        same(registry),
      );
    },
  );

  test('JWT refresh preserves the account registry instance', () async {
    final authChanges = StreamController<AuthState>.broadcast(sync: true);
    final client = SupabaseClient('https://registry.example', 'synthetic-key');
    addTearDown(client.dispose);
    addTearDown(authChanges.close);
    final container = ProviderContainer(
      overrides: [
        localDataIdentityProvider.overrideWith(
          () => _Identity(LocalDataIdentity.authenticated('account-a')),
        ),
        supabaseReadyProvider.overrideWithValue(true),
        supabaseClientProvider.overrideWithValue(client),
        supabaseAuthStateProvider.overrideWith((_) => authChanges.stream),
      ],
    );
    addTearDown(container.dispose);
    final first = container.read(hermesBindingMigrationRegistryProvider);
    await Future<void>.delayed(Duration.zero);
    authChanges.add(const AuthState(AuthChangeEvent.tokenRefreshed, null));
    await Future<void>.delayed(Duration.zero);
    expect(container.read(hermesBindingMigrationRegistryProvider), same(first));
  });

  test('uninitialized account registry fails open with diagnostics', () async {
    final identity = LocalDataIdentity.authenticated('account-a');
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final container = ProviderContainer(
      overrides: [
        localDataIdentityProvider.overrideWith(() => _Identity(identity)),
        supabaseReadyProvider.overrideWithValue(false),
        supabaseClientProvider.overrideWith(
          (_) => throw StateError('No client'),
        ),
      ],
    );
    addTearDown(container.dispose);
    final registry = container.read(hermesBindingMigrationRegistryProvider)!;
    expect(
      await registry.associations(
        HermesE2eGatewayStore(
          identity: identity,
          requireCurrent: () {},
          bindingMigrations: registry,
        ),
      ),
      isNull,
    );
    expect(logs.join(), contains('registry_unavailable'));
    expect(logs.join(), contains('errorRuntimeType='));
    expect(logs.join(), contains('errorCode='));
  });
}

class _Identity extends LocalDataIdentityNotifier {
  _Identity(this.identity);
  final LocalDataIdentity identity;
  @override
  LocalDataIdentity build() => identity;
}
