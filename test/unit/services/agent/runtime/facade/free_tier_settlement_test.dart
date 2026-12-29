// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_route.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';
import 'package:unboundchat/services/free_tier/free_tier_providers.dart';
import 'package:unboundchat/services/free_tier/free_tier_service.dart';
import 'package:unboundchat/services/free_tier/free_tier_status_refresh.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';

import '../../../../../helpers/test_database.dart';
import 'runtime_facade_harness.dart';

// The production resolver currently routes the free proxy to plain. Keep the
// agent route covered too, including multiple provider calls in one turn.
class _FreeModel extends ScriptedModel implements OpenRouterService {
  _FreeModel(super.replies);

  @override
  bool get isFreeTier => true;
}

class _Quota extends Fake implements FreeTierService {
  int reads = 0;

  @override
  Future<FreeTierStatus> getStatus() async => FreeTierStatus(
    messagesUsed: reads++ == 0 ? 0 : 1,
    costUsd: 0,
    isExhausted: false,
  );
}

void main() {
  test(
    'free-tier agent turn refreshes once after multiple model calls',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final quota = _Quota();
      final container = ProviderContainer(
        overrides: [
          freeTierServiceProvider.overrideWith((ref) async => quota),
          isOnlineProvider.overrideWithValue(true),
        ],
      );
      addTearDown(container.dispose);
      final status = container.listen(freeTierStatusProvider, (_, _) {});
      addTearDown(status.close);
      expect(
        (await container.read(freeTierStatusProvider.future)).messagesRemaining,
        10,
      );
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final messages = MessageRepositoryImpl(db);
      final conversations = ConversationRepositoryImpl(db);
      final model = _FreeModel([toolCallReply('todo'), textReply('Done')]);
      final facade = buildHarnessFacade(
        db: db,
        sessions: DriftSessionStore(db),
        runs: AgentRunRepository(db),
        messages: messages,
        conversations: conversations,
        model: model,
        gateway: CountingGateway(),
        onFreeTierTurnSettled: container.read(freeTierStatusRefreshProvider),
      );
      addTearDown(facade.dispose);
      final chat = await conversations.createConversation(title: 'Agent quota');
      expect(
        facade.routeFor(conversation: chat, model: harnessModel),
        RuntimeRoute.v2Agent,
      );
      final settled = facade
          .watchTurn(chat.id)
          .firstWhere((state) => !state.active && state.lastStopReason != null);
      await facade.send(
        RuntimeSendRequest(
          conversationId: chat.id,
          isNewConversation: false,
          text: 'Hello',
          model: harnessModel,
          identity: db.localDataIdentity,
        ),
      );
      await settled;
      await facade.stop(chat.id);
      await container.pump();
      expect(model.seen, hasLength(2));
      expect(
        (await container.read(freeTierStatusProvider.future)).messagesRemaining,
        9,
      );
      expect(quota.reads, 2);
      expect(
        logs.where((line) => line.contains('chat.free_tier_refresh.observed')),
        hasLength(1),
      );
    },
  );
}
