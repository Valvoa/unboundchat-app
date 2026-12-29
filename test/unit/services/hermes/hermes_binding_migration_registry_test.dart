// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/hermes/hermes_management_visibility.dart';
import 'package:unboundchat/features/hermes/hermes_management_repository.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import 'package:unboundchat/services/hermes/hermes_binding_migration_registry.dart';
import 'package:unboundchat/services/hermes/supabase_hermes_binding_migration_registry.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/storage/secure_storage_read_cache.dart';

const legacy = 'gw-legacy-111111111';
const encrypted = 'gw-encrypted-222222222';
const unrelated = 'gw-unrelated-333333333';
final identity = LocalDataIdentity.authenticated('account-a');

Map<String, dynamic> association({
  String owner = 'account-a',
  String state = 'active',
  String replacement = encrypted,
}) => {
  'user_id': owner,
  'legacy_binding_id': legacy,
  'encrypted_binding_id': replacement,
  'revision': 1,
  'state': state,
};

Future<HermesE2eGatewayStore> installed({
  HermesBindingMigrationRegistry? registry,
  bool pin = false,
  bool enrolled = true,
}) async {
  FlutterSecureStorage.setMockInitialValues({
    'unboundchat.${identity.namespace}.e2e_gateways_v1': jsonEncode({
      if (enrolled)
        encrypted: {
          'mode': 'e2e_v1',
          'url': 'wss://mailbox.example/e2e/v1',
          'routing': 'hosted',
          if (pin) 'legacySource': legacy,
        },
    }),
  });
  return HermesE2eGatewayStore(
    identity: identity,
    requireCurrent: () {},
    bindingMigrations: registry,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late List<Map<String, dynamic>> rows;
  late List<(String, String)> seeds;
  late List<String> logs;
  late HermesBindingMigrationRegistry registry;
  setUp(() {
    SecureStorageReadCache.clearAll();
    SharedPreferences.setMockInitialValues({});
    rows = [association()];
    seeds = [];
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
    registry = HermesBindingMigrationRegistry(
      ownerId: 'account-a',
      requireCurrent: () {},
      loadRows: () async => rows,
      seedRow: (source, target) async {
        seeds.add((source, target));
        if (rows.isEmpty) rows.add(association());
      },
    );
  });
  tearDown(AppLogger.instance.clearSessionSink);

  test('fresh enrolled device shows one agent from account registry', () async {
    final store = await installed(registry: registry);
    expect(
      await hermesManagementVisibleGatewayIds(store, {legacy, encrypted}),
      {encrypted},
    );
    expect(seeds, isEmpty);
    expect(logs.any((line) => line.contains('migrated_source_remote')), isTrue);
  });

  test(
    'PC remains hidden and unrelated legacy binding stays visible',
    () async {
      final store = await installed(registry: registry, pin: true);
      expect(
        await hermesManagementVisibleGatewayIds(store, {
          legacy,
          encrypted,
          unrelated,
        }),
        {encrypted, unrelated},
      );
      expect(seeds, isEmpty);
      await expectLater(store.requireLegacy(legacy), throwsFormatException);
    },
  );

  test('association without local enrollment cannot hide a binding', () async {
    final store = await installed(registry: registry, enrolled: false);
    expect(await hermesManagementVisibleGatewayIds(store, {legacy}), {legacy});
  });

  test(
    'retraction restores visibility and protected pin cannot reseed',
    () async {
      final store = await installed(registry: registry, pin: true);
      expect(
        await hermesManagementVisibleGatewayIds(store, {legacy, encrypted}),
        {encrypted},
      );
      rows = [association(state: 'retracted')];
      expect(
        await hermesManagementVisibleGatewayIds(store, {legacy, encrypted}),
        {legacy, encrypted},
      );
      expect(seeds, isEmpty);
      await expectLater(store.requireLegacy(legacy), throwsFormatException);
    },
  );

  test('unchanged cached topology observes account retraction', () async {
    final store = await installed(registry: registry, pin: true);
    final source = StreamController<HermesCachedManagementTopology>();
    final snapshots = <Set<String>>[];
    final initial = Completer<void>();
    final restored = Completer<void>();
    final stream = watchHermesManagementVisibility(
      store,
      source.stream,
      registryRefreshInterval: const Duration(milliseconds: 20),
    );
    final subscription = stream.listen((topology) {
      snapshots.add(topology.excludedGatewayIds);
      if (!initial.isCompleted) initial.complete();
      if (!topology.excludedGatewayIds.contains(legacy) &&
          !restored.isCompleted) {
        restored.complete();
      }
    });
    addTearDown(() async {
      await subscription.cancel();
      await source.close();
    });
    source.add(
      HermesCachedManagementTopology([], knownGatewayIds: {legacy, encrypted}),
    );
    await initial.future;
    expect(snapshots.last, {legacy});
    rows = [association(state: 'retracted')];
    await restored.future.timeout(const Duration(seconds: 1));
    expect(snapshots.last, isEmpty);
  });

  test(
    'a registry cannot seed or read through another account partition',
    () async {
      rows.clear();
      await installed(pin: true);
      final store = HermesE2eGatewayStore(
        identity: LocalDataIdentity.authenticated('account-b'),
        requireCurrent: () {},
        bindingMigrations: registry,
      );
      expect(await registry.associations(store), isNull);
      expect(seeds, isEmpty);
      expect(logs.join(), contains('registry_unavailable'));
    },
  );

  test('cross-account records fail open and log without raw IDs', () async {
    rows = [association(owner: 'forged-account')];
    final store = await installed(registry: registry);
    expect(
      await hermesManagementVisibleGatewayIds(store, {legacy, encrypted}),
      {legacy, encrypted},
    );
    expect(logs.any((line) => line.contains('registry_unavailable')), isTrue);
    expect(logs.any((line) => line.contains('errorRuntimeType=')), isTrue);
    expect(logs.any((line) => line.contains('errorCode=')), isTrue);
    expect(logs.join(), isNot(contains('forged-account')));
    expect(logs.join(), isNot(contains(legacy)));
  });

  for (final pin in [false, true]) {
    test('registry read failure stays visible and logged (pin=$pin)', () async {
      registry = HermesBindingMigrationRegistry(
        ownerId: 'account-a',
        requireCurrent: () {},
        loadRows: () async => throw StateError('synthetic-private-sentinel'),
        seedRow: (_, _) async => fail('Read failure must not seed'),
      );
      final store = await installed(registry: registry, pin: pin);
      expect(
        await hermesManagementVisibleGatewayIds(store, {legacy, encrypted}),
        {legacy, encrypted},
      );
      expect(logs.any((line) => line.contains('registry_unavailable')), isTrue);
      expect(logs.any((line) => line.contains('errorRuntimeType=')), isTrue);
      expect(logs.join(), isNot(contains('synthetic-private-sentinel')));
    });
  }

  test(
    'timed out registry read is visible with unknown outcome logged',
    () async {
      final pending = Completer<List<Map<String, dynamic>>>();
      registry = HermesBindingMigrationRegistry(
        ownerId: 'account-a',
        requireCurrent: () {},
        budget: const Duration(milliseconds: 10),
        loadRows: () => pending.future,
        seedRow: (_, _) async => fail('No pin'),
      );
      final store = await installed(registry: registry);
      expect(
        await hermesManagementVisibleGatewayIds(store, {legacy, encrypted}),
        {legacy, encrypted},
      );
      expect(logs.any((line) => line.contains('timed_out')), isTrue);
      pending.complete([association()]);
      await Future<void>.delayed(Duration.zero);
    },
  );

  test(
    'a protected pin seeds even before saved topology has any rows',
    () async {
      rows.clear();
      final store = await installed(registry: registry, pin: true);
      expect(await hermesManagementVisibleGatewayIds(store, {}), isEmpty);
      expect(seeds, [(legacy, encrypted)]);
    },
  );

  test(
    'only protected pins seed, and subsequent reads are idempotent',
    () async {
      rows.clear();
      final store = await installed(registry: registry, pin: true);
      expect(await registry.associations(store), {legacy: encrypted});
      expect(await registry.associations(store), {legacy: encrypted});
      expect(seeds, [(legacy, encrypted)]);
    },
  );

  test(
    'advisory preference and matching names are never seed evidence',
    () async {
      rows.clear();
      final preferences = await LocalDataPreferences.getInstance(identity);
      await preferences.setString(
        'hermes_migrations_v1',
        jsonEncode({legacy: encrypted}),
      );
      final store = await installed(registry: registry);
      expect(await registry.associations(store), isEmpty);
      expect(seeds, isEmpty);
    },
  );

  test(
    'seed failure stays visible and logs; retry reconciles the row',
    () async {
      rows.clear();
      var failing = true;
      registry = HermesBindingMigrationRegistry(
        ownerId: 'account-a',
        requireCurrent: () {},
        loadRows: () async => rows,
        seedRow: (_, _) async {
          if (failing) throw StateError('synthetic failure');
          rows = [association()];
        },
      );
      final store = await installed(registry: registry, pin: true);
      expect(
        await hermesManagementVisibleGatewayIds(store, {legacy, encrypted}),
        {legacy, encrypted},
      );
      expect(
        logs.any((line) => line.contains('registry_seed_unavailable')),
        isTrue,
      );
      failing = false;
      expect(
        await hermesManagementVisibleGatewayIds(store, {legacy, encrypted}),
        {encrypted},
      );
    },
  );

  test(
    'late seed settlement cannot overwrite retraction or report success',
    () async {
      rows.clear();
      final pending = Completer<void>();
      registry = HermesBindingMigrationRegistry(
        ownerId: 'account-a',
        requireCurrent: () {},
        budget: const Duration(milliseconds: 10),
        loadRows: () async => rows,
        seedRow: (source, target) async {
          seeds.add((source, target));
          rows = [association()];
          await pending.future;
        },
      );
      final store = await installed(registry: registry, pin: true);
      expect(await registry.associations(store), isNull);
      expect(logs.join(), contains('timed_out'));
      rows = [association(state: 'retracted')];
      pending.complete();
      await Future<void>.delayed(Duration.zero);
      expect(await registry.associations(store), isEmpty);
      expect(seeds, [(legacy, encrypted)]);
      expect(
        logs.where(
          (line) =>
              line.contains('event=api.hermes_management.ok') &&
              line.contains('stage=registry_seed'),
        ),
        isEmpty,
      );
    },
  );

  test(
    'seed losing to retraction uses readback and preserves history',
    () async {
      rows.clear();
      registry = HermesBindingMigrationRegistry(
        ownerId: 'account-a',
        requireCurrent: () {},
        loadRows: () async => rows,
        seedRow: (_, _) async => rows = [association(state: 'retracted')],
      );
      final store = await installed(registry: registry, pin: true);
      expect(
        await hermesManagementVisibleGatewayIds(store, {legacy, encrypted}),
        {legacy, encrypted},
      );
      expect(rows.single['state'], 'retracted');
    },
  );

  test(
    'retired account owner cannot publish a pending registry read',
    () async {
      final pending = Completer<List<Map<String, dynamic>>>();
      var current = true;
      registry = HermesBindingMigrationRegistry(
        ownerId: 'account-a',
        requireCurrent: () {
          if (!current) throw StateError('retired owner');
        },
        loadRows: () => pending.future,
        seedRow: (_, _) async => fail('Retired owner cannot seed'),
      );
      final store = await installed(registry: registry);
      final result = registry.associations(store);
      current = false;
      pending.complete([association()]);
      expect(await result, isNull);
      expect(logs.any((line) => line.contains('registry_unavailable')), isTrue);
    },
  );

  test(
    'Supabase adapter scopes reads and conflict-ignore seed to owner',
    () async {
      var saved = false;
      final client = SupabaseClient(
        'https://registry.example',
        'synthetic-anon-key',
        httpClient: MockClient((request) async {
          expect(request.url.path, '/rest/v1/hermes_binding_migrations');
          if (request.method == 'GET') {
            expect(request.url.queryParameters['user_id'], 'eq.account-a');
            return http.Response(
              jsonEncode(saved ? [association()] : []),
              200,
              headers: {'content-type': 'application/json'},
              request: request,
            );
          }
          expect(request.method, 'POST');
          expect(
            request.headers['Prefer'],
            contains('resolution=ignore-duplicates'),
          );
          expect(
            request.url.queryParameters['on_conflict'],
            'user_id,legacy_binding_id',
          );
          expect(jsonDecode(request.body), {
            'user_id': 'account-a',
            'legacy_binding_id': legacy,
            'encrypted_binding_id': encrypted,
            'revision': 1,
            'state': 'active',
          });
          saved = true;
          return http.Response('', 201, request: request);
        }),
      );
      addTearDown(client.dispose);
      registry = supabaseHermesBindingMigrationRegistry(
        client: client,
        ownerId: 'account-a',
        requireCurrent: () {},
      );
      final store = await installed(registry: registry, pin: true);
      expect(await registry.associations(store), {legacy: encrypted});
      expect(await registry.associations(store), {legacy: encrypted});
    },
  );
}
