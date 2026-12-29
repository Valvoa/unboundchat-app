// SPDX-License-Identifier: MIT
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
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/features/chat/domain/engine_ref.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/e2e/data/agent_profile_provider.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/features/e2e/data/e2e_runtime_provider.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_device_agents.dart';
import 'package:unboundchat/features/hermes/hermes_management_controller.dart';
import 'package:unboundchat/features/hermes/hermes_management_models.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/hermes/hermes_relay_client.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';

import '../../../widget/e2e/migration_removal_test_support.dart';

// The shared Settings double lists both Simple agents, disconnected.
const _x = migrationSource;
const _y = otherSimple;
const _e2e = 'gateway-e2e';
const _available = HermesGatewayAvailability.available;
const _unlisted = (management: null, topology: null);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  test(
    'a Settings list keeps a named, disconnected agent "Offline" and hides '
    'a not-named one in the menu and in Settings alike (rows 2 and 3)',
    () async {
      final scope = await _Scope.create(
        rows: {_x: HermesGatewayAvailability.available, _y: _available},
        discovered: {_x: false},
        named: (management: {_x}, topology: null),
      );
      final before = await scope.counts();

      expect(await scope.menu(), {
        _x: ConversationListAvailability.unavailable,
      });
      final settings = await scope.refreshedSettings(named: {_x: false});
      expect(settings.map((g) => (g.gatewayId, g.connected)), [(_x, false)]);
      expect(await scope.counts(), before);
    },
  );

  test(
    'before any applied list a saved Simple agent is "Unknown" and can '
    'start a chat from its stored row, in the menu and Settings (row 1)',
    () async {
      final scope = await _Scope.create(
        rows: {_x: HermesGatewayAvailability.available},
      );

      expect(await scope.menu(), {_x: ConversationListAvailability.unknown});
      final catalog = await scope.container.read(
        chatEngineCatalogProvider.future,
      );
      expect(catalog.agents.single.canCreateDraft, isTrue);
      final settings = await scope.coldSettings();
      expect(settings.map((g) => (g.gatewayId, g.connected)), [(_x, null)]);
    },
  );

  test('an encrypted agent missing from an applied relay list stays visible '
      'and startable as on master', () async {
    final scope = await _Scope.create(
      rows: {_e2e: HermesGatewayAvailability.available},
      encrypted: {_e2e},
      named: (management: const {}, topology: const {}),
    );

    expect(await scope.menu(), {_e2e: ConversationListAvailability.available});
    final rows = await scope.container.read(
      availableConversationEnginesProvider.future,
    );
    expect(rows.single.available, isTrue);
  });

  test('a partition switch after an applied list starts the next partition '
      'at "Unknown", not at the old list', () async {
    final scope = await _Scope.create(
      rows: {_x: HermesGatewayAvailability.available},
      named: (management: null, topology: {_x}),
    );
    expect(await scope.menu(), {_x: ConversationListAvailability.available});

    scope.container
        .read(localDataIdentityProvider.notifier)
        .setForTesting(LocalDataIdentity.authenticated('other-account'));
    expect(scope.container.read(hermesDeviceAgentsProvider).applied, isFalse);
    expect(scope.container.read(hermesRelayObservationProvider), _unlisted);
    expect(await scope.menu(), {_x: ConversationListAvailability.unknown});
  });

  test('the model picker and the agent-chats filter list exactly the agents '
      'the menu lists', () async {
    final scope = await _Scope.create(
      rows: {
        _x: HermesGatewayAvailability.available,
        _y: HermesGatewayAvailability.unavailable,
      },
      named: (management: null, topology: {_x}),
    );

    expect(await scope.menu(), {_x: ConversationListAvailability.available});
    final catalog = await scope.container.read(
      chatEngineCatalogProvider.future,
    );
    expect(catalog.agents.map((agent) => agent.engine.gatewayId), [_x]);
    expect(catalog.agents.single.canCreateDraft, isTrue);
  });

  test('a session-named agent missing from an older Settings list is still a '
      'Settings card, so Settings and the menu agree', () async {
    final scope = await _Scope.create(
      rows: {_x: HermesGatewayAvailability.available, _y: _available},
      discovered: {_x: false},
      named: (management: {_x}, topology: {_x, _y}),
    );

    expect(await scope.menu(), {
      _x: ConversationListAvailability.unavailable,
      _y: ConversationListAvailability.available,
    });
    final settings = await scope.refreshedSettings(named: {_x: false});
    expect(settings.map((g) => (g.gatewayId, g.connected)), [
      (_x, false),
      (_y, true),
    ]);
  });

  test('hiding a ghost changes no row: gateway, channel binding, conversation, '
      'message, outbox and media rows are all intact', () async {
    final scope = await _Scope.create(
      rows: {_x: HermesGatewayAvailability.available, _y: _available},
      seedChats: true,
    );
    final before = await scope.counts();
    expect(before.outbox, greaterThan(0));
    expect(before.channelBindings, 2);

    final observed = scope.container.read(
      hermesRelayObservationProvider.notifier,
    );
    observed.markManagementListed({_x});
    scope.container.read(hermesDiscoveredGatewaysProvider.notifier).state = [
      _gateway(_x, connected: true),
    ];
    expect(await scope.menu(), {_x: ConversationListAvailability.available});
    final settings = await scope.coldSettings();
    expect(settings.map((g) => g.gatewayId), [_x]);
    expect(await scope.counts(), before);

    // A later applied list that names the ghost again brings it straight back.
    observed.markManagementListed({_x, _y});
    scope.container.read(hermesDiscoveredGatewaysProvider.notifier).state = [
      _gateway(_x, connected: true),
      _gateway(_y, connected: false),
    ];
    expect(await scope.menu(), {
      _x: ConversationListAvailability.available,
      _y: ConversationListAvailability.unavailable,
    });
  });

  group('shared rule', () {
    HermesDeviceAgents agents({
      Map<String, bool> discovered = const {},
      Set<String> absent = const {},
      Set<String>? management,
      Set<String>? topology,
      Set<String>? governed = const {},
    }) => HermesDeviceAgents(
      discovered: [
        for (final entry in discovered.entries)
          _gateway(entry.key, connected: entry.value),
      ],
      absent: absent,
      named: (management: management, topology: topology),
      governed: governed,
    );

    test('named agents follow the relay connection flag', () {
      final rule = agents(discovered: {_x: true, _y: false}, management: {});
      expect(rule.legacyState(_x, null), HermesDeviceAgentState.online);
      expect(
        rule.legacyState(_y, HermesGatewayAvailability.available),
        HermesDeviceAgentState.offline,
      );
    });

    test('before an applied list every saved row is unknown, whatever is '
        'stored', () {
      final rule = agents();
      expect(rule.applied, isFalse);
      for (final stored in HermesGatewayAvailability.values) {
        expect(rule.legacyState(_x, stored), HermesDeviceAgentState.unknown);
      }
    });

    test('a session-named agent is Online only when its applied pass stored '
        'it available; never hidden (H3)', () {
      final rule = agents(topology: {_x});
      expect(
        rule.legacyState(_x, HermesGatewayAvailability.available),
        HermesDeviceAgentState.online,
      );
      for (final stored in [
        HermesGatewayAvailability.unavailable,
        HermesGatewayAvailability.unknown,
      ]) {
        expect(rule.legacyState(_x, stored), HermesDeviceAgentState.offline);
      }
    });

    test('a Settings list that could not read an agent keeps it Offline, '
        'even over an older stored "available" (H3)', () {
      final rule = agents(management: {_x});
      expect(
        rule.legacyState(_x, HermesGatewayAvailability.available),
        HermesDeviceAgentState.offline,
      );
    });

    test('named is the union of every source\'s latest list; hidden needs an '
        'applied list that names nobody of that id (H4)', () {
      final rule = agents(management: {_x}, topology: {_y});
      expect(rule.legacyState(_x, null), isNot(HermesDeviceAgentState.hidden));
      expect(rule.legacyState(_y, null), isNot(HermesDeviceAgentState.hidden));
      expect(rule.legacyState(_e2e, null), HermesDeviceAgentState.hidden);
    });

    test('nothing is hidden while the E2E state is unknown, and an id the '
        'E2E store governs is never ruled (H1)', () {
      final loading = agents(topology: const {}, governed: null);
      expect(loading.legacyState(_x, null), HermesDeviceAgentState.unknown);
      final settled = agents(topology: const {}, governed: {_e2e});
      expect(settled.rules(_e2e), isFalse);
      expect(settled.rules(_x), isTrue);
      expect(settled.legacyState(_x, null), HermesDeviceAgentState.hidden);
    });

    test('a confirmed removal hides the agent even if a list named it', () {
      final rule = agents(discovered: {_x: true}, absent: {_x}, management: {});
      expect(rule.legacyState(_x, null), HermesDeviceAgentState.hidden);
    });
  });
}

HermesRelayManagementGateway _gateway(String id, {required bool connected}) =>
    HermesRelayManagementGateway(
      gatewayId: id,
      connected: connected,
      createdAt: DateTime.utc(2026, 11, 18),
    );

typedef _Counts = ({
  int gateways,
  int conversations,
  int channelBindings,
  int messages,
  int messageBindings,
  int outbox,
  int media,
});

final class _Scope {
  _Scope(this.container, this.db, this.remote);

  final ProviderContainer container;
  final AppDatabase db;
  final MigrationRemote remote;

  static Future<_Scope> create({
    required Map<String, HermesGatewayAvailability> rows,
    Map<String, bool> discovered = const {},
    Set<String> encrypted = const {},
    HermesRelayNamedAgents? named,
    bool seedChats = false,
  }) async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    for (final MapEntry(key: id, value: availability) in rows.entries) {
      await db
          .into(db.hermesGatewayAccounts)
          .insert(
            HermesGatewayAccountsCompanion.insert(
              gatewayId: id,
              localDeviceId: 'device',
              availability: Value(availability),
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
    final remote = MigrationRemote();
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
        hermesE2eGatewaysProvider.overrideWith(
          (_) async => {
            for (final id in encrypted) id: const <String, Object?>{},
          },
        ),
        hermesConversationThreadsNegotiatedProvider.overrideWithValue(true),
        hermesDiscoveredGatewaysProvider.overrideWith(
          (_) => [
            for (final entry in discovered.entries)
              _gateway(entry.key, connected: entry.value),
          ],
        ),
        hermesManagementAccessProvider.overrideWithValue(
          HermesManagementAccess.ready,
        ),
      ],
    );
    addTearDown(container.dispose);
    container
        .read(localDataIdentityProvider.notifier)
        .setForTesting(LocalDataIdentity.authenticated('account-one'));
    final observed = container.read(hermesRelayObservationProvider.notifier);
    if (named?.management case final ids?) observed.markManagementListed(ids);
    if (named?.topology case final ids?) observed.markTopologyApplied(ids);
    final keep = container.listen(chatEngineCatalogProvider, (_, _) {});
    addTearDown(keep.close);
    return _Scope(container, db, remote);
  }

  /// Hermes rows of the side menu, by gateway id.
  Future<Map<String, ConversationListAvailability>> menu() async {
    await pumpEventQueue();
    final rows = await container.read(
      availableConversationEnginesProvider.future,
    );
    return {
      for (final row in rows)
        if (row.engine case HermesEngine(:final gatewayId))
          gatewayId: row.availability,
    };
  }

  /// Settings → Agents before any refresh.
  Future<List<HermesManagementGatewayRow>> coldSettings() async {
    final keep = container.listen(
      hermesManagementControllerProvider,
      (_, _) {},
      fireImmediately: true,
    );
    addTearDown(keep.close);
    await pumpEventQueue();
    return container.read(hermesManagementControllerProvider).gateways;
  }

  /// Settings → Agents after a refresh whose relay list names [named].
  Future<List<HermesManagementGatewayRow>> refreshedSettings({
    required Map<String, bool> named,
  }) async {
    // The shared double names both agents, always disconnected.
    expect(named.values, everyElement(isFalse));
    remote.revoked.addAll({_x, _y}.difference(named.keys.toSet()));
    await coldSettings();
    await container.read(hermesManagementControllerProvider.notifier).refresh();
    return container.read(hermesManagementControllerProvider).gateways;
  }

  Future<_Counts> counts() async {
    Future<int> count(TableInfo<Table, Object?> table) async =>
        (await db.select(table).get()).length;
    return (
      gateways: await count(db.hermesGatewayAccounts),
      conversations: await count(db.conversations),
      channelBindings: await count(db.hermesChannelBindings),
      messages: await count(db.messages),
      messageBindings: await count(db.hermesMessageBindings),
      outbox: await count(db.hermesOutboxItems),
      media: await count(db.hermesMessageMedia),
    );
  }
}
