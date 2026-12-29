// SPDX-License-Identifier: MIT
// "Remove from this device": the durable per-partition mark,
// the Settings "Not on the server" section and the removal decision.
import 'dart:async';

import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/chat/data/providers/conversation_list_provider.dart';
import 'package:unboundchat/features/chat/domain/engine_ref.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/e2e/data/agent_profile_provider.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/features/e2e/data/e2e_runtime_provider.dart';
import 'package:unboundchat/features/e2e/data/hermes_migration_store.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_device_agents.dart';
import 'package:unboundchat/features/hermes/hermes_management_controller.dart';
import 'package:unboundchat/features/hermes/hermes_management_models.dart';
import 'package:unboundchat/features/hermes/hermes_management_repository.dart';
import 'package:unboundchat/features/hermes/hermes_removed_agents.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/free_tier/agent_free_tier_provider.dart';
import 'package:unboundchat/services/hermes/hermes_relay_client.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../widget/e2e/migration_removal_test_support.dart';

// Both saved Simple agents; the shared remote lists both, disconnected.
const _x = migrationSource;
const _y = otherSimple;
const _e2e = 'gateway-e2e';
const _replaced = 'gateway-replaced';
const _owner = 'account-one';
const _available = HermesGatewayAvailability.available;
const _removed = HermesDeviceRemovalOutcome.removed;
const _cancelled = HermesDeviceRemovalOutcome.cancelled;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late List<String> logs;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
  });
  Iterable<String> removalEvents(String outcome) => logs.where(
    (line) =>
        line.contains('event=ui.hermes_device_removal.') &&
        line.contains('outcome=$outcome'),
  );

  group('the "Not on the server" section', () {
    test('after an applied list lists a not-named Simple agent in Settings, '
        'never in the menu or as a card; before a list it is an "Unknown" '
        'card (red test 3)', () async {
      final scope = await _Scope.create(rows: {_x: _available, _y: _available});
      await scope.settings();
      expect(scope.controller.notOnServerGatewayIds, isEmpty);
      expect(scope.cards(), {_x: null, _y: null});

      scope.listed({_x: false});
      expect(await scope.menu(), {_x});
      await scope.settings();
      expect(scope.controller.notOnServerGatewayIds, [_y]);
      expect(scope.cards(), {_x: false});
    });

    test('is empty while the E2E state is loading or failed; the same ghost '
        'is listed once it is known (positive control)', () async {
      for (final routes in [Completer<void>(), null]) {
        final scope = await _Scope.create(
          rows: {_x: _available, _y: _available},
          routesHold: routes,
          routesFailure: routes == null ? StateError('unreadable') : null,
        );
        scope.listed({_x: false});
        await scope.settings();
        expect(scope.controller.notOnServerGatewayIds, isEmpty);
        expect(scope.controller.canRemoveFromDevice(_y), isFalse);
      }
      final known = await _Scope.create(rows: {_x: _available, _y: _available});
      known.listed({_x: false});
      await known.settings();
      expect(known.controller.notOnServerGatewayIds, [_y]);
    });

    test(
      'keeps a just-revoked agent and a relay-absent one out (T7)',
      () async {
        final scope = await _Scope.create(
          rows: {_x: _available, _y: _available},
        );
        scope.listed({});
        await scope.settings();
        expect(
          scope.controller.notOnServerGatewayIds,
          unorderedEquals([_x, _y]),
        );

        // The relay lists neither from here on, so only the filters decide.
        scope.remote.revoked.add(_y);
        // A revoke from Settings: the relay deleted it, it is not a ghost.
        await scope.controller.revokeGateway(_x);
        scope.listed({});
        await scope.settings();
        expect(scope.controller.notOnServerGatewayIds, [_y]);
        // Confirmed absent on the relay: hidden as on master, not listed.
        scope.container
            .read(hermesManagementAbsentGatewayIdsProvider.notifier)
            .state = {
          _y,
        };
        await scope.settings();
        expect(scope.controller.notOnServerGatewayIds, isEmpty);
        expect(scope.controller.canRemoveFromDevice(_y), isFalse);
      },
    );
  });

  group('Remove from this device', () {
    test(
      'writes one mark, deletes no row and calls no relay; the agent '
      'leaves the section, the cards and the menu (red test 4, inv 1)',
      () async {
        final scope = await _Scope.create(
          rows: {_x: _available, _y: _available},
          seedChats: true,
        );
        scope.listed({_x: false});
        await scope.settings();
        final before = await scope.counts();
        final operations = scope.remote.operations;
        expect(before.outbox, greaterThan(0));

        expect(await scope.remove(_y, entry: 'section'), _removed);
        await scope.settings();
        expect(scope.controller.notOnServerGatewayIds, isEmpty);
        expect(await scope.menu(), {_x});
        expect(await scope.counts(), before);
        expect(scope.remote.operations, operations);
        expect(scope.remote.revoked, isEmpty);
        expect(await scope.storedDigests(), [
          hermesRemovedAgentDigest(scope.namespace, _y),
        ]);
        expect(removalEvents('removed'), hasLength(1));
        expect(
          removalEvents('removed').single,
          allOf(contains('entry=section'), contains('markCount=1')),
        );
      },
    );

    test('from an Offline card: a later topology pass storing it available '
        'keeps it hidden; connected shows it (red test 2)', () async {
      final scope = await _Scope.create(rows: {_x: _available, _y: _available});
      scope.listed({_x: false, _y: false});
      await scope.settings();
      expect(scope.cards(), {_x: false, _y: false});

      expect(await scope.remove(_y, entry: 'card'), _removed);
      scope.container
          .read(hermesRelayObservationProvider.notifier)
          .markTopologyApplied({_x, _y});
      expect(await scope.menu(), {_x});
      await scope.settings();
      expect(scope.cards().keys, [_x]);

      scope.discovered({_x: false, _y: true});
      expect(await scope.menu(), {_x, _y});
      await scope.settings();
      expect(scope.cards().keys, unorderedEquals([_x, _y]));
    });

    test('works offline, without relay access (T9)', () async {
      final scope = await _Scope.create(
        rows: {_x: _available, _y: _available},
        access: HermesManagementAccess.offline,
      );
      scope.listed({_x: false});
      await scope.settings();
      expect(await scope.remove(_y), _removed);
      expect(await scope.menu(), {_x});
    });

    test('a person who cancels writes nothing; confirming the same scope '
        'writes (positive control)', () async {
      final scope = await _Scope.create(rows: {_x: _available, _y: _available});
      scope.listed({_x: false});
      await scope.settings();
      expect(await scope.remove(_y, confirmed: false), _cancelled);
      expect(await scope.storedDigests(), isNull);
      expect(removalEvents('cancelled').single, contains('reason=person'));
      expect(await scope.remove(_y), _removed);
    });

    test('a sign-out or a partition switch during the dialog writes nothing; '
        'the undisturbed decision writes (red test 5, H5, H7)', () async {
      for (final disturb in <void Function(_Scope)>[
        (s) => s.identity(const LocalDataIdentity.guest()),
        (s) => s.container
            .read(localDataPartitionAccessProvider.notifier)
            .setAccess(LocalDataPartitionAccess.switching),
        (s) => s.identity(LocalDataIdentity.authenticated('account-two')),
      ]) {
        SharedPreferences.setMockInitialValues({});
        final scope = await _Scope.create(
          rows: {_x: _available, _y: _available},
        );
        scope.listed({_x: false});
        await scope.settings();
        final decision = scope.controller.captureDeviceRemovalScope(
          _y,
          entry: 'section',
        )!;
        disturb(scope);
        expect(
          await scope.controller.removeFromDevice(decision, confirmed: true),
          _cancelled,
        );
        final stored = await SharedPreferences.getInstance();
        expect(
          stored.getKeys().where((key) => key.contains('removed_gateways')),
          isEmpty,
        );
      }
      expect(removalEvents('cancelled'), hasLength(3));
      for (final line in removalEvents('cancelled')) {
        expect(line, contains('reason=scope_changed'));
      }

      SharedPreferences.setMockInitialValues({});
      final control = await _Scope.create(
        rows: {_x: _available, _y: _available},
      );
      control.listed({_x: false});
      await control.settings();
      expect(await control.remove(_y), _removed);
    });

    test('the agent connecting during the dialog keeps it; one that stays '
        'away is removed (T9, R5)', () async {
      final scope = await _Scope.create(rows: {_x: _available, _y: _available});
      scope.listed({_x: false, _y: false});
      await scope.settings();
      final decision = scope.controller.captureDeviceRemovalScope(
        _y,
        entry: 'card',
      )!;
      scope.discovered({_x: false, _y: true});
      expect(
        await scope.controller.removeFromDevice(decision, confirmed: true),
        _cancelled,
      );
      expect(await scope.storedDigests(), isNull);
      expect(
        removalEvents('cancelled').single,
        contains('reason=not_removable'),
      );
      expect(await scope.remove(_x), _removed);
    });

    test('a connect that lands while the write waits in the queue wins: the '
        'mark is not written (T14)', () async {
      final prefs = _Prefs()..holdWrites = Completer<void>();
      final scope = await _Scope.create(
        rows: {_x: _available, _y: _available},
        prefs: prefs,
      );
      scope.listed({_x: false, _y: false});
      await scope.settings();
      // The first write holds the queue; the second decision waits behind it.
      final first = scope.remove(_x);
      await pumpEventQueue();
      final second = scope.remove(_y);
      await pumpEventQueue();
      scope.discovered({_x: false, _y: true});
      prefs.holdWrites!.complete();
      expect(await first, _removed);
      expect(await second, _cancelled);
      expect(prefs.stored(), [hermesRemovedAgentDigest(scope.namespace, _x)]);
    });

    test('a failed write leaves the agent listed and logs one failure with '
        'its code (T9, T10)', () async {
      final prefs = _Prefs()..refuseWrites = true;
      final scope = await _Scope.create(
        rows: {_x: _available, _y: _available},
        prefs: prefs,
      );
      scope.listed({_x: false});
      await scope.settings();
      expect(
        await scope.remove(_y, entry: 'section'),
        HermesDeviceRemovalOutcome.failed,
      );
      await scope.settings();
      expect(scope.controller.notOnServerGatewayIds, [_y]);
      final failure = logs.singleWhere(
        (line) => line.contains('event=ui.hermes_device_removal.failed'),
      );
      expect(
        failure,
        allOf(
          contains('reason=write_failed'),
          contains('errorCode=hermes_device_removal_failed'),
        ),
      );
      prefs.refuseWrites = false;
      expect(await scope.remove(_y), _removed);
    });

    test('a write publishes the in-memory set: Settings never blanks and the '
        'marks never reload (T5)', () async {
      final scope = await _Scope.create(rows: {_x: _available, _y: _available});
      scope.listed({_x: false, _y: false});
      await scope.settings();
      final states = <List<String>>[];
      final marks = <AsyncValue<HermesRemovedAgentMarks>>[];
      final a = scope.container.listen(
        hermesManagementControllerProvider,
        (_, next) => states.add([for (final g in next.gateways) g.gatewayId]),
      );
      final b = scope.container.listen(
        hermesRemovedAgentsProvider,
        (_, next) => marks.add(next),
      );
      addTearDown(a.close);
      addTearDown(b.close);

      expect(await scope.remove(_y, entry: 'card'), _removed);
      await scope.settings();
      expect(states, isNotEmpty);
      for (final state in states) {
        expect(state, contains(_x), reason: '$states');
      }
      expect(states.last, [_x]);
      expect(marks.map((value) => value.isLoading), everyElement(isFalse));
      expect(marks.last.requireValue.contains(_y), isTrue);
    });

    test('removing the last visible agent turns free-tier mode back on, as '
        'hiding it would (T8, kept)', () async {
      final scope = await _Scope.create(rows: {_y: _available});
      final added = scope.container.listen(
        freeTierAgentAddedProvider,
        (_, _) {},
      );
      addTearDown(added.close);
      scope.listed({_y: false});
      await scope.settings();
      expect(await scope.menu(), {_y});
      expect(
        await scope.container.read(freeTierAgentAddedProvider.future),
        true,
      );

      expect(await scope.remove(_y, entry: 'card'), _removed);
      expect(await scope.menu(), isEmpty);
      expect(
        await scope.container.read(freeTierAgentAddedProvider.future),
        false,
      );
    });
  });

  group('who may be offered Remove', () {
    test('never an encrypted, replaced or connected agent, nor Guest; an '
        'Offline or Unknown Simple agent may (red test 6, T3)', () async {
      final scope = await _Scope.create(
        rows: {_x: _available, _y: _available, _e2e: _available},
        encrypted: {_e2e},
        migrations: {_replaced: 'binding-replacement'},
        extraCached: {_replaced},
      );
      await scope.settings();
      // Unknown before any list: offered.
      expect(scope.controller.canRemoveFromDevice(_y), isTrue);
      scope.listed({_x: true, _y: false, _e2e: false, _replaced: false});
      await scope.settings();
      expect(scope.controller.canRemoveFromDevice(_y), isTrue);
      expect(scope.controller.canRemoveFromDevice(_x), isFalse);
      expect(scope.controller.canRemoveFromDevice(_e2e), isFalse);
      expect(scope.controller.canRemoveFromDevice(_replaced), isFalse);
      expect(
        scope.controller.captureDeviceRemovalScope(_e2e, entry: 'card'),
        isNull,
      );

      scope.identity(const LocalDataIdentity.guest());
      await scope.settings();
      expect(scope.controller.canRemoveFromDevice(_y), isFalse);
    });

    test('nothing while the E2E state is loading, the plain agent included; '
        'once it is known the plain agent is offered (T3)', () async {
      final hold = Completer<void>();
      final scope = await _Scope.create(
        rows: {_x: _available, _e2e: _available},
        routesHold: hold,
        encrypted: {_e2e},
      );
      await scope.settings();
      expect(scope.cards().keys, unorderedEquals([_x, _e2e]));
      expect(scope.controller.canRemoveFromDevice(_e2e), isFalse);
      expect(scope.controller.canRemoveFromDevice(_x), isFalse);
      hold.complete();
      await scope.settings();
      expect(scope.controller.canRemoveFromDevice(_x), isTrue);
      expect(scope.controller.canRemoveFromDevice(_e2e), isFalse);
    });

    test('a mark is ignored once the id is governed (T4)', () async {
      SharedPreferences.setMockInitialValues({
        localDataPreferenceKey(
          LocalDataIdentity.authenticated(_owner),
          HermesRemovedAgentsStore.storageKey,
        ): [
          hermesRemovedAgentDigest(
            LocalDataIdentity.authenticated(_owner).namespace!,
            _replaced,
          ),
        ],
      });
      final scope = await _Scope.create(
        rows: {_x: _available},
        migrations: {_replaced: 'binding-replacement'},
        extraCached: {_replaced},
      );
      await scope.settings();
      expect(scope.cards().keys, unorderedEquals([_x, _replaced]));
      final agents = scope.container.read(hermesSettingsDeviceAgentsProvider);
      expect(agents.removed(_replaced), isFalse);
    });
  });

  group('the marks store', () {
    test('round-trips across a restart; two unusual ids give two different '
        'full digests (red test 9)', () async {
      final ns = LocalDataIdentity.authenticated(_owner).namespace!;
      final ids = ['a:b', 'a', 'a:b:', ' a', 'ä', '', 'x' * 300];
      final digests = {for (final id in ids) hermesRemovedAgentDigest(ns, id)};
      expect(digests, hasLength(ids.length));
      for (final digest in digests) {
        expect(digest, matches(RegExp(r'^[0-9a-f]{64}$')));
      }

      final first = await _Scope.create(rows: {_x: _available});
      final store = first.container.read(hermesRemovedAgentsStoreProvider);
      await store.mark('a:b', stillRemovable: () => true);
      final restarted = await _Scope.create(rows: {_x: _available});
      final marks = await restarted.container.read(
        hermesRemovedAgentsProvider.future,
      );
      expect(marks.contains('a:b'), isTrue);
      expect(marks.contains('a'), isFalse);
      expect(marks.contains('a:b:'), isFalse);
    });

    test(
      'two marks written at the same moment are both kept (red test 8)',
      () async {
        final scope = await _Scope.create(rows: {_x: _available});
        final store = scope.container.read(hermesRemovedAgentsStoreProvider);
        await Future.wait([
          store.mark(_x, stillRemovable: () => true),
          store.mark(_y, stillRemovable: () => true),
        ]);
        final marks = scope.container.read(hermesRemovedAgentsProvider).value!;
        expect(marks.contains(_x) && marks.contains(_y), isTrue);
        expect(await scope.storedDigests(), hasLength(2));
      },
    );

    test('belongs to one partition: B never sees A\'s marks; Guest reads none '
        'and refuses to write (red test 7, inv 4)', () async {
      final scope = await _Scope.create(rows: {_x: _available, _y: _available});
      scope.listed({_x: false});
      await scope.settings();
      expect(await scope.remove(_y), _removed);
      expect(await scope.menu(), {_x});

      scope.identity(LocalDataIdentity.authenticated('account-two'));
      final b = await scope.container.read(hermesRemovedAgentsProvider.future);
      expect(b.contains(_y), isFalse);
      expect(b.count, 0);

      scope.identity(const LocalDataIdentity.guest());
      final guest = scope.container.read(hermesRemovedAgentsStoreProvider);
      expect((await guest.load()).contains(_y), isFalse);
      await expectLater(
        guest.mark(_x, stillRemovable: () => true),
        throwsStateError,
      );
      final stored = await SharedPreferences.getInstance();
      expect(stored.getStringList(HermesRemovedAgentsStore.storageKey), isNull);

      scope.identity(LocalDataIdentity.authenticated(_owner));
      final a = await scope.container.read(hermesRemovedAgentsProvider.future);
      expect(a.contains(_y), isTrue);
    });

    test('a failed read resolves to no marks, logs marks_load_failed and '
        'hides nothing (R3, T9)', () async {
      final prefs = _Prefs()..readFailure = StateError('unreadable');
      final scope = await _Scope.create(
        rows: {_x: _available, _y: _available},
        prefs: prefs,
      );
      expect(await scope.menu(), {_x, _y});
      await scope.settings();
      expect(scope.cards().keys, unorderedEquals([_x, _y]));
      expect(
        logs.where(
          (line) =>
              line.contains('event=ui.hermes_device_removal.failed') &&
              line.contains('reason=marks_load_failed'),
        ),
        hasLength(1),
      );
    });

    test('a failed clear is logged and the mark stays (T9)', () async {
      final prefs = _Prefs();
      final scope = await _Scope.create(
        rows: {_x: _available, _y: _available},
        prefs: prefs,
      );
      final store = scope.container.read(hermesRemovedAgentsStoreProvider);
      await store.mark(_y, stillRemovable: () => true);
      prefs.refuseWrites = true;
      await store.clearReconnected([_y]);
      expect(prefs.stored(), hasLength(1));
      expect(
        logs.where((line) => line.contains('reason=clear_failed')),
        hasLength(1),
      );
      prefs.refuseWrites = false;
      await store.clearReconnected([_y]);
      expect(prefs.stored(), isNull);
      expect(removalEvents('shown'), hasLength(1));
    });
  });
}

final class _CountingRemote extends MigrationRemote {
  int operations = 0;

  @override
  HermesManagementRemoteOperation beginOperation() {
    operations++;
    return super.beginOperation();
  }
}

/// SharedPreferences whose reads and writes a test can fail or hold.
final class _Prefs implements SharedPreferences {
  final _values = <String, Object>{};
  Object? readFailure;
  bool refuseWrites = false;
  Completer<void>? holdWrites;

  static final _key = localDataPreferenceKey(
    LocalDataIdentity.authenticated(_owner),
    HermesRemovedAgentsStore.storageKey,
  );

  List<String>? stored() => getStringList(_key);

  @override
  Object? get(String key) => _values[key];

  @override
  String? getString(String key) => _values[key] as String?;

  @override
  bool? getBool(String key) => _values[key] as bool?;

  @override
  bool containsKey(String key) => _values.containsKey(key);

  @override
  List<String>? getStringList(String key) {
    if (readFailure case final failure?) throw failure;
    return (_values[key] as List<String>?)?.toList();
  }

  @override
  Future<bool> setStringList(String key, List<String> value) async {
    await holdWrites?.future;
    if (refuseWrites) return false;
    _values[key] = List.of(value);
    return true;
  }

  @override
  Future<bool> remove(String key) async {
    await holdWrites?.future;
    if (refuseWrites) return false;
    _values.remove(key);
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

typedef _Counts = ({
  int gateways,
  int conversations,
  int channelBindings,
  int messages,
  int outbox,
  int media,
});

final class _Scope {
  _Scope(this.container, this.db, this.remote);

  final ProviderContainer container;
  final AppDatabase db;
  final _CountingRemote remote;

  String get namespace => container.read(localDataIdentityProvider).namespace!;

  HermesManagementController get controller =>
      container.read(hermesManagementControllerProvider.notifier);

  static Future<_Scope> create({
    required Map<String, HermesGatewayAvailability> rows,
    Set<String> encrypted = const {},
    Map<String, String>? migrations,
    Set<String> extraCached = const {},
    Completer<void>? routesHold,
    Object? routesFailure,
    bool seedChats = false,
    HermesManagementAccess access = HermesManagementAccess.ready,
    _Prefs? prefs,
  }) async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    for (final id in {...rows.keys, ...extraCached}) {
      await db
          .into(db.hermesGatewayAccounts)
          .insert(
            HermesGatewayAccountsCompanion.insert(
              gatewayId: id,
              localDeviceId: 'device',
              availability: Value(rows[id] ?? _available),
            ),
          );
    }
    if (seedChats) {
      final repo = DriftHermesMessengerRepository(db);
      for (final id in rows.keys) {
        final binding = await repo.bindChannel(
          gatewayId: id,
          localDeviceId: 'device',
          channelId: 'channel-$id',
          displayName: 'Notes $id',
        );
        await repo.queueText(
          conversationId: binding.conversationId,
          text: 'queued for $id',
        );
      }
    }
    final remote = _CountingRemote();
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        hermesManagementRemoteRepositoryProvider.overrideWithValue(remote),
        databaseProvider.overrideWithValue(db),
        modelsProvider.overrideWithValue([]),
        cachedAgentProfilesProvider.overrideWithValue({
          for (final id in encrypted) id: AgentProfile.hermesDefaults,
        }),
        e2eUsableGatewayIdsProvider.overrideWithValue(encrypted),
        hermesE2eGatewaysProvider.overrideWith((_) async {
          await routesHold?.future;
          if (routesFailure case final failure?) throw failure;
          return {for (final id in encrypted) id: const <String, Object?>{}};
        }),
        if (migrations != null)
          hermesMigrationsProvider.overrideWith((_) async => migrations),
        hermesConversationThreadsNegotiatedProvider.overrideWithValue(true),
        hermesManagementAccessProvider.overrideWithValue(access),
        if (prefs != null)
          localDataSharedPreferencesProvider(
            LocalDataIdentity.authenticated(_owner),
          ).overrideWithValue(Future.value(prefs)),
      ],
    );
    addTearDown(container.dispose);
    container
        .read(localDataIdentityProvider.notifier)
        .setForTesting(LocalDataIdentity.authenticated(_owner));
    final keep = container.listen(chatEngineCatalogProvider, (_, _) {});
    addTearDown(keep.close);
    final settings = container.listen(
      hermesManagementControllerProvider,
      (_, _) {},
    );
    addTearDown(settings.close);
    return _Scope(container, db, remote);
  }

  void identity(LocalDataIdentity identity) => container
      .read(localDataIdentityProvider.notifier)
      .setForTesting(identity);

  /// An applied Settings list naming [connected]'s keys, with their flags.
  void listed(Map<String, bool> connected) {
    container
        .read(hermesRelayObservationProvider.notifier)
        .markManagementListed(connected.keys.toSet());
    discovered(connected);
  }

  void discovered(Map<String, bool> connected) =>
      container.read(hermesDiscoveredGatewaysProvider.notifier).state = [
        for (final MapEntry(key: id, value: on) in connected.entries)
          HermesRelayManagementGateway(
            gatewayId: id,
            connected: on,
            createdAt: DateTime.utc(2026, 11, 18),
          ),
      ];

  Future<HermesDeviceRemovalOutcome> remove(
    String id, {
    String entry = 'section',
    bool confirmed = true,
  }) async {
    await pumpEventQueue();
    final decision = controller.captureDeviceRemovalScope(id, entry: entry);
    expect(decision, isNotNull, reason: 'Remove is offered for $id');
    final outcome = await controller.removeFromDevice(
      decision!,
      confirmed: confirmed,
    );
    await pumpEventQueue();
    return outcome;
  }

  /// Hermes ids of the side menu.
  Future<Set<String>> menu() async {
    await pumpEventQueue();
    final rows = await container.read(
      availableConversationEnginesProvider.future,
    );
    return {
      for (final row in rows)
        if (row.engine case HermesEngine(:final gatewayId)) gatewayId,
    };
  }

  Future<void> settings() => pumpEventQueue();

  /// Settings cards by id, with their `connected` status.
  Map<String, bool?> cards() => {
    for (final g in container.read(hermesManagementControllerProvider).gateways)
      g.gatewayId: g.connected,
  };

  Future<List<String>?> storedDigests() async =>
      (await SharedPreferences.getInstance()).getStringList(
        localDataPreferenceKey(
          container.read(localDataIdentityProvider),
          HermesRemovedAgentsStore.storageKey,
        ),
      );

  Future<_Counts> counts() async {
    Future<int> count(TableInfo<Table, Object?> table) async =>
        (await db.select(table).get()).length;
    return (
      gateways: await count(db.hermesGatewayAccounts),
      conversations: await count(db.conversations),
      channelBindings: await count(db.hermesChannelBindings),
      messages: await count(db.messages),
      outbox: await count(db.hermesOutboxItems),
      media: await count(db.hermesMessageMedia),
    );
  }
}
