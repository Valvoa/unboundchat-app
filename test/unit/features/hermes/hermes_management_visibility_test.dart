// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart' show Value;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/utils/log_ref.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/features/hermes/hermes_management_models.dart';
import 'package:unboundchat/features/hermes/hermes_management_repository.dart';
import 'package:unboundchat/features/hermes/hermes_management_visibility.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/storage/secure_storage_read_cache.dart';

import '../../../helpers/test_database.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SecureStorageReadCache.clearAll();
    FlutterSecureStorage.setMockInitialValues({});
  });

  testWidgets('obsolete gateway recovery leaves no route subscription', (
    tester,
  ) async {
    const identity = LocalDataIdentity.guest();
    final storage = _HeldStorage();
    final journal = SecureProtocolStore(
      identity: identity,
      binding: 'gw-journal',
      storage: storage,
      requireCurrent: () {},
    );
    var registryChecks = 0;
    final store = HermesE2eGatewayStore(
      identity: identity,
      requireCurrent: () => registryChecks++,
    );
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final container = ProviderContainer(
      overrides: [
        hermesE2eGatewayStoreProvider.overrideWithValue(store),
        consolePairingInstallationJournalProvider.overrideWithValue(
          ConsolePairingInstallationJournal(
            journal: journal,
            protocol: (_) => throw StateError('unexpected entry'),
            install: (_, _) => throw StateError('unexpected install'),
          ),
        ),
      ],
    );
    container.read(hermesE2eGatewaysProvider);
    await tester.pump();
    expect(storage.readStarted.isCompleted, isTrue);
    container.invalidate(hermesE2eGatewaysProvider);
    storage.release.complete();
    await tester.pump(const Duration(seconds: 1));
    expect(HermesE2eGatewayStore.hasRouteListeners, isFalse);
    expect(registryChecks, 0);
    expect(lines.join(), isNot(contains('startup_cleanup_unknown')));

    final subscription = container.listen(hermesE2eGatewaysProvider, (_, _) {});
    expect(await container.read(hermesE2eGatewaysProvider.future), isEmpty);
    expect(HermesE2eGatewayStore.hasRouteListeners, isTrue);
    expect(registryChecks, greaterThan(0));
    await const FlutterSecureStorage().write(
      key: 'unboundchat.guest.e2e_v1.gw-one.state',
      value: jsonEncode({
        'v': 1,
        'mode': 'e2e_v1',
        'list': {
          'body': {'binding': 'gw-one'},
        },
      }),
    );
    await store.paired(
      SecureProtocolStore(
        identity: identity,
        binding: 'gw-one',
        requireCurrent: () {},
      ),
      url: 'wss://mailbox.example/e2e/v1',
      routing: 'hosted',
    );
    await tester.pump();
    expect(
      await container.read(hermesE2eGatewaysProvider.future),
      contains('gw-one'),
    );
    subscription.close();
    container.dispose();
    await tester.pump();
    expect(HermesE2eGatewayStore.hasRouteListeners, isFalse);
    expect(tester.takeException(), isNull);
  });

  test(
    'identical topology recomputes once and real changes publish immediately',
    () async {
      final cache = _Cache();
      var authorityChecks = 0;
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final container = ProviderContainer(
        overrides: [
          hermesManagementCacheRepositoryProvider.overrideWithValue(cache),
          hermesE2eGatewayStoreProvider.overrideWithValue(
            HermesE2eGatewayStore(
              identity: const LocalDataIdentity.guest(),
              requireCurrent: () => authorityChecks++,
            ),
          ),
        ],
      );
      final values = <HermesCachedManagementTopology>[];
      final subscription = container.listen(
        hermesCachedManagementTopologyProvider,
        (_, next) {
          if (next case AsyncData(:final value)) values.add(value);
        },
      );
      addTearDown(() async {
        subscription.close();
        container.dispose();
        await cache.changes.close();
      });
      await _drain();
      cache.changes.add(_topology());
      await container.read(hermesCachedManagementTopologyProvider.future);
      final initialChecks = authorityChecks;
      for (var i = 0; i < 50; i++) {
        // Fresh objects mirror Drift's projections after unrelated table writes.
        cache.changes.add(_topology());
        await _drain();
      }
      expect(authorityChecks, initialChecks);
      expect(_refreshCount(logs), 1);
      expect(values, hasLength(1));

      cache.changes.add(_topology(name: 'Renamed'));
      await _drain();
      expect(
        values.last.gateways.single.channels.single.displayName,
        'Renamed',
      );
      expect(authorityChecks, greaterThan(initialChecks));
      final renamedChecks = authorityChecks;

      cache.changes.add(_topology(gatewayId: 'new-gateway'));
      await _drain();
      expect(values.last.gateways.single.gatewayId, 'new-gateway');
      expect(authorityChecks, greaterThan(renamedChecks));
    },
  );

  test(
    'unrelated conversation writes do not refresh management visibility',
    () async {
      final db = createTestDatabase();
      var authorityChecks = 0;
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          hermesE2eGatewayStoreProvider.overrideWithValue(
            HermesE2eGatewayStore(
              identity: const LocalDataIdentity.guest(),
              requireCurrent: () => authorityChecks++,
            ),
          ),
        ],
      );
      addTearDown(() async {
        container.dispose();
        await db.close();
      });
      final messenger = container.read(hermesMessengerRepositoryProvider);
      HermesTopologySnapshot snapshot(String name) => HermesTopologySnapshot(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
        gateways: [
          HermesTopologyGateway(
            gatewayId: 'gw-one',
            channels: [
              HermesTopologyChannel(
                channelId: 'channel-one',
                displayName: name,
                archived: false,
              ),
            ],
          ),
        ],
      );
      await messenger.applyTopologySnapshot(snapshot('General'));
      final subscription = container.listen(
        hermesCachedManagementTopologyProvider,
        (_, _) {},
      );
      addTearDown(subscription.close);
      await container.read(hermesCachedManagementTopologyProvider.future);
      final initialChecks = authorityChecks;
      for (var i = 0; i < 10; i++) {
        await db
            .update(db.conversations)
            .write(
              ConversationsCompanion(
                updatedAt: Value(
                  DateTime(2026, 1, 1).add(Duration(seconds: i)),
                ),
              ),
            );
        await _drain();
      }
      expect(authorityChecks, initialChecks);

      await messenger.applyTopologySnapshot(snapshot('Renamed'));
      await _drain();
      expect(
        container
            .read(hermesCachedManagementTopologyProvider)
            .requireValue
            .gateways
            .single
            .channels
            .single
            .displayName,
        'Renamed',
      );
      expect(authorityChecks, greaterThan(initialChecks));
    },
  );

  test('rapid real changes keep refresh diagnostics bounded', () async {
    final cache = _Cache();
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final container = ProviderContainer(
      overrides: [
        hermesManagementCacheRepositoryProvider.overrideWithValue(cache),
        hermesE2eGatewayStoreProvider.overrideWithValue(
          HermesE2eGatewayStore(
            identity: const LocalDataIdentity.guest(),
            requireCurrent: () {},
          ),
        ),
      ],
    );
    final subscription = container.listen(
      hermesCachedManagementTopologyProvider,
      (_, _) {},
    );
    addTearDown(() async {
      subscription.close();
      container.dispose();
      await cache.changes.close();
    });
    await _drain();
    for (var i = 0; i < 50; i++) {
      cache.changes.add(_topology(name: 'Change $i'));
      await _drain();
      expect(
        container
            .read(hermesCachedManagementTopologyProvider)
            .requireValue
            .gateways
            .single
            .channels
            .single
            .displayName,
        'Change $i',
      );
    }
    expect(_refreshCount(logs), 1);
    expect(
      logs.where((line) => line.contains('event=api.hermes_management.ok')),
      hasLength(1),
    );
  });

  test(
    'visibility logs each mode and exact blocked binding independently',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      const identity = LocalDataIdentity.guest();
      const simple = 'gw-simple-111111111';
      const encrypted = 'gw-encrypted-222222222';
      const migrated = 'gw-migrated-333333333';
      const retired = 'gw-retired-444444444';
      await SecureProtocolStore(
        identity: identity,
        binding: retired,
        requireCurrent: () {},
      ).retire();
      await const FlutterSecureStorage().write(
        key: 'unboundchat.guest.e2e_gateways_v1',
        value: jsonEncode({
          encrypted: {
            'mode': 'e2e_v1',
            'url': 'wss://mailbox.example/e2e/v1',
            'routing': 'hosted',
            'legacySource': migrated,
          },
        }),
      );
      final visible = await hermesManagementVisibleGatewayIds(
        HermesE2eGatewayStore(identity: identity, requireCurrent: () {}),
        [simple, encrypted, migrated, retired],
      );
      expect(visible, {simple, encrypted});
      for (final state in [
        'legacy_allowed',
        'encrypted_pinned',
        'migrated_source',
        'retired_or_blocked',
      ]) {
        expect(
          logs,
          contains(
            allOf(
              contains('stage=agent_visibility'),
              contains('bindingState=$state'),
              contains('gatewayRef='),
            ),
          ),
        );
      }
      for (final (id, state) in [
        (simple, 'legacy_allowed'),
        (encrypted, 'encrypted_pinned'),
        (migrated, 'migrated_source'),
        (retired, 'retired_or_blocked'),
      ]) {
        expect(
          logs,
          contains(
            allOf(
              contains('gatewayRef=${LogRef.opaque(id).token}'),
              contains('bindingState=$state'),
            ),
          ),
        );
      }
      expect(
        logs,
        contains(
          allOf(
            contains('gatewayRef=${LogRef.opaque(encrypted).token}'),
            contains('legacySourceRef=${LogRef.opaque(migrated).token}'),
          ),
        ),
      );
      expect(logs.join(), isNot(contains(simple)));
      expect(logs.join(), isNot(contains('mailbox.example')));
    },
  );

  test('new retirement refusals bypass sampling without repeating', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    const identity = LocalDataIdentity.guest();
    final store = HermesE2eGatewayStore(
      identity: identity,
      requireCurrent: () {},
    );
    final protocol = SecureProtocolStore(
      identity: identity,
      binding: 'gw-one',
      requireCurrent: () {},
    );
    Future<Set<String>> visible() =>
        hermesManagementVisibleGatewayIds(store, ['gw-one']);
    int refusals() =>
        logs.where((line) => line.contains('reason=downgrade_refused')).length;

    expect(await visible(), {'gw-one'});
    await protocol.retire();
    for (var i = 0; i < 50; i++) {
      expect(await visible(), isEmpty);
    }
    expect(refusals(), 1);
    expect(_refreshCount(logs), 1);
    expect(logs.join(), contains('errorCode=agent_selection_unavailable'));
    expect(logs.join(), contains('errorRuntimeType=ApplicationError'));

    // A verified replacement can make the agent eligible again in this window.
    await const FlutterSecureStorage().delete(
      key: 'unboundchat.guest.e2e_v1.gw-one.state',
    );
    expect(await visible(), {'gw-one'});
    await protocol.retire();
    expect(await visible(), isEmpty);
    expect(refusals(), 2);
  });

  test(
    'superseded visibility reads cannot publish obsolete topology',
    () async {
      final cache = _Cache();
      final storage = _HeldStorage();
      var authorityChecks = 0;
      final store = HermesE2eGatewayStore(
        identity: const LocalDataIdentity.guest(),
        requireCurrent: () => authorityChecks++,
        storage: storage,
      );
      final container = ProviderContainer(
        overrides: [
          hermesManagementCacheRepositoryProvider.overrideWithValue(cache),
          hermesE2eGatewayStoreProvider.overrideWithValue(store),
        ],
      );
      final names = <String>[];
      final subscription = container.listen(
        hermesCachedManagementTopologyProvider,
        (_, next) {
          if (next case AsyncData(:final value)) {
            names.add(value.gateways.single.channels.single.displayName);
          }
        },
      );
      addTearDown(() async {
        subscription.close();
        container.dispose();
        await cache.changes.close();
      });
      await _drain();
      cache.changes.add(_topology(name: 'Obsolete'));
      await storage.readStarted.future;
      for (var i = 0; i < 30; i++) {
        cache.changes.add(_topology(name: 'Intermediate $i'));
      }
      cache.changes.add(_topology(name: 'Newest'));
      await _drain();
      storage.release.complete();
      await _drain();
      expect(names, ['Newest']);
      expect(
        authorityChecks,
        lessThanOrEqualTo(8),
        reason: 'Only the running and newest snapshots may read routes',
      );
    },
  );

  test(
    'pairing, mode change and removal recheck unchanged SQL topology',
    () async {
      const identity = LocalDataIdentity.guest();
      final store = HermesE2eGatewayStore(
        identity: identity,
        requireCurrent: () {},
      );
      final protocol = SecureProtocolStore(
        identity: identity,
        binding: 'gw-one',
        requireCurrent: () {},
      );
      // A durable retired route starts hidden even though its transcript survives.
      await protocol.retire();
      var routeChanges = 0;
      final routes = store.routeChanges.listen((_) => routeChanges++);
      addTearDown(routes.cancel);
      final cache = _Cache()..current = _topology();
      final container = ProviderContainer(
        overrides: [
          hermesManagementCacheRepositoryProvider.overrideWithValue(cache),
          hermesE2eGatewayStoreProvider.overrideWithValue(store),
        ],
      );
      final subscription = container.listen(
        hermesCachedManagementTopologyProvider,
        (_, _) {},
      );
      addTearDown(() async {
        subscription.close();
        container.dispose();
        await cache.changes.close();
      });
      expect(
        (await container.read(
          hermesCachedManagementTopologyProvider.future,
        )).gateways,
        isEmpty,
      );

      // Fixture represents an already verified pairing commit, with no network.
      await const FlutterSecureStorage().write(
        key: 'unboundchat.guest.e2e_v1.gw-one.state',
        value: jsonEncode({
          'v': 1,
          'mode': 'e2e_v1',
          'list': {
            'body': {'binding': 'gw-one'},
          },
        }),
      );
      await store.paired(
        protocol,
        url: 'wss://mailbox.example/e2e/v1',
        routing: 'hosted',
      );
      await _drain();
      expect(
        container
            .read(hermesCachedManagementTopologyProvider)
            .requireValue
            .gateways,
        hasLength(1),
      );

      await store.paired(
        protocol,
        url: 'wss://mailbox.example/e2e/v1',
        routing: 'embedded',
      );
      await _drain();
      expect(
        container
            .read(hermesCachedManagementTopologyProvider)
            .requireValue
            .gateways,
        hasLength(1),
      );

      expect(routeChanges, 2);
      // Repeated pairing/list commits are not a mode change.
      await store.paired(
        protocol,
        url: 'wss://mailbox.example/e2e/v1',
        routing: 'embedded',
      );
      await _drain();
      expect(routeChanges, 2);

      await store.removeBinding('gw-one');
      await _drain();
      expect(routeChanges, 3);
      expect(
        container
            .read(hermesCachedManagementTopologyProvider)
            .requireValue
            .gateways,
        isEmpty,
      );
    },
  );

  for (final superseded in [false, true]) {
    test(
      'protected read failure is diagnosed when superseded=$superseded',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final cache = _Cache();
        final storage = _HeldStorage(fail: true);
        final container = ProviderContainer(
          overrides: [
            hermesManagementCacheRepositoryProvider.overrideWithValue(cache),
            hermesE2eGatewayStoreProvider.overrideWithValue(
              HermesE2eGatewayStore(
                identity: const LocalDataIdentity.guest(),
                requireCurrent: () {},
                storage: storage,
              ),
            ),
          ],
        );
        final errors = <Object>[];
        final subscription = container.listen(
          hermesCachedManagementTopologyProvider,
          (_, next) {
            if (next case AsyncError(:final error)) errors.add(error);
          },
        );
        addTearDown(() async {
          subscription.close();
          container.dispose();
          await cache.changes.close();
        });
        await _drain();
        cache.changes.add(_topology());
        await storage.readStarted.future;
        if (superseded) cache.changes.add(_topology(name: 'Recovered'));
        storage.release.complete();
        await _drain();
        final failures = logs
            .where(
              (line) => line.contains('event=api.hermes_management.degraded'),
            )
            .toList();
        expect(failures, hasLength(1));
        expect(failures.single, contains('errorRuntimeType='));
        expect(
          failures.single,
          contains('errorCode=agent_selection_unavailable'),
        );
        if (superseded) {
          expect(errors, isEmpty);
          expect(
            container
                .read(hermesCachedManagementTopologyProvider)
                .requireValue
                .gateways
                .single
                .channels
                .single
                .displayName,
            'Recovered',
          );
        } else {
          expect(errors, hasLength(1));
        }
      },
    );
  }

  test('disposed visibility stream does not publish a late read', () async {
    final cache = _Cache();
    final storage = _HeldStorage();
    final container = ProviderContainer(
      overrides: [
        hermesManagementCacheRepositoryProvider.overrideWithValue(cache),
        hermesE2eGatewayStoreProvider.overrideWithValue(
          HermesE2eGatewayStore(
            identity: const LocalDataIdentity.guest(),
            requireCurrent: () {},
            storage: storage,
          ),
        ),
      ],
    );
    final values = <HermesCachedManagementTopology>[];
    container.listen(hermesCachedManagementTopologyProvider, (_, next) {
      if (next case AsyncData(:final value)) values.add(value);
    });
    await _drain();
    cache.changes.add(_topology());
    await storage.readStarted.future;
    container.dispose();
    storage.release.complete();
    await _drain();
    expect(values, isEmpty);
    await cache.changes.close();
  });
}

int _refreshCount(List<String> logs) => logs
    .where(
      (line) =>
          line.contains('event=api.hermes_management.started') &&
          line.contains('stage=agent_visibility'),
    )
    .length;

Future<void> _drain() async {
  for (var i = 0; i < 5; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

HermesCachedManagementTopology _topology({
  String gatewayId = 'gw-one',
  String name = 'General',
}) => HermesCachedManagementTopology([
  HermesCachedManagementGateway(
    gatewayId: gatewayId,
    availability: HermesManagementGatewayAvailability.available,
    recoveryBlocked: false,
    channels: [
      HermesCachedManagementChannel(
        gatewayId: gatewayId,
        channelId: 'channel-one',
        displayName: name,
        availability: HermesManagementChannelAvailability.available,
        localConversationId: 1,
      ),
    ],
  ),
]);

class _Cache implements HermesManagementCacheRepository {
  HermesCachedManagementTopology? current;

  final changes = StreamController<HermesCachedManagementTopology>.broadcast(
    sync: true,
  );

  @override
  Stream<HermesCachedManagementTopology> watchManagementTopology() =>
      Stream.multi((sink) {
        final subscription = changes.stream.listen(sink.add);
        sink.onCancel = subscription.cancel;
        if (current case final topology?) sink.add(topology);
      });
}

class _HeldStorage extends FlutterSecureStorage {
  _HeldStorage({this.fail = false});

  final bool fail;
  final readStarted = Completer<void>();
  final release = Completer<void>();

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (!readStarted.isCompleted) {
      readStarted.complete();
      await release.future;
      if (fail) throw StateError('synthetic read failure');
    }
    return null;
  }
}
