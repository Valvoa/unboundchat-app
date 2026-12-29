// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/data/conversation_list_visibility_sql.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';

import '../../../helpers/test_data_builders.dart';

void main() {
  for (final role in [MessageRole.system, MessageRole.tool, MessageRole.user]) {
    for (final deleted in [false, true]) {
      test(
        'live message source agrees with visibility SQL: $role deleted=$deleted',
        () async {
          final db = AppDatabase.forTesting(NativeDatabase.memory());
          addTearDown(db.close);
          final conversation = await insertTestConversation(db);
          await (db.update(
            db.conversations,
          )..where((c) => c.id.equals(conversation.id))).write(
            const ConversationsCompanion(
              kind: Value(ConversationKind.hermesRelay),
            ),
          );
          await insertTestMessage(
            db,
            conversationId: conversation.id,
            role: role,
            isDeleted: deleted,
          );
          final visible = await db
              .customSelect(
                'SELECT c.id FROM conversations c WHERE $visibleConversationSql',
              )
              .get();
          final live = await MessageRepositoryImpl(
            db,
          ).watchMessages(conversation.id).first;
          expect(live.isNotEmpty, visible.isNotEmpty);
          expect(live.isNotEmpty, !deleted);
          final latest = await MessageRepositoryImpl(
            db,
          ).getMessagesPaginated(conversation.id, limit: 1);
          expect(latest.isNotEmpty, visible.isNotEmpty);
        },
      );
    }
  }
}
