// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/database/database.dart';
import '../../../../core/database/database_provider.dart';
import '../../domain/conversation_activity.dart';
import '../conversation_activity_sql.dart';
import '../conversation_store_watch.dart';
import '../../../../core/performance/ui_work_context.dart';

final conversationActivityReaderProvider = Provider<ConversationActivityReader>(
  (ref) => _DriftConversationActivityReader(ref.watch(databaseProvider)),
);

/// Implements [ConversationActivity] for local chats in SQL: one seek per
/// chat on `idx_messages_conversation`. A test pins the query plan.
final class _DriftConversationActivityReader
    implements ConversationActivityReader {
  const _DriftConversationActivityReader(this._db);

  final AppDatabase _db;

  static const _localActivitySql =
      'SELECT c.id AS id, $localConversationActivitySql AS activity_at '
      "FROM conversations c WHERE c.is_deleted = 0 AND c.kind = 'local'";

  @override
  Stream<Map<int, DateTime>> watchLocalConversationActivity() {
    final query = _db.customSelect(
      _localActivitySql,
      readsFrom: {_db.conversations, _db.messages},
    );
    return watchConversationStore(
          _db,
          TableUpdateQuery.onAllTables([_db.conversations, _db.messages]),
          query.get,
          equivalent: sameQueryRows,
          workKind: UiWorkKind.listProjection,
        )
        .map(
          (rows) => {
            for (final row in rows)
              row.read<int>('id'): row.read<DateTime>('activity_at'),
          },
        )
        // Streaming writes re-run the query; rows rebuild only on a change.
        .distinct(mapEquals);
  }
}
