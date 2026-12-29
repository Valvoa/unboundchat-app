// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/database/database.dart';
import '../../../../core/database/database_provider.dart';
import '../../../../core/database/tables.dart';

/// Global search needs the same authenticated text format as the Hermes view.
/// A batch read avoids a separate transcript subscription for every hit.
final searchMessageFormatProvider =
    Provider<Future<Set<int>> Function(List<Message>)>((ref) {
      final db = ref.watch(databaseProvider);
      return (messages) async {
        if (messages.isEmpty) return <int>{};
        final hermes =
            await (db.select(db.conversations)..where(
                  (row) =>
                      row.id.isIn(
                        messages.map((message) => message.conversationId),
                      ) &
                      row.kind.equalsValue(ConversationKind.hermesRelay),
                ))
                .get();
        final hermesIds = hermes.map((row) => row.id).toSet();
        final markdownIds = {
          for (final message in messages)
            if (!hermesIds.contains(message.conversationId) &&
                message.role != MessageRole.user)
              message.id,
        };
        final hermesMessageIds = messages
            .where((message) => hermesIds.contains(message.conversationId))
            .map((message) => message.id)
            .toList();
        if (hermesMessageIds.isEmpty) return markdownIds;
        final bindings = db.hermesMessageBindings;
        final rich = db.hermesMessageRichStates;
        final rows =
            await (db.select(bindings).join([
                  innerJoin(rich, rich.messageBindingId.equalsExp(bindings.id)),
                ])..where(
                  bindings.localMessageId.isIn(hermesMessageIds) &
                      rich.textFormat.equalsValue(HermesTextFormat.markdown),
                ))
                .get();
        markdownIds.addAll(
          rows.map((row) => row.readTable(bindings).localMessageId),
        );
        return markdownIds;
      };
    });
