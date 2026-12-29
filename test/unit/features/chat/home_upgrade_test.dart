// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart' show Value;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/chat/data/providers/conversation_list_provider.dart'
    as data;
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_list_ports.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_port_bindings.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';

import '../../../helpers/upgraded_conversation_database.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('v66 upgrade keeps the unified Home list readable', () async {
    SharedPreferences.setMockInitialValues({'onboarding_completed': true});
    FlutterSecureStorage.setMockInitialValues({});
    final db = await createUpgradedConversationDatabase();
    addTearDown(db.close);
    final scope = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        allModelsProvider.overrideWithValue(const []),
        modelsProvider.overrideWithValue(const []),
        hermesRelaySessionProvider.overrideWith((_) async => null),
      ],
    );
    addTearDown(scope.dispose);
    scope
        .read(localDataIdentityProvider.notifier)
        .setForTesting(LocalDataIdentity.authenticated('upgrade-owner'));
    final port = scope.read(conversationListPortProvider)!;
    expect(port, isA<BoundConversationListPort>());

    var settled = Completer<AsyncValue<List<ConversationListItem>>>();
    String? expectedTitle;
    void observe(
      AsyncValue<List<ConversationListItem>>? previous,
      AsyncValue<List<ConversationListItem>> next,
    ) {
      if (!next.isLoading &&
          !settled.isCompleted &&
          (next.hasError ||
              expectedTitle == null ||
              next.value?.any((row) => row.title == expectedTitle) == true)) {
        settled.complete(next);
      }
    }

    var subscription = scope.listen(
      conversationListViewProvider,
      observe,
      fireImmediately: true,
    );
    addTearDown(() => subscription.close());
    final beforeSwitch = await settled.future;
    expect(
      beforeSwitch.hasError,
      isFalse,
      reason: 'Error loading conversations: ${beforeSwitch.error}',
    );
    // The restored Home may unmount under routes; its cached port must
    // still support reopening the same saved list.
    subscription.close();
    await scope.pump();
    settled = Completer<AsyncValue<List<ConversationListItem>>>();
    subscription = scope.listen(
      conversationListViewProvider,
      observe,
      fireImmediately: true,
    );
    final view = await settled.future;
    expect(
      view.hasError,
      isFalse,
      reason: 'Error loading conversations: ${view.error}',
    );
    final first = await port.watchItems().first;
    expect(first.length, 33);
    expect(view.requireValue.length, 33);
    expect(
      view.requireValue.map((r) => r.localConversationId).toSet().length,
      33,
    );
    expect(
      view.requireValue.where((r) => r.archived).single.localConversationId,
      30,
    );
    expect(await db.select(db.hermesGatewayAccounts).get(), hasLength(2));
    // Retained Simple agents have no E2E bindings. Their labels stay visible,
    // while an absent relay session still blocks new conversation creation.
    final sessionSubscription = scope.listen(
      hermesRelaySessionProvider,
      (_, _) {},
    );
    addTearDown(sessionSubscription.close);
    expect(await scope.read(hermesRelaySessionProvider.future), isNull);
    final catalogSubscription = scope.listen(
      chatEngineCatalogProvider,
      (_, _) {},
    );
    addTearDown(catalogSubscription.close);
    final catalog = await scope.read(chatEngineCatalogProvider.future);
    expect(catalog.agents.map((agent) => agent.engine.gatewayId), [
      'gateway-1',
      'gateway-2',
    ]);
    expect(catalog.state, ChatEngineCatalogState.unavailable);
    expect(catalog.agents.every((agent) => !agent.canCreateDraft), isTrue);
    settled = Completer<AsyncValue<List<ConversationListItem>>>();
    expectedTitle = 'Updated saved chat';
    await (db.update(db.conversations)..where((row) => row.id.equals(1))).write(
      const ConversationsCompanion(title: Value('Updated saved chat')),
    );
    final updated = await settled.future;
    expect(updated.hasError, isFalse, reason: '${updated.error}');
    expect(
      updated.requireValue
          .singleWhere((row) => row.localConversationId == 1)
          .title,
      'Updated saved chat',
    );
    expect(await db.select(db.syncQueue).get(), isEmpty);
    expect(
      (await scope.read(data.conversationListProjectionProvider).watch().first)
          .length,
      32,
    );
  });
}
