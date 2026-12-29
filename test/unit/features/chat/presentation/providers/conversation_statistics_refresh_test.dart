// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/settings/data/repositories/cost_event_repository.dart';

import '../../../../../helpers/test_database.dart';
import '../../../../../helpers/test_data_builders.dart';

void main() {
  for (final syncId in <String?>[null, 'synced-conversation']) {
    test(
      'statistics refresh on commits and reopening (syncId=$syncId)',
      () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final conversation = await insertTestConversation(db, syncId: syncId);
        final ledger = CostEventRepository(db);
        final container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(db),
            messageRepositoryProvider.overrideWithValue(
              MessageRepositoryImpl(db),
            ),
            costEventRepositoryProvider.overrideWithValue(ledger),
          ],
        );
        addTearDown(container.dispose);
        final provider = conversationStatsProvider(conversation.id);
        var subscription = container.listen(provider, (_, _) {});
        expect((await container.read(provider.future)).messageCount, 0);
        await container.pump();

        Future<void> commit(int tokens, double cost, double search) =>
            db.transaction(() async {
              await db
                  .into(db.messages)
                  .insert(
                    MessagesCompanion.insert(
                      conversationId: conversation.id,
                      content: 'Synthetic answer',
                      role: MessageRole.assistant,
                      status: MessageStatus.sent,
                      promptTokens: Value(tokens),
                      completionTokens: Value(tokens * 2),
                      webSearchUsed: const Value(true),
                      cost: Value(cost),
                      searchCost: Value(search),
                    ),
                  );
              await ledger.recordCostEvent(
                apiKeyHash: 'synthetic-hash',
                modelId: 'synthetic-model',
                cost: cost,
                searchCost: search,
                conversationSyncId: syncId,
                conversationLocalId: conversation.id,
              );
            });

        Future<ConversationStats> snapshot() async {
          // Let Drift commit notifications and Riverpod's invalidations settle.
          for (var i = 0; i < 8; i++) {
            await Future<void>.delayed(Duration.zero);
            await container.pump();
          }
          return container.read(provider.future);
        }

        await commit(10, 0.03, 0.004);
        var stats = await snapshot();
        expect(stats.messageCount, 1);
        expect(stats.totalPromptTokens, 10);
        expect(stats.totalCompletionTokens, 20);
        expect(stats.totalCost, closeTo(0.03, 0.000001));
        expect(stats.searchCost, closeTo(0.004, 0.000001));
        expect(stats.webSearchUsed, isTrue);
        subscription.close();
        await container.pump();
        await commit(20, 0.05, 0.006);
        subscription = container.listen(provider, (_, _) {});
        stats = await snapshot();
        expect(stats.messageCount, 2);
        expect(stats.totalPromptTokens, 30);
        expect(stats.totalCost, closeTo(0.08, 0.000001));
        expect(stats.searchCost, closeTo(0.01, 0.000001));

        await (db.update(db.messages)
              ..where((row) => row.conversationId.equals(conversation.id)))
            .write(const MessagesCompanion(isDeleted: Value(true)));
        stats = await snapshot();
        expect(stats.messageCount, 0);
        expect(stats.totalPromptTokens, 0);
        expect(stats.webSearchUsed, isFalse);
        if (syncId != null) {
          expect(stats.totalCost, closeTo(0.08, 0.000001));
          expect(stats.searchCost, closeTo(0.01, 0.000001));
        }
        subscription.close();
        await container.pump();
      },
    );
  }
}
