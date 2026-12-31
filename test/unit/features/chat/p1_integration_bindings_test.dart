// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/chat/data/providers/conversation_list_provider.dart'
    as data;
import 'package:unboundchat/features/chat/domain/engine_ref.dart';
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/features/chat/data/conversation_list_projection.dart';
import 'package:unboundchat/features/e2e/data/e2e_runtime_provider.dart';
import 'package:unboundchat/features/models/data/providers/recent_agents_provider.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_list_ports.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_port_bindings.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_repository.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_gateway_mode_provider.dart';
import 'package:unboundchat/features/hermes/hermes_chat_lifecycle.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_address.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/services/hermes/hermes_media_vault.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/storage/secure_storage_read_cache.dart';

import '../../../helpers/conversation_list_port.dart' show ListPort;
import '../../../helpers/test_app.dart';
import '../../../helpers/test_provider_overrides.dart';

const engine = HermesEngine(gatewayId: 'gw-integration');
const root = '22222222-2222-4222-8222-222222222222';
const epoch = '33333333-3333-4333-8333-333333333333';

class _TestPaths extends PathProviderPlatform {
  _TestPaths(this.root);

  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;

  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}

void main() {
  late AppDatabase db;
  late ProviderContainer scope;
  late DriftHermesMessengerRepository repo;
  var encrypted = false;
  Object? collectionError;

  setUp(() async {
    encrypted = false;
    collectionError = null;
    // Legacy fixtures have no protected E2E mode pins.
    FlutterSecureStorage.setMockInitialValues({});
    await initTestPreferences();
    final setup = createTestOverrides();
    db = setup.db;
    scope = ProviderContainer(
      overrides: [
        ...setup.overrides,
        hermesDeletedConversationMediaCollectorProvider.overrideWithValue(
          () async {
            if (collectionError != null) throw collectionError!;
          },
        ),
        hermesRelaySessionProvider.overrideWith((_) async => null),
        hermesRelayLocalDeviceIdProvider.overrideWith((_) async => epoch),
        e2eUsableGatewayIdsProvider.overrideWithValue(const {}),
        hermesConversationUsesE2eProvider.overrideWithValue(
          (_) async => encrypted,
        ),
        data.hermesConversationThreadsNegotiatedProvider.overrideWithValue(
          true,
        ),
      ],
    );
    scope
        .read(localDataIdentityProvider.notifier)
        .setForTesting(LocalDataIdentity.authenticated('integration-test'));
    repo =
        scope.read(hermesMessengerRepositoryProvider)
            as DriftHermesMessengerRepository;
    await repo.bindChannel(
      gatewayId: engine.gatewayId,
      localDeviceId: epoch,
      channelId: root,
      displayName: 'Existing chat',
    );
    await db
        .update(db.hermesGatewayAccounts)
        .write(
          const HermesGatewayAccountsCompanion(
            deviceGeneration: Value(epoch),
            displayLabel: Value('My server'),
            availability: Value(HermesGatewayAvailability.available),
          ),
        );
    repo.setConversationAdmission(
      engine.gatewayId,
      const HermesConversationGatewayAdmission(
        deviceGeneration: epoch,
        capabilityRevision: 1,
        rootChannelIds: [root],
      ),
    );
  });
  tearDown(() async {
    scope.dispose();
    await db.close();
  });

  Future<void> waitForPending(
    ProviderContainer container,
    int id,
    ConversationListPendingMutation mutation,
  ) async {
    final projected = Completer<void>();
    final subscription = container.listen(conversationListItemProvider(id), (
      _,
      item,
    ) {
      if (item?.pendingMutation == mutation && !projected.isCompleted) {
        projected.complete();
      }
    }, fireImmediately: true);
    try {
      await projected.future;
    } finally {
      subscription.close();
    }
  }

  test(
    'pending mutation hands off its lease after last live message deletion',
    () async {
      final id = await scope.read(agentConversationStarterProvider)(
        engine,
        'Last live message',
      );
      await (db.update(
        db.hermesChannelBindings,
      )..where((t) => t.conversationId.equals(id))).write(
        const HermesChannelBindingsCompanion(remoteRevision: Value(1)),
      );
      final subscription = scope.listen(
        conversationListViewProvider,
        (_, _) {},
      );
      addTearDown(subscription.close);
      await scope.read(data.conversationListItemsProvider.future);
      final busySubscription = scope.listen(
        conversationListBusyProvider,
        (_, _) {},
      );
      addTearDown(busySubscription.close);
      final busy = scope.read(conversationListBusyProvider.notifier);
      final lease = busy.begin(id, ConversationListPendingMutation.rename);
      expect(lease, isNotNull);
      await db
          .update(db.messages)
          .write(const MessagesCompanion(isDeleted: Value(true)));
      final result = await repo.renameConversation(id, title: 'Renamed');
      expect(result.outcome, HermesConversationOutcome.pending);
      await waitForPending(scope, id, ConversationListPendingMutation.rename);
      expect(scope.read(conversationListBusyProvider), isEmpty);
      expect(busy.begin(id, ConversationListPendingMutation.rename), isNotNull);
    },
  );

  test(
    'empty agent pending deletion blocks sends through list fallback',
    () async {
      final id = await scope.read(agentConversationStarterProvider)(
        engine,
        'Last live message',
      );
      await (db.update(
        db.hermesChannelBindings,
      )..where((t) => t.conversationId.equals(id))).write(
        const HermesChannelBindingsCompanion(remoteRevision: Value(1)),
      );
      await db
          .update(db.messages)
          .write(const MessagesCompanion(isDeleted: Value(true)));
      final result = await repo.deleteConversation(id);
      expect(result.outcome, HermesConversationOutcome.pending);
      // The shared list double deliberately omits the narrow deletion feed.
      final fallbackPort = ListPort(
        items: ConversationListProjection(db).watch(includeArchived: true),
      );
      addTearDown(fallbackPort.updates.close);
      final fallback = ProviderContainer(
        overrides: [
          conversationListPortProvider.overrideWithValue(fallbackPort),
        ],
      );
      addTearDown(fallback.dispose);
      expect(
        fallback.read(conversationListPortProvider),
        isNot(isA<ConversationDeleteStatePort>()),
      );
      final subscription = fallback.listen(
        conversationListSendBlockedProvider(id),
        (_, _) {},
      );
      addTearDown(subscription.close);
      await waitForPending(
        fallback,
        id,
        ConversationListPendingMutation.delete,
      );
      expect(fallback.read(conversationListSendBlockedProvider(id)), isTrue);
    },
  );

  test(
    'connected Simple agent is selectable and first text stays atomic',
    () async {
      final port = scope.read(chatEnginePortProvider)!;
      final catalog = await port.watchCatalog().first;
      expect(catalog.agents, hasLength(1));
      expect(catalog.agents.single.engine, engine);
      expect(catalog.agents.single.canCreateDraft, isTrue);
      final before = (await db.select(db.conversations).get()).length;
      expect(scope.read(pickerRecentAgentsProvider), isEmpty);
      final choice = await selectChatEngine(port, engine);
      expect(choice.agentEngine, engine);
      expect(choice.conversationId, isNull);
      expect((await db.select(db.conversations).get()).length, before);
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);

      final id = await scope.read(agentConversationStarterProvider)(
        engine,
        'First message',
      );
      expect((await db.select(db.conversations).get()).length, before + 1);
      final message = await db.select(db.messages).getSingle();
      expect(message.conversationId, id);
      expect(message.content, 'First message');
      expect(scope.read(pickerRecentAgentsProvider), ['gw-integration']);
      expect((await db.select(db.hermesOutboxItems).get()).length, 1);
      final binding = await (db.select(
        db.hermesChannelBindings,
      )..where((t) => t.conversationId.equals(id))).getSingle();
      expect(binding.threadId, binding.channelId);
      expect(binding.rootChannelId, root);
      expect(message.pendingSync, isFalse);
      expect(await db.select(db.syncQueue).get(), isEmpty);
    },
  );

  test('invalid first text leaves no empty row', () async {
    final before = (await db.select(db.conversations).get()).length;
    await expectLater(
      scope.read(agentConversationStarterProvider)(engine, ''),
      throwsA(isA<Exception>()),
    );
    expect((await db.select(db.conversations).get()).length, before);
    expect(await db.select(db.messages).get(), isEmpty);
    expect(scope.read(pickerRecentAgentsProvider), isEmpty);
  });

  for (final retired in [false, true]) {
    test(
      'encrypted first send cannot use legacy session readiness (retired=$retired)',
      () async {
        const encryptedEngine = HermesEngine(
          gatewayId: 'gw-qualified-encrypted',
        );
        final identity = scope.read(localDataIdentityProvider);
        FlutterSecureStorage.setMockInitialValues({
          if (!retired)
            'unboundchat.${identity.namespace}.e2e_gateways_v1': jsonEncode({
              encryptedEngine.gatewayId: {
                'mode': 'e2e_v1',
                'url': 'wss://mailbox.example/e2e/v1',
                'routing': 'hosted',
              },
            }),
          if (retired)
            'unboundchat.${identity.namespace}.e2e_v1.${encryptedEngine.gatewayId}.state':
                jsonEncode({'v': 1, 'retired': true}),
        });
        await repo.bindChannel(
          gatewayId: encryptedEngine.gatewayId,
          localDeviceId: epoch,
          channelId: root,
          displayName: 'Encrypted history',
        );
        await db
            .update(db.hermesGatewayAccounts)
            .write(
              const HermesGatewayAccountsCompanion(
                deviceGeneration: Value(epoch),
                availability: Value(HermesGatewayAvailability.available),
              ),
            );
        repo.setConversationAdmission(
          encryptedEngine.gatewayId,
          const HermesConversationGatewayAdmission(
            deviceGeneration: epoch,
            capabilityRevision: 1,
            rootChannelIds: [root],
          ),
        );
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final before = (await db.select(db.conversations).get()).length;
        await expectLater(
          scope.read(agentConversationStarterProvider)(
            encryptedEngine,
            'Must not send',
          ),
          retired ? throwsFormatException : throwsStateError,
        );
        expect((await db.select(db.conversations).get()).length, before);
        expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
        expect(logs.join(), contains('event=model.agent_selection.blocked'));
        expect(logs.join(), contains('gatewayId='));
        expect(logs.join(), isNot(contains(encryptedEngine.gatewayId)));
        expect(
          logs.join(),
          contains(
            'errorCode=${retired ? 'hermes_legacy_route_blocked' : 'agent_selection_unavailable'}',
          ),
        );
        expect(
          logs.join(),
          contains(
            'errorRuntimeType=${retired ? 'ApplicationError' : 'StateError'}',
          ),
        );
      },
    );
  }

  test(
    'switching away from an agent leaves old history and opens a fresh model composer',
    () async {
      final port = scope.read(chatEnginePortProvider)!;
      final first = await scope.read(agentConversationStarterProvider)(
        engine,
        'Saved',
      );
      final choice = await selectChatEngine(
        port,
        const ByokEngine(providerId: 'openAi', modelId: 'gpt'),
        conversationId: first,
        currentEngine: engine,
      );
      expect(choice.useNativeModelSelection, isTrue);
      expect(choice.conversationId, isNull);
      expect((await db.select(db.messages).getSingle()).content, 'Saved');
      expect((await db.select(db.conversations).get()).length, 2);
    },
  );

  test(
    'one data feed includes archived rows and real archive writes keep history',
    () async {
      final list = scope.read(conversationListPortProvider)!;
      final subscription = scope.listen(
        data.conversationListItemsProvider,
        (_, _) {},
      );
      addTearDown(subscription.close);
      final rows = await list.watchItems().first;
      final id = rows.single.localConversationId;
      expect(
        await list.setArchived(id, true),
        ConversationMutationOutcome.confirmed,
      );
      final saved = await db.select(db.conversationListStates).getSingle();
      expect(saved.archivedAt, isNotNull);
      final all = await scope
          .read(data.conversationListProjectionProvider)
          .watch(includeArchived: true)
          .first;
      expect(all.single.archived, isTrue);
      expect(
        await scope.read(data.conversationListProjectionProvider).watch().first,
        isEmpty,
      );
      expect((await db.select(db.conversations).get()).length, 1);
      expect(
        await list.setArchived(id, false),
        ConversationMutationOutcome.confirmed,
      );
      expect(
        (await db.select(db.conversationListStates).getSingle()).archivedAt,
        isNull,
      );
    },
  );

  test(
    'fast rename reports saved admission instead of a stale pending result',
    () async {
      final id = await scope.read(agentConversationStarterProvider)(
        engine,
        'Saved',
      );
      await (db.update(
        db.hermesChannelBindings,
      )..where((t) => t.conversationId.equals(id))).write(
        const HermesChannelBindingsCompanion(remoteRevision: Value(1)),
      );
      final binding = await (db.select(
        db.hermesChannelBindings,
      )..where((t) => t.conversationId.equals(id))).getSingle();
      final actions = data.ConversationListActions(
        scope.read(data.conversationListProjectionProvider),
        repo,
        (gateway) async {
          final mutation = (await repo.pendingConversationMutations(
            gateway,
          )).single;
          final attempt = (await repo.claimConversationMutation(
            mutation.clientActionId,
          ))!;
          await repo.finishConversationMutation(
            attempt,
            outcome: HermesConversationOutcome.accepted,
            descriptor: HermesConversationSnapshotEntry(
              address: HermesConversationAddress(
                gatewayId: gateway,
                rootChannelId: root,
                remoteConversationId: binding.channelId,
              ),
              threadId: binding.threadId,
              legacyChannelId: null,
              parentConversationId: null,
              title: 'New title',
              origin: HermesConversationOrigin.user,
              jobId: null,
              deleted: false,
              createdAt: binding.createdAt,
              updatedAt: DateTime.now(),
              revision: 2,
            ),
          );
          await repo.resumeConversationTitle(mutation.clientActionId);
        },
      );
      final result = await actions.rename(id, 'New title');
      expect(result.outcome, HermesConversationOutcome.accepted);
      expect(
        (await repo.watchConversationMutation(id).first)!.outcome,
        result.outcome,
      );
      expect(
        (await db.select(db.hermesConversationMutations).getSingle()).stage,
        'submitted',
      );
    },
  );

  for (final state in [
    'removed',
    'removed_guest',
    'revoked',
    'legacy_migrated',
  ]) {
    test('list delete cleans local history for $state agent', () async {
      final id = await scope.read(agentConversationStarterProvider)(
        engine,
        'private-canary',
      );
      await (db.update(
        db.hermesChannelBindings,
      )..where((t) => t.conversationId.equals(id))).write(
        const HermesChannelBindingsCompanion(remoteRevision: Value(1)),
      );
      encrypted = state != 'legacy_migrated';
      if (state.startsWith('removed')) {
        await db.delete(db.hermesChannelBindings).go();
        await db.delete(db.hermesGatewayAccounts).go();
      } else {
        final namespace = scope.read(localDataIdentityProvider).namespace;
        FlutterSecureStorage.setMockInitialValues({
          if (state == 'revoked')
            'unboundchat.$namespace.e2e_v1.gw-integration.state': jsonEncode({
              'retired': true,
            }),
          if (state == 'legacy_migrated')
            'unboundchat.$namespace.e2e_gateways_v1': jsonEncode({
              'gw-replacement': {
                'mode': 'e2e_v1',
                'url': 'wss://mailbox.example/e2e/v1',
                'routing': 'hosted',
                'legacySource': 'gw-integration',
              },
            }),
        });
      }
      if (state == 'removed_guest') {
        scope
            .read(localDataIdentityProvider.notifier)
            .setForTesting(const LocalDataIdentity.guest());
        scope
            .read(localDataWorkAdmissionBarrierProvider)
            .open(const LocalDataIdentity.guest());
      }
      SecureStorageReadCache.clearAll();
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      expect(
        await scope.read(conversationListPortProvider)!.delete(id),
        ConversationMutationOutcome.confirmed,
      );
      final row = await (db.select(
        db.conversations,
      )..where((t) => t.id.equals(id))).getSingle();
      expect(row.isDeleted, isTrue);
      expect(await db.select(db.messages).get(), isEmpty);
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
      expect(await db.select(db.hermesMessageBindings).get(), isEmpty);
      expect(await db.select(db.hermesConversationMutations).get(), isEmpty);
      expect(
        (await scope
                .read(data.conversationListProjectionProvider)
                .watch(includeArchived: true)
                .first)
            .any((row) => row.localConversationId == id),
        isFalse,
      );
      expect(
        logs.join(),
        contains(
          'errorCode=${switch (state) {
            'removed' || 'removed_guest' => 'hermes_delete_binding_missing',
            _ => 'hermes_legacy_route_blocked',
          }}',
        ),
      );
      expect(logs.join(), contains('ui.hermes_chat_action.ok'));
      expect(logs.join(), isNot(contains('private-canary')));
    });
  }

  for (final otherAgent in ['none', 'readded', 'unrelated_live_legacy']) {
    test(
      'removed saved recipient deletes locally; otherAgent=$otherAgent',
      () async {
        final id = await scope.read(agentConversationStarterProvider)(
          engine,
          'private-canary',
        );
        await db
            .update(db.hermesChannelBindings)
            .write(
              const HermesChannelBindingsCompanion(remoteRevision: Value(1)),
            );
        // E2E recipients are connector-issued, independent of the installation's
        // legacy recipient. After removal SQL history survives protected state.
        await db
            .update(db.hermesGatewayAccounts)
            .write(
              const HermesGatewayAccountsCompanion(
                localDeviceId: Value('44444444-4444-4444-8444-444444444444'),
                availability: Value(HermesGatewayAvailability.unavailable),
              ),
            );
        repo.setConversationAdmission(engine.gatewayId, null);
        int? otherConversationId;
        if (otherAgent != 'none') {
          final gatewayId = otherAgent == 'readded'
              ? 'gw-readded'
              : 'gw-other-server';
          final otherChat = await repo.bindChannel(
            gatewayId: gatewayId,
            localDeviceId: epoch,
            channelId: root,
            displayName: otherAgent == 'readded'
                ? 'Re-added agent'
                : 'Hermes Основной',
          );
          otherConversationId = otherChat.conversationId;
          if (otherAgent == 'unrelated_live_legacy') {
            await (db.update(
              db.hermesGatewayAccounts,
            )..where((t) => t.gatewayId.equals(gatewayId))).write(
              const HermesGatewayAccountsCompanion(
                deviceGeneration: Value(epoch),
                availability: Value(HermesGatewayAvailability.available),
              ),
            );
            repo.setConversationAdmission(
              gatewayId,
              const HermesConversationGatewayAdmission(
                deviceGeneration: epoch,
                capabilityRevision: 1,
                rootChannelIds: [root],
              ),
            );
          }
        }
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        expect(
          await scope.read(conversationListPortProvider)!.delete(id),
          ConversationMutationOutcome.confirmed,
        );
        expect(
          (await (db.select(
            db.conversations,
          )..where((t) => t.id.equals(id))).getSingle()).isDeleted,
          isTrue,
        );
        expect(await db.select(db.messages).get(), isEmpty);
        expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
        expect(await db.select(db.hermesMessageBindings).get(), isEmpty);
        expect(await db.select(db.hermesConversationMutations).get(), isEmpty);
        final tombstone = await (db.select(
          db.hermesChannelBindings,
        )..where((t) => t.conversationId.equals(id))).getSingle();
        expect(tombstone.remoteDeletedAt, isNotNull);
        expect(logs.join(), contains('reason=route_gone'));
        expect(logs.join(), contains('reason=saved_recipient_missing'));
        expect(
          logs.join(),
          contains('errorCode=hermes_delete_binding_missing'),
        );
        expect(
          logs.join(),
          isNot(contains('operation=delete_relay_conversation')),
        );
        expect(logs.join(), isNot(contains('private-canary')));
        final otherId = otherConversationId;
        if (otherId != null) {
          expect(
            (await (db.select(
              db.conversations,
            )..where((t) => t.id.equals(otherId))).getSingle()).isDeleted,
            isFalse,
          );
          expect(
            await scope.read(hermesConversationDeleteRemoteAvailableProvider)(
              otherId,
            ),
            isTrue,
          );
        }
      },
    );
  }

  test('signed-out list delete removes a saved legacy Hermes chat', () async {
    const guest = LocalDataIdentity.guest();
    FlutterSecureStorage.setMockInitialValues({
      'database_encryption_key_v1': '12' * 32,
    });
    final setup = createTestOverrides();
    final guestDb = setup.db;
    final guestScope = ProviderContainer(
      overrides: [
        ...setup.overrides,
        hermesRelaySessionProvider.overrideWith((_) async => null),
        hermesRelayLocalDeviceIdProvider.overrideWith((_) async => epoch),
        data.hermesConversationThreadsNegotiatedProvider.overrideWithValue(
          true,
        ),
      ],
    );
    final mediaRoot = await Directory.systemTemp.createTemp('hermes-delete-');
    final previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TestPaths(mediaRoot.path);
    AppDirectories.clearCache();
    addTearDown(() async {
      guestScope.dispose();
      await guestDb.close();
      await HermesMediaVault.releaseClosedPartition(guest);
      AppDirectories.clearCache();
      PathProviderPlatform.instance = previousPaths;
      await mediaRoot.delete(recursive: true);
    });
    final admission = guestScope.read(localDataWorkAdmissionBarrierProvider);
    guestScope.read(localDataIdentityProvider.notifier).setForTesting(guest);
    admission.open(guest);
    final repository = guestScope.read(hermesE2eRepositoryProvider);
    final binding = await repository.bindChannel(
      gatewayId: engine.gatewayId,
      localDeviceId: epoch,
      channelId: root,
      displayName: 'Saved',
    );
    final id = binding.conversationId;
    const version = HermesMediaAssetVersion(
      '44444444-4444-4444-8444-444444444444',
      1,
    );
    final vault = repository.createMediaVault(
      allowGuestE2e: true,
      identity: guest,
      admission: admission,
      exports: guestScope.read(localDataExportOperationBarrierProvider),
      isCurrent: () => true,
    );
    final write = await vault.beginStore(
      const HermesMediaStoreIntent(
        version: version,
        direction: HermesMessageDirection.outbound,
        kind: HermesMediaKind.document,
        mimeType: 'text/plain',
        displayName: 'Synthetic',
        size: 3,
      ),
    );
    await write.write(Stream.value([1, 2, 3]));
    await write.close();
    vault.requestStop();
    await repository.queueMedia(conversationId: id, asset: version);
    final ciphertext = await mediaRoot
        .list(recursive: true)
        .where((entry) => entry.path.endsWith('/${version.assetId}.uhm'))
        .cast<File>()
        .single;
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);

    expect(
      await guestScope.read(conversationListPortProvider)!.delete(id),
      ConversationMutationOutcome.confirmed,
      reason: logs.join('\n'),
    );
    expect(await guestDb.select(guestDb.messages).get(), isEmpty);
    expect(
      (await guestDb.select(guestDb.conversations).getSingle()).isDeleted,
      isTrue,
    );
    expect(await guestDb.select(guestDb.hermesMessageMedia).get(), isEmpty);
    expect(await repository.readMediaAsset(version), isNull);
    expect(await ciphertext.exists(), isFalse);
    expect(
      logs.where((line) => line.contains('operation=delete_remote_copy')),
      contains(
        allOf(
          contains('ui.hermes_chat_action.degraded'),
          contains('reason=legacy_sign_in_required'),
          contains('errorCode=sync_authenticated_session_missing'),
        ),
      ),
    );
    expect(
      logs.where((line) => line.contains('operation=delete_local_copy')),
      contains(contains('ui.hermes_chat_action.ok')),
    );
    expect(
      logs.where((line) => line.contains('operation=delete_local_media')),
      contains(contains('ui.hermes_chat_action.ok')),
    );
    expect(logs.join(), isNot(contains('chat.conversation_delete.failed')));
  });

  for (final availability in HermesGatewayAvailability.values) {
    test('existing $availability route keeps unconfirmed history', () async {
      final id = await scope.read(agentConversationStarterProvider)(
        engine,
        'private-canary',
      );
      await db
          .update(db.hermesChannelBindings)
          .write(
            const HermesChannelBindingsCompanion(remoteRevision: Value(1)),
          );
      repo.setConversationAdmission(engine.gatewayId, null);
      await db
          .update(db.hermesGatewayAccounts)
          .write(
            HermesGatewayAccountsCompanion(availability: Value(availability)),
          );
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      expect(await repo.conversationDeleteRemoteBlockCode(id), isNull);
      expect(
        await scope.read(conversationListPortProvider)!.delete(id),
        ConversationMutationOutcome.rejected,
      );
      expect(
        (await (db.select(
          db.conversations,
        )..where((t) => t.id.equals(id))).getSingle()).isDeleted,
        isFalse,
      );
      expect(await db.select(db.messages).get(), hasLength(1));
      expect(await db.select(db.hermesOutboxItems).get(), hasLength(1));
      expect(logs.join(), contains('ui.hermes_chat_action.failed'));
      expect(logs.join(), contains('mode=hermes'));
      expect(
        logs.join(),
        contains('errorCode=hermes_delete_remote_unavailable'),
      );
      expect(logs.join(), isNot(contains('private-canary')));
    });
  }

  for (final stage in HermesConversationRefusalStage.values) {
    test('delete failure exports its refusal stage ${stage.token}', () async {
      const privateLabel = 'stage-private-canary';
      final id = (await db.select(db.conversations).getSingle()).id;
      await db
          .update(db.conversations)
          .write(const ConversationsCompanion(title: Value(privateLabel)));
      await db
          .update(db.hermesChannelBindings)
          .write(
            HermesChannelBindingsCompanion(
              remoteRevision: Value(
                stage == HermesConversationRefusalStage.draftProof ? 0 : 1,
              ),
              routeKind: const Value(HermesConversationRouteKind.legacyRoot),
              rootChannelId: Value(
                stage == HermesConversationRefusalStage.addressLoad
                    ? null
                    : root,
              ),
            ),
          );
      if (stage == HermesConversationRefusalStage.existingMutation) {
        await db
            .into(db.hermesConversationMutations)
            .insert(
              HermesConversationMutationsCompanion.insert(
                clientActionId: '99999999-9999-4999-8999-999999999999',
                conversationId: id,
                kind: 'delete',
                expectedRevision: 1,
                payload: '{"title":"stage-private-canary"}',
              ),
            );
      } else if (stage ==
          HermesConversationRefusalStage.conversationAdmission) {
        repo.setConversationAdmission(engine.gatewayId, null);
      }
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      expect(
        await scope.read(conversationListPortProvider)!.delete(id),
        ConversationMutationOutcome.rejected,
      );
      final command = logs.singleWhere(
        (line) => line.contains(
          'ui.hermes_chat_action.failed operation=delete_relay_conversation',
        ),
      );
      final port = logs.singleWhere(
        (line) => line.contains('chat.conversation_delete.failed'),
      );
      for (final line in [command, port]) {
        expect(line, contains('stage=${stage.token}'));
        expect(line, contains('conversationId=lt100'));
        expect(line, isNot(contains('stage-private-')));
      }
    });
  }

  for (final condition in HermesConversationRouteCondition.values) {
    test(
      'unresolved delete exports its route condition ${condition.token}',
      () async {
        const privateLabel = 'route-private-canary';
        final id = (await db.select(db.conversations).getSingle()).id;
        await db
            .update(db.conversations)
            .write(const ConversationsCompanion(title: Value(privateLabel)));
        final hasRoot =
            condition == HermesConversationRouteCondition.legacyUnresolved;
        final legacyUnresolved =
            condition != HermesConversationRouteCondition.missingRootChannelId;
        await db
            .update(db.hermesChannelBindings)
            .write(
              HermesChannelBindingsCompanion(
                remoteRevision: const Value(1),
                origin:
                    condition == HermesConversationRouteCondition.historyImport
                    ? const Value('history_import')
                    : const Value.absent(),
                rootChannelId: Value(hasRoot ? root : null),
                routeKind: Value(
                  legacyUnresolved
                      ? HermesConversationRouteKind.legacyUnresolved
                      : HermesConversationRouteKind.legacyRoot,
                ),
              ),
            );
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        expect(
          await scope.read(conversationListPortProvider)!.delete(id),
          ConversationMutationOutcome.rejected,
        );
        final command = logs.singleWhere(
          (line) => line.contains(
            'ui.hermes_chat_action.failed operation=delete_relay_conversation',
          ),
        );
        final port = logs.singleWhere(
          (line) => line.contains('chat.conversation_delete.failed'),
        );
        for (final line in [command, port]) {
          expect(line, contains('routeCondition=${condition.token}'));
          expect(line, contains('reason=conversation_route_unresolved'));
          expect(line, isNot(contains(privateLabel)));
        }
      },
    );
  }

  test(
    'live offline encrypted pin retains its foreign recipient history',
    () async {
      final id = await scope.read(agentConversationStarterProvider)(
        engine,
        'Saved',
      );
      await db
          .update(db.hermesChannelBindings)
          .write(
            const HermesChannelBindingsCompanion(remoteRevision: Value(1)),
          );
      await db
          .update(db.hermesGatewayAccounts)
          .write(
            const HermesGatewayAccountsCompanion(
              localDeviceId: Value('44444444-4444-4444-8444-444444444444'),
              availability: Value(HermesGatewayAvailability.unavailable),
            ),
          );
      repo.setConversationAdmission(engine.gatewayId, null);
      final namespace = scope.read(localDataIdentityProvider).namespace;
      FlutterSecureStorage.setMockInitialValues({
        'unboundchat.$namespace.e2e_gateways_v1': jsonEncode({
          engine.gatewayId: {
            'mode': 'e2e_v1',
            'url': 'wss://mailbox.example/e2e/v1',
            'routing': 'hosted',
          },
        }),
      });
      SecureStorageReadCache.clearAll();
      encrypted = true;
      expect(
        await scope.read(conversationListPortProvider)!.delete(id),
        ConversationMutationOutcome.rejected,
      );
      expect(
        (await (db.select(
          db.conversations,
        )..where((t) => t.id.equals(id))).getSingle()).isDeleted,
        isFalse,
      );
      expect(await db.select(db.messages).get(), hasLength(1));
      final port =
          scope.read(conversationListPortProvider)!
              as ConversationDeleteFailurePort;
      expect(port.deleteFailureReason(id), 'conversation_threads_unavailable');
    },
  );

  test(
    'media cleanup failure stays diagnosable after local deletion commits',
    () async {
      final id = await scope.read(agentConversationStarterProvider)(
        engine,
        'Saved',
      );
      await db.delete(db.hermesChannelBindings).go();
      collectionError = StateError('private-canary');
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      expect(
        await scope.read(conversationListPortProvider)!.delete(id),
        ConversationMutationOutcome.confirmed,
      );
      expect(await db.select(db.messages).get(), isEmpty);
      expect(
        logs.join(),
        contains('errorCode=hermes_delete_media_cleanup_failed'),
      );
      expect(logs.join(), contains('reason=vault_recovery_required'));
      expect(logs.join(), isNot(contains('private-canary')));
    },
  );

  test('the canonical feed updates unread after its first snapshot', () async {
    final id = await db
        .into(db.conversations)
        .insert(ConversationsCompanion.insert(title: 'Model chat'));
    final list = scope.read(conversationListPortProvider)!;
    expect(
      (await list.watchItems().first)
          .where((r) => r.localConversationId == id)
          .single
          .unread,
      isFalse,
    );
    final update = list.watchItems().firstWhere(
      (rows) => rows.any((r) => r.localConversationId == id && r.unread),
    );
    await db
        .into(db.messages)
        .insert(
          MessagesCompanion.insert(
            conversationId: id,
            content: 'New answer',
            role: MessageRole.assistant,
            status: MessageStatus.sent,
          ),
        );
    expect(
      (await update).where((r) => r.localConversationId == id).single.unread,
      isTrue,
    );
  });

  test('retained ports cannot write after an account change', () async {
    final list = scope.read(conversationListPortProvider)!;
    final starter = scope.read(agentConversationStarterProvider);
    scope
        .read(localDataIdentityProvider.notifier)
        .setForTesting(LocalDataIdentity.authenticated('other'));
    await expectLater(list.setArchived(1, true), throwsStateError);
    await expectLater(starter(engine, 'Old owner'), throwsStateError);
    expect(await db.select(db.conversationListStates).get(), isEmpty);
    expect(await db.select(db.messages).get(), isEmpty);
  });

  test(
    'unconfirmed remote delete retains queued work and local history',
    () async {
      final id = await scope.read(agentConversationStarterProvider)(
        engine,
        'Saved',
      );
      await (db.update(
        db.hermesChannelBindings,
      )..where((t) => t.conversationId.equals(id))).write(
        const HermesChannelBindingsCompanion(remoteRevision: Value(1)),
      );
      repo.deleteAdmissions.publish(
        engine.gatewayId,
        HermesDeleteAdmission(
          deviceGeneration: epoch,
          capabilityRevision: 1,
          isCurrent: () => true,
        ),
      );
      expect(
        await scope.read(conversationListPortProvider)!.delete(id),
        ConversationMutationOutcome.pending,
      );
      final mutation = await db
          .select(db.hermesConversationMutations)
          .getSingle();
      expect(mutation.lastOutcome, 'pending');
      expect(jsonDecode(mutation.payload), {
        'title': null,
        hermesDeleteFenceRequired: true,
      });
      final attempt = (await repo.claimConversationMutation(
        mutation.clientActionId,
        dispatchesGuardedDelete: true,
      ))!;
      await repo.finishConversationMutation(
        attempt,
        outcome: HermesConversationOutcome.rejected,
      );
      final row = await (db.select(
        db.conversations,
      )..where((t) => t.id.equals(id))).getSingle();
      expect(row.isDeleted, isFalse);
      expect(await db.select(db.messages).get(), hasLength(1));
      expect(
        await scope.read(conversationListPortProvider)!.watchItems().first,
        contains(predicate((dynamic row) => row.localConversationId == id)),
      );
    },
  );

  test(
    'connected delete still submits and confirms the remote tombstone',
    () async {
      final id = await scope.read(agentConversationStarterProvider)(
        engine,
        'Saved',
      );
      await (db.update(
        db.hermesChannelBindings,
      )..where((t) => t.conversationId.equals(id))).write(
        const HermesChannelBindingsCompanion(remoteRevision: Value(1)),
      );
      final binding = await (db.select(
        db.hermesChannelBindings,
      )..where((t) => t.conversationId.equals(id))).getSingle();
      var remoteCalls = 0;
      final actions = data.ConversationListActions(
        scope.read(data.conversationListProjectionProvider),
        repo,
        (gateway) async {
          remoteCalls++;
          final mutation = (await repo.pendingConversationMutations(
            gateway,
          )).single;
          final attempt = (await repo.claimConversationMutation(
            mutation.clientActionId,
          ))!;
          await repo.finishConversationMutation(
            attempt,
            outcome: HermesConversationOutcome.accepted,
            descriptor: HermesConversationSnapshotEntry(
              address: HermesConversationAddress(
                gatewayId: gateway,
                rootChannelId: root,
                remoteConversationId: binding.channelId,
              ),
              threadId: binding.threadId,
              legacyChannelId: null,
              parentConversationId: null,
              title: null,
              origin: HermesConversationOrigin.user,
              jobId: null,
              deleted: true,
              createdAt: binding.createdAt,
              updatedAt: DateTime.now(),
              revision: 2,
            ),
          );
        },
      );
      await deleteHermesChat(
        conversationId: id,
        repository: repo,
        usesE2e: (_) async => true,
        remoteDeleteAvailable: (_) async =>
            await repo.conversationDeleteRemoteBlockCode(id) == null,
        deleteChannel: (_, _) async =>
            throw StateError('legacy_route_forbidden'),
        deleteConversation: (id) async => (await actions.delete(id)).outcome,
        requireCurrent: () {},
      );
      expect(remoteCalls, 1);
      expect(
        (await db.select(db.hermesConversationMutations).getSingle())
            .lastOutcome,
        'accepted',
      );
      expect(await db.select(db.messages).get(), isEmpty);
      expect(
        (await (db.select(
          db.conversations,
        )..where((t) => t.id.equals(id))).getSingle()).isDeleted,
        isTrue,
      );
    },
  );
}
