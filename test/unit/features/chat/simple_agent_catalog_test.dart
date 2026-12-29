// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/chat/data/conversation_list_projection.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversations_filter.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/chat/data/providers/conversation_list_provider.dart';
import 'package:unboundchat/features/chat/domain/engine_ref.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/e2e/data/agent_profile_provider.dart';
import 'package:unboundchat/features/e2e/data/e2e_runtime_provider.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/hermes/hermes_relay_client.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late List<String> logs;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);

  for (final saved in [false, true]) {
    test(
      'connected Simple agent is selectable (${saved ? "saved" : "discovered"})',
      () async {
        final scope = await _catalogScope(saved: saved, discovered: !saved);
        final catalog = await scope.read(chatEngineCatalogProvider.future);
        expect(catalog.state, ChatEngineCatalogState.ready);
        expect(catalog.agents, hasLength(1));
        expect(catalog.agents.single.engine, _engine);
        expect(catalog.agents.single.canCreateDraft, isTrue);
        final selected = await selectChatEngine(
          scope.read(chatEnginePortProvider)!,
          catalog.agents.single.engine,
        );
        expect(selected.agentEngine, _engine);
        expect(
          logs.join(),
          contains('event=model.engine_catalog_load.started'),
        );
        expect(logs.join(), contains('event=model.engine_catalog_load.ok'));
      },
    );
  }

  for (final route in ['E2E', 'Simple', 'legacy']) {
    test(
      '$route catalog identity matches the shared visible chat projection',
      () async {
        final scope = await _catalogScope(
          encrypted: route == 'E2E',
          usable: route == 'E2E',
          threads: route != 'legacy',
        );
        final db = scope.read(databaseProvider);
        final repo = DriftHermesMessengerRepository(db);
        final projection = ConversationListProjection(db);
        final older = await repo.bindChannel(
          gatewayId: _engine.gatewayId,
          localDeviceId: 'device',
          channelId: 'old-root',
          displayName: 'Juniper notes',
        );
        final empty = await repo.bindChannel(
          gatewayId: _engine.gatewayId,
          localDeviceId: 'device',
          channelId: 'empty-root',
          displayName: 'Cedar notes',
        );
        final newest = await repo.bindChannel(
          gatewayId: _engine.gatewayId,
          localDeviceId: 'device',
          channelId: 'new-root',
          displayName: 'Pine notes',
        );
        if (route != 'legacy') {
          await (db.update(db.hermesChannelBindings)..where(
                (row) => row.conversationId.isIn([
                  older.conversationId,
                  newest.conversationId,
                ]),
              ))
              .write(
                const HermesChannelBindingsCompanion(
                  rootChannelId: Value('thread-root'),
                  routeKind: Value(HermesConversationRouteKind.thread),
                ),
              );
        }
        await repo.queueText(
          conversationId: older.conversationId,
          text: 'Older',
        );
        await repo.queueText(
          conversationId: newest.conversationId,
          text: 'Newer',
        );
        await (db.update(db.conversations)
              ..where((row) => row.id.equals(older.conversationId)))
            .write(const ConversationsCompanion(isBookmarked: Value(true)));
        for (final (id, day) in [
          (older.conversationId, 1),
          (newest.conversationId, 2),
        ]) {
          await (db.update(
            db.conversations,
          )..where((row) => row.id.equals(id))).write(
            ConversationsCompanion(
              updatedAt: Value(DateTime.utc(2026, 10, day)),
            ),
          );
        }
        final catalog = await scope.read(chatEngineCatalogProvider.future);
        expect(catalog.agents.single.canCreateDraft, route != 'legacy');
        final gatewayId = catalog.agents.single.engine.gatewayId;
        final visible = await projection.watch(hideEmptyAgentChats: true).first;
        expect(visible.map((row) => row.agentGatewayId), [
          gatewayId,
          gatewayId,
        ]);
        expect(
          visible.map((row) => row.localConversationId),
          isNot(contains(empty.conversationId)),
        );
        expect(
          AgentChatsFilter(
            gatewayId,
          ).applyItems(visible, []).map((row) => row.localConversationId),
          [newest.conversationId, older.conversationId],
        );
        await projection.setArchived(older.conversationId, archived: true);
        final all = await projection
            .watch(includeArchived: true, hideEmptyAgentChats: true)
            .first;
        expect(
          AgentChatsFilter(
            gatewayId,
          ).applyItems(all, []).single.localConversationId,
          newest.conversationId,
        );
        expect(
          const ArchivedChats().applyItems(all, []).single.localConversationId,
          older.conversationId,
        );
      },
    );
  }

  test(
    'runtime_not_ready with known agents exposes unavailable and logs cause',
    () async {
      final scope = await _catalogScope(notReady: true);
      final catalog = await scope.read(chatEngineCatalogProvider.future);
      expect(catalog.state, ChatEngineCatalogState.unavailable);
      expect(
        logs.join(),
        contains(
          'event=model.engine_catalog_load.degraded '
          'stage=binding_registry reason=runtime_not_ready',
        ),
      );
      expect(
        logs.join(),
        contains('event=model.engine_catalog_load.degraded state=unavailable'),
      );
      expect(logs.join(), contains('reason=runtime_not_ready'));
      expect(logs.join(), contains('errorCode=hermes_runtime_not_ready'));
      expect(logs.join(), contains('errorRuntimeType=StateError'));
      expect(logs.join(), isNot(contains('private-readiness-canary')));
    },
  );

  for (final usable in [false, true]) {
    test('E2E draft admission requires its runtime (usable=$usable)', () async {
      final scope = await _catalogScope(encrypted: true, usable: usable);
      final catalog = await scope.read(chatEngineCatalogProvider.future);
      expect(catalog.agents, hasLength(1));
      expect(catalog.agents.single.canCreateDraft, usable);
      expect(logs.join().contains('stage=encrypted_admission'), !usable);
    });
  }

  test(
    'retired E2E stays hidden even in stale discovery and logs refusal',
    () async {
      final scope = await _catalogScope(retired: true, discovered: true);
      final catalog = await scope.read(chatEngineCatalogProvider.future);
      expect(catalog.agents, isEmpty);
      expect(logs.join(), contains('event=model.engine_catalog_load.degraded'));
      expect(logs.join(), contains('reason=downgrade_refused'));
      expect(logs.join(), contains('errorRuntimeType=ApplicationError'));
      expect(logs.join(), contains('errorCode=agent_selection_unavailable'));
    },
  );

  test(
    'unreadable mode authority fails closed and logs a sanitized error',
    () async {
      final scope = await _catalogScope(unreadable: true);
      await expectLater(
        scope.read(chatEngineCatalogProvider.future),
        throwsFormatException,
      );
      expect(logs.join(), contains('event=model.engine_catalog_load.failed'));
      expect(logs.join(), contains('reason=route_unavailable'));
      expect(logs.join(), contains('errorRuntimeType=FormatException'));
      expect(logs.join(), contains('errorCode=agent_selection_unavailable'));
      expect(logs.join(), isNot(contains('private-mode-canary')));
    },
  );

  test('migrated Simple source does not return as a second agent', () async {
    final scope = await _catalogScope(migrated: true, discovered: true);
    final catalog = await scope.read(chatEngineCatalogProvider.future);
    expect(catalog.agents, isEmpty);
    expect(logs.join(), contains('reason=downgrade_refused'));
  });

  testWidgets(
    'unavailable New Chat reaches picker instead of model-key setup',
    (tester) async {
      bool? hasAgents;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            chatEngineCatalogProvider.overrideWith(
              (_) => Stream.value(
                const ChatEngineCatalog(
                  state: ChatEngineCatalogState.unavailable,
                  agents: [],
                ),
              ),
            ),
          ],
          child: MaterialApp(
            home: Consumer(
              builder: (context, ref, _) => TextButton(
                onPressed: () async {
                  hasAgents = await hasSavedChatAgentEngines(ref);
                },
                child: const Text('New chat'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('New chat'));
      await tester.pumpAndSettle();
      expect(hasAgents, isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}

const _engine = HermesEngine(gatewayId: 'gw-simple-gateway');

Future<ProviderContainer> _catalogScope({
  bool saved = true,
  bool discovered = false,
  bool notReady = false,
  bool encrypted = false,
  bool usable = false,
  bool threads = true,
  bool retired = false,
  bool unreadable = false,
  bool migrated = false,
}) async {
  final identity = LocalDataIdentity.authenticated('simple-picker-test');
  final prefix = 'unboundchat.${identity.namespace}';
  FlutterSecureStorage.setMockInitialValues({
    if (encrypted || migrated)
      '$prefix.e2e_gateways_v1': jsonEncode({
        (migrated ? 'gw-migrated' : _engine.gatewayId): {
          'mode': 'e2e_v1',
          'url': 'wss://mailbox.example/e2e/v1',
          'routing': 'hosted',
          if (migrated) 'legacySource': _engine.gatewayId,
        },
      }),
    if (retired || unreadable)
      '$prefix.e2e_v1.${_engine.gatewayId}.state': unreadable
          ? 'private-mode-canary'
          : jsonEncode({'v': 1, 'retired': true}),
  });
  final db = AppDatabase.forTesting(NativeDatabase.memory());
  addTearDown(db.close);
  if (saved) {
    await db
        .into(db.hermesGatewayAccounts)
        .insert(
          HermesGatewayAccountsCompanion.insert(
            gatewayId: _engine.gatewayId,
            localDeviceId: 'device',
            availability: const Value(HermesGatewayAvailability.available),
          ),
        );
  }
  final scope = ProviderContainer(
    retry: (_, _) => null,
    overrides: [
      databaseProvider.overrideWithValue(db),
      modelsProvider.overrideWithValue([]),
      cachedAgentProfilesProvider.overrideWithValue({
        if (encrypted) _engine.gatewayId: AgentProfile.hermesDefaults,
      }),
      e2eUsableGatewayIdsProvider.overrideWithValue({
        if (usable) _engine.gatewayId,
      }),
      if (notReady)
        hermesE2eGatewaysProvider.overrideWith(
          (_) async => throw HermesRuntimeNotReadyException(
            StateError('private-readiness-canary'),
          ),
        ),
      hermesConversationThreadsNegotiatedProvider.overrideWithValue(threads),
      hermesDiscoveredGatewaysProvider.overrideWith(
        (_) => [
          if (discovered)
            HermesRelayManagementGateway(
              gatewayId: _engine.gatewayId,
              connected: true,
              createdAt: DateTime.utc(2026, 9, 18),
            ),
        ],
      ),
    ],
  );
  addTearDown(scope.dispose);
  scope.read(localDataIdentityProvider.notifier).setForTesting(identity);
  final sub = scope.listen(chatEngineCatalogProvider, (_, _) {});
  addTearDown(sub.close);
  return scope;
}
