// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/drift.dart';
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
import 'package:unboundchat/features/e2e/data/agent_profile_provider.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/agent_display_name_provider.dart';
import 'package:unboundchat/features/hermes/hermes_management_controller.dart';
import 'package:unboundchat/features/hermes/hermes_management_models.dart';
import 'package:unboundchat/features/hermes/hermes_management_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/e2e/e2e_binding_removal.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/test_database.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final retainsChat in [true, false]) {
    test(
      'retirement fences stale remote results and restart; saved chat=$retainsChat',
      () async {
        final scope = await _scope(
          guest: false,
          paired: true,
          staleRemote: true,
        );
        final container = scope.container;
        await container.read(hermesCachedManagementTopologyProvider.future);
        final controller = container.read(
          hermesManagementControllerProvider.notifier,
        );
        await controller.refresh();
        expect(
          container.read(hermesManagementControllerProvider).gateways,
          hasLength(1),
        );
        if (!retainsChat) {
          await scope.db.delete(scope.db.hermesChannelBindings).go();
        }
        await scope.db
            .update(scope.db.hermesGatewayAccounts)
            .write(
              const HermesGatewayAccountsCompanion(
                availability: Value(HermesGatewayAvailability.unavailable),
              ),
            );
        await container.read(hermesCachedManagementTopologyProvider.future);
        // This route-only commit also models startup recovery after a crash.
        // No further SQL notification or account-backed pruning hides the row.
        await scope.store.removeBinding('gw-one');
        container.invalidate(hermesCachedManagementTopologyProvider);
        await container.read(hermesCachedManagementTopologyProvider.future);
        expect(
          container.read(hermesManagementControllerProvider).gateways,
          isEmpty,
        );
        await controller.refresh();
        expect(
          container.read(hermesManagementControllerProvider).gateways,
          isEmpty,
          reason:
              'even a stale successful management read cannot undo retirement',
        );
        container.invalidate(hermesCachedManagementTopologyProvider);
        await container.read(hermesCachedManagementTopologyProvider.future);
        expect(
          container.read(hermesManagementControllerProvider).gateways,
          isEmpty,
        );
        expect(scope.logs.join(), contains('stage=agent_visibility'));
        expect(scope.logs.join(), contains('reason=downgrade_refused'));
      },
    );
  }

  test(
    'unreadable authority hides cached rows and logs a sanitized code',
    () async {
      final scope = await _scope(guest: true, paired: false);
      await scope.container.read(hermesCachedManagementTopologyProvider.future);
      // Replace the record through the plugin so existing readers receive the
      // same invalidation as production. Replacing the whole mock backend
      // bypasses that notification without running the app's startup reset.
      await const FlutterSecureStorage().write(
        key: 'unboundchat.guest.e2e_v1.gw-one.state',
        value: 'private-authority-sentinel',
      );
      scope.container.invalidate(hermesCachedManagementTopologyProvider);
      await expectLater(
        scope.container.read(hermesCachedManagementTopologyProvider.future),
        throwsFormatException,
      );
      expect(
        scope.container.read(hermesManagementControllerProvider).gateways,
        isEmpty,
      );
      expect(scope.logs.join(), contains('api.hermes_management.degraded'));
      expect(scope.logs.join(), contains('stage=agent_visibility'));
      expect(scope.logs.join(), contains('errorRuntimeType=FormatException'));
      expect(
        scope.logs.join(),
        contains('errorCode=agent_selection_unavailable'),
      );
      expect(scope.logs.join(), isNot(contains('private-authority-sentinel')));
    },
  );

  for (final guest in [true, false]) {
    test(
      'retired paired agent leaves no management or picker row; Guest=$guest',
      () async {
        final scope = await _scope(guest: guest, paired: true);
        final container = scope.container;
        final before = await container.read(
          hermesCachedManagementTopologyProvider.future,
        );
        expect(before.gateways.single.gatewayId, 'gw-one');
        expect(
          container.read(hermesManagementControllerProvider).gateways,
          hasLength(1),
        );
        final messages = await scope.db.select(scope.db.messages).get();
        final removal = E2eBindingRemoval(
          store: scope.store,
          protocolStoreFor: (binding) => SecureProtocolStore(
            identity: scope.identity,
            binding: binding,
            requireCurrent: () {},
          ),
          requireCurrent: () {},
          stopBinding: (binding) async {
            // The production removal owner marks the saved gateway unavailable
            // before erasing authority, while retaining its transcript bindings.
            await (scope.db.update(
              scope.db.hermesGatewayAccounts,
            )..where((g) => g.gatewayId.equals(binding))).write(
              const HermesGatewayAccountsCompanion(
                availability: Value(HermesGatewayAvailability.unavailable),
              ),
            );
          },
          deleteHostedMailbox: (_) async => true,
          clearPushTarget: (_) async => fail('remote deletion clears push'),
          publishRemoval: () async {
            container.invalidate(hermesE2eGatewaysProvider);
            await container.read(hermesE2eGatewaysProvider.future);
          },
        );
        expect(
          await removal.removeHostedBinding('gw-one'),
          AgentRemovalOutcome.removedEverywhere,
        );
        await container.read(hermesCachedManagementTopologyProvider.future);
        await Future<void>.delayed(Duration.zero);
        expect(
          await container.read(availableConversationEnginesProvider.future),
          isEmpty,
          reason: 'the picker must not offer the retired identity as Simple',
        );
        expect(
          container.read(hermesManagementControllerProvider).gateways,
          isEmpty,
          reason:
              'a retained encrypted transcript must not become a Simple agent',
        );
        container.invalidate(hermesManagementControllerProvider);
        expect(
          container.read(hermesManagementControllerProvider).gateways,
          isEmpty,
          reason: 'reopening management must preserve retirement',
        );
        await expectLater(
          scope.store.requireLegacy('gw-one'),
          throwsA(
            isA<FormatException>().having(
              (error) => error.message,
              'code',
              'downgrade_refused',
            ),
          ),
        );
        expect(await scope.db.select(scope.db.messages).get(), messages);
        final binding = await scope.repository.loadConversationBinding(
          scope.chatId,
        );
        expect(binding.gatewayId, 'gw-one');
        await expectLater(
          scope.repository.queueText(
            conversationId: scope.chatId,
            text: 'Cannot send',
          ),
          throwsA(
            isA<HermesMessengerException>().having(
              (error) => error.reason,
              'failure',
              HermesMessengerFailure.channelUnavailable,
            ),
          ),
        );
        expect(scope.logs.join(), contains('api.agent_removal.started'));
        expect(scope.logs.join(), contains('api.agent_removal.ok'));
        expect(scope.logs.join(), contains('scope=everywhere'));
      },
    );

    test(
      'genuine Simple agent stays in management and picker; Guest=$guest',
      () async {
        final scope = await _scope(guest: guest, paired: false);
        await scope.container.read(
          hermesCachedManagementTopologyProvider.future,
        );
        expect(
          scope.container
              .read(hermesManagementControllerProvider)
              .gateways
              .single
              .gatewayId,
          'gw-one',
        );
        final engines = await scope.container.read(
          availableConversationEnginesProvider.future,
        );
        expect(engines.single.engine, const HermesEngine(gatewayId: 'gw-one'));
        expect(engines.single.usesE2e, isFalse);
      },
    );
  }
}

Future<_Scope> _scope({
  required bool guest,
  required bool paired,
  bool staleRemote = false,
}) async {
  SharedPreferences.setMockInitialValues({});
  final identity = guest
      ? const LocalDataIdentity.guest()
      : LocalDataIdentity.authenticated('removal-test');
  final prefix = 'unboundchat.${identity.namespace ?? 'guest'}';
  FlutterSecureStorage.setMockInitialValues({
    if (paired)
      '$prefix.e2e_gateways_v1': jsonEncode({
        'gw-one': {
          'mode': 'e2e_v1',
          'url': 'wss://mailbox.example/e2e/v1',
          'routing': 'hosted',
        },
      }),
    if (paired) '$prefix.e2e_v1.gw-one.state': jsonEncode({'v': 1}),
  });
  final db = createTestDatabase();
  final repository = DriftHermesMessengerRepository(db);
  final chat = await repository.bindChannel(
    gatewayId: 'gw-one',
    localDeviceId: 'device',
    channelId: 'default',
    displayName: 'Saved chat',
  );
  await repository.queueText(
    conversationId: chat.conversationId,
    text: 'Saved transcript sentinel',
  );
  final store = HermesE2eGatewayStore(
    identity: identity,
    requireCurrent: () {},
  );
  final container = ProviderContainer(
    retry: (_, _) => null,
    overrides: [
      databaseProvider.overrideWithValue(db),
      hermesManagementCacheRepositoryProvider.overrideWithValue(repository),
      hermesManagementAccessProvider.overrideWithValue(
        guest ? HermesManagementAccess.signedOut : HermesManagementAccess.ready,
      ),
      hermesManagementRemoteRepositoryProvider.overrideWithValue(
        staleRemote ? _Remote() : null,
      ),
      hermesE2eGatewayStoreProvider.overrideWithValue(store),
      // Bypass unrelated startup key cleanup, preserving real route notifications.
      hermesE2eGatewaysProvider.overrideWith((ref) async {
        final sub = store.routeChanges.listen((_) => ref.invalidateSelf());
        ref.onDispose(sub.cancel);
        return store.gateways();
      }),
      modelsProvider.overrideWithValue([]),
      cachedAgentProfilesProvider.overrideWithValue({}),
      agentDisplayNamesProvider.overrideWithValue({}),
      hermesDiscoveredGatewaysProvider.overrideWith((_) => []),
    ],
  );
  container.read(localDataIdentityProvider.notifier).setForTesting(identity);
  final sub = container.listen(hermesManagementControllerProvider, (_, _) {});
  final engines = container.listen(
    availableConversationEnginesProvider,
    (_, _) {},
  );
  final logs = <String>[];
  AppLogger.instance.installSessionSink(logs.add);
  addTearDown(() async {
    AppLogger.instance.clearSessionSink();
    engines.close();
    sub.close();
    container.dispose();
    await repository.settleIconAssignments();
    await db.close();
  });
  return _Scope(
    container,
    db,
    repository,
    store,
    identity,
    chat.conversationId,
    logs,
  );
}

class _Scope {
  _Scope(
    this.container,
    this.db,
    this.repository,
    this.store,
    this.identity,
    this.chatId,
    this.logs,
  );
  final ProviderContainer container;
  final AppDatabase db;
  final DriftHermesMessengerRepository repository;
  final HermesE2eGatewayStore store;
  final LocalDataIdentity identity;
  final int chatId;
  final List<String> logs;
}

class _Remote implements HermesManagementRemoteRepository {
  @override
  HermesManagementRemoteOperation beginOperation() => _RemoteOperation();
}

class _RemoteOperation implements HermesManagementRemoteOperation {
  @override
  Future<HermesRemoteManagementTopology> refresh() async =>
      HermesRemoteManagementTopology([
        HermesRemoteManagementGateway(
          gatewayId: 'gw-one',
          connected: true,
          createdAt: DateTime.utc(2026, 10, 28),
          channels: [],
        ),
      ]);
  @override
  Future<bool> synchronizeRuntime() async => true;
  @override
  void close() {}
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}
