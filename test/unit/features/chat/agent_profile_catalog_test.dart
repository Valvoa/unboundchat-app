// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/chat/data/providers/conversation_list_provider.dart';
import 'package:unboundchat/features/chat/domain/engine_ref.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_port_bindings.dart';
import 'package:unboundchat/features/e2e/data/agent_profile_provider.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/features/e2e/data/e2e_runtime_provider.dart';
import 'package:unboundchat/features/hermes/agent_display_name_provider.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/verified_engine_snapshot.dart';
import 'package:unboundchat/features/models/data/providers/model_settings_provider.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/test_models.dart';

const _binding = 'gw-profile-catalog';
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'catalog rebuild mid-load pairs every attempt with one terminal',
    () async {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final pending = Completer<Map<String, dynamic>>();
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final container = _lifecycleCatalogContainer(db, pending.future);
      addTearDown(container.dispose);
      final sub = container.listen(
        availableConversationEnginesProvider,
        (_, _) {},
      );
      addTearDown(sub.close);
      await pumpEventQueue();
      container.invalidate(availableConversationEnginesProvider);
      await container.pump();
      await pumpEventQueue();
      expect(
        logs.where(
          (line) => line.contains('event=model.engine_catalog_load.cancelled'),
        ),
        hasLength(1),
      );
      pending.complete({});
      await container.read(availableConversationEnginesProvider.future);
      await db
          .into(db.hermesGatewayAccounts)
          .insert(
            HermesGatewayAccountsCompanion.insert(
              gatewayId: 'legacy',
              localDeviceId: 'device',
            ),
          );
      await pumpEventQueue();
      expect(
        container.read(availableConversationEnginesProvider).requireValue,
        hasLength(1),
      );
      final events = logs
          .where((line) => line.contains('event=model.engine_catalog_load.'))
          .toList();
      final starts = events.where((line) => line.contains('.started')).toList();
      expect(starts, hasLength(3));
      String attempt(String line) {
        final match = RegExp(r'attemptId=([^ ]+)').firstMatch(line);
        expect(match, isNotNull, reason: line);
        return match!.group(1)!;
      }

      final ids = starts.map(attempt).toSet();
      expect(ids, hasLength(3));
      final generations = starts
          .map(
            (line) =>
                RegExp(r'generationId=([^ ]+)').firstMatch(line)!.group(1),
          )
          .toSet();
      expect(generations, hasLength(2));
      for (final id in ids) {
        final start = starts.singleWhere((line) => attempt(line) == id);
        final terminals = events
            .where((line) => !line.contains('.started') && attempt(line) == id)
            .toList();
        expect(terminals, hasLength(1));
        final generation = RegExp(
          r'generationId=([^ ]+)',
        ).firstMatch(start)!.group(1);
        expect(terminals.single, contains('generationId=$generation'));
      }
      expect(
        events.every(
          (line) => line.contains('source=available_conversation_engines'),
        ),
        isTrue,
      );
      expect(
        events.where(
          (line) =>
              line.contains('.cancelled') && line.contains('reason=superseded'),
        ),
        hasLength(1),
      );
      expect(events.where((line) => line.contains('.ok')), hasLength(2));
    },
  );
  for (final outcome in ['failed', 'not_ready', 'timeout']) {
    final notReady = outcome == 'not_ready';
    final timedOut = outcome == 'timeout';
    test('catalog read failure has one terminal outcome=$outcome', () async {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final pending = Completer<Map<String, dynamic>>();
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final container = _lifecycleCatalogContainer(db, pending.future);
      addTearDown(container.dispose);
      final sub = container.listen(
        availableConversationEnginesProvider,
        (_, _) {},
      );
      addTearDown(sub.close);
      await pumpEventQueue();
      final failure = notReady
          ? const HermesRuntimeNotReadyException(FormatException('forbidden'))
          : timedOut
          ? TimeoutException('private-catalog-canary')
          : StateError('private-catalog-canary');
      final failed = expectLater(
        container.read(availableConversationEnginesProvider.future),
        throwsA(same(failure)),
      );
      pending.completeError(failure);
      await failed;
      await pumpEventQueue();
      final events = logs
          .where((line) => line.contains('event=model.engine_catalog_load.'))
          .toList();
      expect(events, hasLength(2));
      final start = events.singleWhere((line) => line.contains('.started'));
      final terminal = events.singleWhere((line) => !line.contains('.started'));
      final id = RegExp(r'attemptId=([^ ]+)').firstMatch(start);
      expect(id, isNotNull);
      expect(terminal, contains('attemptId=${id!.group(1)}'));
      expect(
        terminal,
        contains(notReady || timedOut ? '.degraded' : '.failed'),
      );
      expect(terminal, contains('errorCode='));
      expect(terminal, contains('errorRuntimeType='));
      expect(logs.join(), isNot(contains('private-catalog-canary')));
    });
  }
  for (final retired in [false, true]) {
    test('catalog legacy eligibility settles once retired=$retired', () async {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({
        'unboundchat.guest.e2e_v1.legacy.state': retired
            ? '{"retired":true}'
            : 'private-eligibility-canary',
      });
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      await db
          .into(db.hermesGatewayAccounts)
          .insert(
            HermesGatewayAccountsCompanion.insert(
              gatewayId: 'legacy',
              localDeviceId: 'device',
            ),
          );
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final container = _lifecycleCatalogContainer(db, Future.value({}));
      addTearDown(container.dispose);
      final sub = container.listen(
        availableConversationEnginesProvider,
        (_, _) {},
      );
      addTearDown(sub.close);
      final result = container.read(
        availableConversationEnginesProvider.future,
      );
      if (retired) {
        expect(await result, isEmpty);
      } else {
        await expectLater(result, throwsFormatException);
      }
      await pumpEventQueue();
      final events = logs
          .where((line) => line.contains('event=model.engine_catalog_load.'))
          .toList();
      expect(events, hasLength(2));
      final start = events.singleWhere((line) => line.contains('.started'));
      final terminal = events.singleWhere((line) => !line.contains('.started'));
      final id = RegExp(r'attemptId=([^ ]+)').firstMatch(start)!.group(1);
      expect(terminal, contains('attemptId=$id'));
      expect(terminal, contains(retired ? '.degraded' : '.failed'));
      expect(terminal, contains('errorCode=agent_selection_unavailable'));
      expect(
        terminal,
        contains(
          'errorRuntimeType=${retired ? 'ApplicationError' : 'FormatException'}',
        ),
      );
      expect(logs.join(), isNot(contains('private-eligibility-canary')));
    });
  }
  test('catalog disposal settles before a late registry error', () async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final pending = Completer<Map<String, dynamic>>();
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final container = _lifecycleCatalogContainer(db, pending.future);
    container.listen(availableConversationEnginesProvider, (_, _) {});
    await pumpEventQueue();
    container.dispose();
    expect(
      logs.where(
        (line) => line.contains('event=model.engine_catalog_load.cancelled'),
      ),
      hasLength(1),
    );
    pending.completeError(StateError('private-retired-catalog-canary'));
    await pumpEventQueue();
    final events = logs
        .where((line) => line.contains('event=model.engine_catalog_load.'))
        .toList();
    expect(events, hasLength(2));
    expect(logs.join(), contains('stage=engine_catalog_superseded'));
    expect(logs.join(), contains('errorCode=agent_selection_unavailable'));
    expect(logs.join(), isNot(contains('private-retired-catalog-canary')));
  });
  for (final registered in [false, true]) {
    test(
      'delayed ${registered ? "saved" : "absent"} registry resolves without losing valid engines',
      () async {
        SharedPreferences.setMockInitialValues({});
        FlutterSecureStorage.setMockInitialValues({
          if (registered)
            'unboundchat.guest.e2e_gateways_v1': jsonEncode({
              _binding: {
                'mode': 'e2e_v1',
                'url': 'wss://mailbox.example/e2e/v1',
                'routing': 'hosted',
              },
            }),
        });
        final storage = _DelayedRegistryStorage();
        addTearDown(() {
          if (!storage.ready.isCompleted) storage.ready.complete();
        });
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        await db
            .into(db.hermesGatewayAccounts)
            .insert(
              HermesGatewayAccountsCompanion.insert(
                gatewayId: _binding,
                localDeviceId: 'device',
              ),
            );
        final container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(db),
            hermesE2eGatewayStoreProvider.overrideWithValue(
              HermesE2eGatewayStore(
                identity: const LocalDataIdentity.guest(),
                requireCurrent: () {},
                storage: storage,
              ),
            ),
            cachedAgentProfilesProvider.overrideWithValue(const {}),
            modelsProvider.overrideWithValue([testModelGpt4o]),
            hermesDiscoveredGatewaysProvider.overrideWith((ref) => []),
          ],
        );
        addTearDown(container.dispose);
        final subscription = container.listen(
          availableConversationEnginesProvider,
          (_, _) {},
        );
        addTearDown(subscription.close);
        final catalog = container.read(
          availableConversationEnginesProvider.future,
        );
        await pumpEventQueue();
        // Loading is unknown: do not publish an empty agent group before pins.
        expect(
          container.read(availableConversationEnginesProvider).isLoading,
          isTrue,
        );
        expect(
          container.read(availableConversationEnginesProvider).hasError,
          isFalse,
        );
        storage.ready.complete();
        final rows = await catalog;
        expect(rows.where((row) => row.engine is ByokEngine), hasLength(1));
        final agents = rows.where((row) => row.engine is HermesEngine);
        // A saved Simple agent has no encrypted registry entry. Both modes
        // retain their offline row after the authority read completes.
        expect(agents, registered ? isEmpty : hasLength(1));
        expect(container.read(pendingAgentEngineProfilesProvider), registered);
        if (!registered) {
          expect((agents.single.engine as HermesEngine).gatewayId, _binding);
          expect(agents.single.label, 'Hermes');
          expect(agents.single.available, isFalse);
        }
      },
    );
  }
  test(
    'identity loading preserves profile errors and logs its reason',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final container = ProviderContainer(
        overrides: [
          hermesE2eGatewaysProvider.overrideWith((ref) async => {}),
          agentProfilesProvider.overrideWith(
            (ref) => Stream.error(StateError('private-profile-read-sentinel')),
          ),
        ],
      );
      addTearDown(container.dispose);
      final subscription = container.listen(
        pendingAgentEngineProfilesProvider,
        (_, _) {},
      );
      addTearDown(subscription.close);
      await pumpEventQueue();
      expect(container.read(pendingAgentEngineProfilesProvider), isFalse);
      expect(container.read(agentProfilesProvider).hasError, isTrue);
      expect(logs.join(), contains('reason=profile_read_failed'));
      expect(logs.join(), isNot(contains('private-profile-read-sentinel')));
    },
  );

  test('empty catalog labels fall back to the declared engine kind', () async {
    final container = ProviderContainer(
      overrides: [
        availableConversationEnginesProvider.overrideWith(
          (ref) => Stream.value([
            const AvailableConversationEngine(
              engine: HermesEngine(
                gatewayId: _binding,
                kind: AgentEngineKind.openclaw,
              ),
              label: '',
              available: true,
            ),
          ]),
        ),
        cachedAgentProfilesProvider.overrideWithValue({}),
        hermesConversationThreadsNegotiatedProvider.overrideWithValue(true),
        e2eUsableGatewayIdsProvider.overrideWithValue({_binding}),
      ],
    );
    addTearDown(container.dispose);
    final subscription = container.listen(
      boundChatEngineCatalogProvider,
      (_, _) {},
    );
    addTearDown(subscription.close);
    await container.read(availableConversationEnginesProvider.future);
    expect(
      container
          .read(boundChatEngineCatalogProvider)
          .requireValue
          .agents
          .single
          .label,
      'OpenClaw',
    );
  });

  test(
    'OpenClaw catalog kind/label, local rename survives profile updates and restart',
    () async {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({
        'unboundchat.guest.e2e_gateways_v1': jsonEncode({
          _binding: {
            'mode': 'e2e_v1',
            'url': 'wss://mailbox.example/e2e/v1',
            'routing': 'hosted',
          },
        }),
      });
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      await db
          .into(db.hermesGatewayAccounts)
          .insert(
            HermesGatewayAccountsCompanion.insert(
              gatewayId: _binding,
              localDeviceId: 'device',
            ),
          );
      final repository = DriftHermesMessengerRepository(db);
      addTearDown(repository.settleIconAssignments);
      final chat = await repository.bindChannel(
        gatewayId: _binding,
        localDeviceId: 'device',
        channelId: 'retained',
        displayName: 'User chat title',
      );
      final pins = HermesE2eGatewayStore(
        identity: const LocalDataIdentity.guest(),
        requireCurrent: () {},
      );
      ProviderContainer container() => ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          hermesE2eGatewayStoreProvider.overrideWithValue(pins),
          modelsProvider.overrideWithValue([]),
          hermesDiscoveredGatewaysProvider.overrideWith((ref) => []),
        ],
      );
      final first = container();
      addTearDown(first.dispose);
      Future<void> observeProfile(bool Function(AgentProfile?) matches) {
        final ready = Completer<void>();
        final subscription = first.listen(agentProfilesProvider, (_, next) {
          if (!ready.isCompleted && matches(next.asData?.value[_binding])) {
            ready.complete();
          }
        }, fireImmediately: true);
        return ready.future.whenComplete(subscription.close);
      }

      final profiles = first.listen(agentProfilesProvider, (_, _) {});
      addTearDown(profiles.close);
      await first.read(agentProfilesProvider.future);
      final rows = first.listen(
        availableConversationEnginesProvider,
        (_, _) {},
      );
      addTearDown(rows.close);
      expect(
        await first.read(availableConversationEnginesProvider.future),
        isEmpty,
      );
      const openclaw = AgentProfile(
        engine: AgentEngineKind.openclaw,
        state: AgentProfileState.ready,
        capabilities: AgentCapabilities.openclaw,
      );
      expect(first.read(pendingAgentEngineProfilesProvider), isTrue);
      final verified = observeProfile(
        (p) => p?.engine == AgentEngineKind.openclaw,
      );
      await pins.saveAgentProfile(_binding, openclaw);
      await verified;
      var catalog = await first.read(
        availableConversationEnginesProvider.future,
      );
      expect(
        (catalog.single.engine as HermesEngine).kind,
        AgentEngineKind.openclaw,
      );
      expect(catalog.single.label, 'OpenClaw');
      expect(first.read(pendingAgentEngineProfilesProvider), isFalse);
      final named = observeProfile(
        (p) => p?.displayName == 'Gateway agent name',
      );
      await pins.saveAgentProfile(
        _binding,
        AgentProfile.fromJson({
          ...openclaw.toJson(),
          'displayName': 'Gateway agent name',
        }),
      );
      await named;
      expect(
        (await first.read(
          availableConversationEnginesProvider.future,
        )).single.label,
        'Gateway agent name',
      );
      await first
          .read(modelSettingsProvider.notifier)
          .updateAgentPreferences(_binding, name: 'User rename');
      expect(first.read(agentDisplayNamesProvider)[_binding], 'User rename');
      final renamed = observeProfile(
        (p) => p?.displayName == 'New gateway name',
      );
      await pins.saveAgentProfile(
        _binding,
        AgentProfile.fromJson({
          ...openclaw.toJson(),
          'displayName': 'New gateway name',
        }),
      );
      await renamed;
      catalog = await first.read(availableConversationEnginesProvider.future);
      expect(catalog.single.label, 'User rename');
      final removed = observeProfile((p) => p == null);
      await pins.removeBinding(_binding);
      await removed;
      expect(
        await first.read(availableConversationEnginesProvider.future),
        isEmpty,
      );
      final restarted = container();
      addTearDown(restarted.dispose);
      await restarted.read(modelSettingsProvider.notifier).waitForResolution();
      expect(
        restarted.read(agentDisplayNamesProvider)[_binding],
        'User rename',
      );
      expect(await pins.gateways(), isEmpty);
      final saved = await (db.select(
        db.conversations,
      )..where((t) => t.id.equals(chat.conversationId))).getSingle();
      expect(
        VerifiedEngineSnapshot.parse(saved.agentSettings)?.engineKind,
        AgentEngineKind.openclaw,
      );
      final retainedProvider = conversationAgentProfileProvider((
        chat.conversationId,
        _binding,
      ));
      final retainedSubscription = restarted.listen(
        retainedProvider,
        (_, _) {},
      );
      addTearDown(retainedSubscription.close);
      final retained = await restarted.read(retainedProvider.future);
      expect(retained.engine, AgentEngineKind.openclaw);
      expect(retained.capabilities.slashCommands, isFalse);
    },
  );
}

/// Platform storage may resolve after the catalog's first frame.
class _DelayedRegistryStorage extends FlutterSecureStorage {
  final ready = Completer<void>();

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WindowsOptions? wOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
  }) async {
    if (key.endsWith('.e2e_gateways_v1')) await ready.future;
    return super.read(
      key: key,
      iOptions: iOptions,
      aOptions: aOptions,
      lOptions: lOptions,
      wOptions: wOptions,
      webOptions: webOptions,
      mOptions: mOptions,
    );
  }
}

ProviderContainer _lifecycleCatalogContainer(
  AppDatabase db,
  Future<Map<String, dynamic>> routes,
) => ProviderContainer(
  retry: (_, _) => null,
  overrides: [
    databaseProvider.overrideWithValue(db),
    hermesE2eGatewayStoreProvider.overrideWithValue(
      HermesE2eGatewayStore(
        identity: const LocalDataIdentity.guest(),
        requireCurrent: () {},
      ),
    ),
    hermesE2eGatewaysProvider.overrideWith((ref) => routes),
    cachedAgentProfilesProvider.overrideWithValue(const {}),
    agentDisplayNamesProvider.overrideWithValue(const {}),
    modelsProvider.overrideWithValue([]),
    hermesDiscoveredGatewaysProvider.overrideWith((ref) => []),
  ],
);
