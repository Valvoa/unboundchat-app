// SPDX-License-Identifier: MIT
import 'package:drift/native.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/providers/search_message_format_provider.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';

import '../../../helpers/test_data_builders.dart';

void main() {
  test(
    'global search uses stored Hermes format, including Markdown user text',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final container = ProviderContainer(
        overrides: [databaseProvider.overrideWithValue(db)],
      );
      try {
        final local = await insertTestConversation(db);
        final localUser = await insertTestMessage(db, conversationId: local.id);
        final localAnswer = await insertTestMessage(
          db,
          conversationId: local.id,
          role: MessageRole.assistant,
        );
        final repository = DriftHermesMessengerRepository(db);
        final bound = await repository.bindChannel(
          gatewayId: 'search-gateway',
          localDeviceId: '11111111-1111-4111-8111-111111111111',
          channelId: 'search-channel',
          displayName: 'Search channel',
        );
        final channel =
            await (db.select(db.hermesChannelBindings)..where(
                  (row) => row.conversationId.equals(bound.conversationId),
                ))
                .getSingle();
        final plainAnswer = await insertTestMessage(
          db,
          conversationId: bound.conversationId,
          role: MessageRole.assistant,
        );
        final richUser = await insertTestMessage(
          db,
          conversationId: bound.conversationId,
        );
        final richAnswer = await insertTestMessage(
          db,
          conversationId: bound.conversationId,
          role: MessageRole.assistant,
        );
        for (final message in [richUser, richAnswer]) {
          final id = await db
              .into(db.hermesMessageBindings)
              .insert(
                HermesMessageBindingsCompanion.insert(
                  channelBindingId: channel.id,
                  localMessageId: message.id,
                  author: message.role == MessageRole.user
                      ? HermesMessageAuthor.user
                      : HermesMessageAuthor.assistant,
                  direction: HermesMessageDirection.inbound,
                ),
              );
          await db
              .into(db.hermesMessageRichStates)
              .insert(
                HermesMessageRichStatesCompanion.insert(
                  messageBindingId: Value(id),
                  textFormat: const Value(HermesTextFormat.markdown),
                ),
              );
        }
        final markdownIds = await container.read(searchMessageFormatProvider)([
          localUser,
          localAnswer,
          plainAnswer,
          richUser,
          richAnswer,
        ]);
        expect(markdownIds, {localAnswer.id, richUser.id, richAnswer.id});
        expect(await container.read(searchMessageFormatProvider)([]), isEmpty);
      } finally {
        container.dispose();
        await db.close();
      }
    },
  );
}
