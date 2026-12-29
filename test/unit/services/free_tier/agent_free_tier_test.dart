// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show QueryExecutor, SqlDialect;
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:drift/native.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import 'package:flutter/foundation.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import '../../../helpers/deployment_fixtures.dart';
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/features/chat/domain/engine_ref.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/free_tier/free_tier_providers.dart';
import 'package:unboundchat/services/free_tier/free_tier_service.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';

class _LocalReadExecutor extends Mock implements QueryExecutor {}

const _agent = ChatEngineCatalog(
  agents: [
    ChatAgentEngine(
      engine: HermesEngine(gatewayId: 'fixture-id'),
      label: 'SECRET_AGENT_NAME',
      availability: ConversationListAvailability.unavailable,
      canCreateDraft: false,
    ),
  ],
);

void main() {
  setUp(() {
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
    AppConfig.debugApplePureByokOverride = false;
  });
  tearDown(() {
    BackendBuildProfile.debugSelectedOverride = null;
    AppConfig.debugApplePureByokOverride = null;
  });

  ProviderContainer container({
    bool saved = false,
    Future<bool>? savedRead,
    bool key = false,
    EntitlementDecision pro = EntitlementDecision.denied,
    AppDatabase? db,
    required Stream<ChatEngineCatalog> catalog,
    void Function()? network,
  }) {
    FlutterSecureStorage.setMockInitialValues({});
    final store = HermesE2eGatewayStore(
      identity: const LocalDataIdentity.guest(),
      requireCurrent: () {},
    );
    final result = ProviderContainer(
      overrides: [
        if (db == null)
          savedFreeTierAgentPresenceProvider.overrideWith(
            (_) => savedRead ?? Future.value(saved),
          )
        else ...[
          databaseProvider.overrideWithValue(db),
          hermesE2eGatewayStoreProvider.overrideWithValue(store),
        ],
        chatEngineCatalogProvider.overrideWith((_) => catalog),
        hasAnyApiKeyProvider.overrideWith((_) async => key),
        configuredProvidersProvider.overrideWith(
          (_) async => key ? [ApiProvider.openRouter] : [],
        ),
        freeTierStatusProvider.overrideWith(
          (_) async => const FreeTierStatus(
            messagesUsed: 6,
            costUsd: 0,
            isExhausted: false,
          ),
        ),
        freeTierServiceProvider.overrideWith((_) async {
          network?.call();
          throw StateError('network must not be called');
        }),
        entitlementAccessProvider.overrideWithValue(
          EntitlementAccessState(pro: pro, sync: EntitlementDecision.denied),
        ),
      ],
    );
    result.listen(freeTierAgentAddedProvider, (_, _) {});
    addTearDown(result.dispose);
    return result;
  }

  test(
    'cold start without saved agents resolves before catalog and network',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final never = Completer<ChatEngineCatalog>();
      var calls = 0;
      final c = container(
        db: db,
        catalog: Stream.fromFuture(never.future),
        network: () => calls++,
      );
      expect(await c.read(isFreeTierModeProvider.future), isTrue);
      expect(c.read(chatEngineCatalogProvider).isLoading, isTrue);
      expect(calls, 0);
    },
  );

  test(
    'saved agents disable cold start then settled empty catalog restores quota',
    () async {
      final catalog = StreamController<ChatEngineCatalog>();
      addTearDown(catalog.close);
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      await db
          .into(db.hermesGatewayAccounts)
          .insert(
            HermesGatewayAccountsCompanion.insert(
              gatewayId: 'saved-local',
              localDeviceId: 'device',
            ),
          );
      final c = container(db: db, catalog: catalog.stream);
      expect(await c.read(isFreeTierModeProvider.future), isFalse);
      catalog.add(const ChatEngineCatalog(agents: []));
      await c.pump();
      expect(await c.read(isFreeTierModeProvider.future), isTrue);
      expect(
        (await c.read(freeTierStatusProvider.future)).messagesRemaining,
        4,
      );
      catalog.add(
        const ChatEngineCatalog(
          state: ChatEngineCatalogState.unavailable,
          agents: [],
        ),
      );
      await c.pump();
      expect(await c.read(isFreeTierModeProvider.future), isTrue);
    },
  );

  test(
    'offline agent disables quota and catalog without network; removal restores',
    () async {
      var calls = 0;
      final catalog = StreamController<ChatEngineCatalog>();
      addTearDown(catalog.close);
      final c = container(
        saved: true,
        catalog: catalog.stream,
        network: () => calls++,
      );
      catalog.add(_agent);
      expect(await c.read(isFreeTierModeProvider.future), isFalse);
      expect(await c.read(freeTierQuotaPresentationProvider.future), isFalse);
      expect(await c.read(freeTierOffWithAgentProvider.future), isTrue);
      expect(
        (await c.read(freeTierOpenRouterServiceProvider.future)).service,
        isNull,
      );
      expect(
        await c.read(freeTierCatalogAvailabilityReasonProvider.future),
        'agent_connected',
      );
      expect(calls, 0);
      catalog.add(const ChatEngineCatalog(agents: []));
      await c.pump();
      expect(await c.read(freeTierAgentAddedProvider.future), isFalse);
      expect(await c.read(isFreeTierModeProvider.future), isTrue);
      expect(await c.read(freeTierQuotaPresentationProvider.future), isTrue);
    },
  );

  test('ready catalog survives a later local bootstrap failure', () async {
    final local = Completer<bool>();
    final catalog = StreamController<ChatEngineCatalog>();
    addTearDown(catalog.close);
    final c = container(savedRead: local.future, catalog: catalog.stream);
    await c.pump();
    catalog.add(_agent);
    await c.pump();
    expect(await c.read(freeTierAgentAddedProvider.future), isTrue);
    local.completeError(StateError('synthetic local failure'));
    await c.pump();
    expect(c.read(freeTierAgentAddedProvider).requireValue, isTrue);
    expect(await c.read(isFreeTierModeProvider.future), isFalse);
  });

  test(
    'unsettled local bootstrap failure falls back to no saved agents',
    () async {
      final local = Completer<bool>();
      final c = container(
        savedRead: local.future,
        catalog: const Stream.empty(),
      );
      final result = expectLater(
        c.read(freeTierAgentAddedProvider.future),
        completion(isFalse),
      );
      local.completeError(StateError('synthetic local failure'));
      await result;
    },
  );

  test(
    'quota diagnostics do not start agent discovery for an own-key user',
    () async {
      var bootstrapReads = 0;
      final c = ProviderContainer(
        overrides: [
          hasAnyApiKeyProvider.overrideWith((_) async => true),
          savedFreeTierAgentPresenceProvider.overrideWith((_) async {
            bootstrapReads++;
            return false;
          }),
          chatEngineCatalogProvider.overrideWith((_) => const Stream.empty()),
          entitlementAccessProvider.overrideWithValue(
            const EntitlementAccessState(
              pro: EntitlementDecision.denied,
              sync: EntitlementDecision.denied,
            ),
          ),
        ],
      );
      addTearDown(c.dispose);
      expect(await c.read(freeTierQuotaPresentationProvider.future), isFalse);
      expect(bootstrapReads, 0);
    },
  );

  test('quota event identifies agent_connected without user content', () async {
    final lines = <String>[];
    final previous = debugPrint;
    debugPrint = (message, {wrapWidth}) {
      if (message != null) lines.add(message);
    };
    addTearDown(() => debugPrint = previous);
    final c = container(saved: true, catalog: Stream.value(_agent));
    expect(await c.read(freeTierQuotaPresentationProvider.future), isFalse);
    final event = lines.singleWhere(
      (line) => line.contains('auth.free_tier_status.trace'),
    );
    expect(event, contains('reason=agent_connected'));
    expect(event, contains('phase=quota_presentation'));
    expect(event, contains('visible=false'));
    expect(event, contains('proAccess=denied'));
    expect(event, isNot(contains('SECRET_PROMPT')));
    expect(event, isNot(contains('SECRET_AGENT_NAME')));
    expect(event, isNot(contains('fixture-id')));
  });

  test(
    'own OpenRouter key and Pro preserve their existing presentation rules',
    () async {
      final keyed = container(
        saved: true,
        key: true,
        catalog: Stream.value(_agent),
      );
      expect(await keyed.read(isFreeTierModeProvider.future), isFalse);
      expect(await keyed.read(freeTierOffWithAgentProvider.future), isFalse);
      final pro = container(
        saved: true,
        pro: EntitlementDecision.granted,
        catalog: Stream.value(_agent),
      );
      expect(await pro.read(freeTierQuotaPresentationProvider.future), isFalse);
      expect(await pro.read(freeTierOffWithAgentProvider.future), isFalse);
    },
  );

  testWidgets(
    'failed local read restores no-agent free mode and reports without waiting',
    (tester) async {
      final executor = _LocalReadExecutor();
      when(() => executor.dialect).thenReturn(SqlDialect.sqlite);
      final db = AppDatabase.forTesting(executor);
      addTearDown(db.close);
      when(() => executor.ensureOpen(db)).thenAnswer((_) async => true);
      when(() => executor.close()).thenAnswer((_) async {});
      when(() => executor.runSelect(any(), any())).thenAnswer(
        (_) async => throw StateError('SECRET_LOCAL_STORAGE_CONTENT'),
      );
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final noAgent = container(catalog: const Stream.empty());
      final failed = container(db: db, catalog: const Stream.empty());
      noAgent.listen(isFreeTierModeProvider, (_, _) {});
      failed.listen(isFreeTierModeProvider, (_, _) {});
      // Only drain microtasks: no runAsync, real delay or fake-time advance.
      await tester.pump();
      expect(noAgent.read(isFreeTierModeProvider).requireValue, isTrue);
      expect(
        failed.read(isFreeTierModeProvider).requireValue,
        noAgent.read(isFreeTierModeProvider).requireValue,
      );
      expect(
        failed.read(savedFreeTierAgentPresenceProvider).requireValue,
        isFalse,
      );
      final events = lines.where(
        (line) => line.contains('event=auth.free_tier_status.failed'),
      );
      expect(events, hasLength(1));
      expect(events.single, contains('phase=saved_agent_presence'));
      expect(events.single, isNot(contains('SECRET_LOCAL_STORAGE_CONTENT')));
      verify(() => executor.runSelect(any(), any())).called(1);
      noAgent.dispose();
      failed.dispose();
    },
  );

  test('Apple never offers free mode even with an empty catalog', () async {
    AppConfig.debugApplePureByokOverride = true;
    final c = container(catalog: const Stream.empty());
    expect(await c.read(isFreeTierModeProvider.future), isFalse);
    expect(await c.read(freeTierOffWithAgentProvider.future), isFalse);
    expect(
      (await c.read(freeTierOpenRouterServiceProvider.future)).service,
      isNull,
    );
  });
}
