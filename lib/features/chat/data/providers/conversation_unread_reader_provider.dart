// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/database/database.dart';
import '../../../../core/database/database_provider.dart';
import '../../domain/conversation_unread.dart';
import '../conversation_store_watch.dart';
import '../../../../core/performance/ui_work_context.dart';

final conversationUnreadReaderProvider = Provider<ConversationUnreadReader>(
  (ref) => _DriftConversationUnreadReader(ref.watch(databaseProvider)),
);

/// Implements the rule documented on [ConversationUnread] in SQL.
///
/// Every message lookup is a seek on `idx_messages_conversation`
/// (`conversation_id, created_at` over live rows). That index is partial:
/// SQLite uses it only where the query itself states `is_deleted = 0`, so
/// that literal stays in every subquery. A test pins the query plan.
final class _DriftConversationUnreadReader implements ConversationUnreadReader {
  const _DriftConversationUnreadReader(this._db);

  final AppDatabase _db;

  // An exact mark also writes last_read_at in its own second. Keep that
  // second governed by the painted identities; only a later timestamp extends
  // the prefix. An older timestamp never retracts anything the cursor saw.
  static String _unseenAfterReadMarkersSql(String identity) =>
      '''
      m.created_at >= MAX(COALESCE(rc.message_created_at,-9223372036854775808),
        COALESCE(c.last_read_at,-9223372036854775808))
      AND ((rc.conversation_id IS NOT NULL AND
        (m.created_at > rc.message_created_at OR
          (m.created_at = rc.message_created_at AND
            CASE WHEN rc.seen_identities_json IS NOT NULL AND $identity IS NOT NULL
              THEN NOT EXISTS (SELECT 1 FROM json_each(rc.seen_identities_json) seen WHERE seen.key=$identity)
              ELSE m.id>rc.message_id END)))
        OR rc.conversation_id IS NULL)
      AND (m.created_at > COALESCE(c.last_read_at,-9223372036854775808)
        OR (rc.conversation_id IS NOT NULL AND
          c.last_read_at <= rc.message_created_at))
''';

  // The MAX of non-null markers keeps the lower bound a range on the index, so a
  // read chat costs one seek however long it is; an `IS NULL OR` would read
  // every message. Times are stored as Unix seconds, so the floor sits below
  // any of them. A reply counts only once it is sent with answer content.
  // `p` is the message just before `m` in transcript order. A NULL watermark
  // makes `<=` unknown, so in a never-read chat no reply counts as seen.
  // Legacy final rows copy accumulated tool calls for display. Those are
  // history only when every call already has a tool result before this row.
  static final _unseenLocalConversationsSql =
      '''
SELECT c.id AS id FROM conversations c
LEFT JOIN conversation_read_cursors rc ON rc.conversation_id = c.id
WHERE c.is_deleted = 0 AND c.kind = 'local'
  AND EXISTS (
    SELECT 1 FROM messages m
    WHERE m.conversation_id = c.id AND m.is_deleted = 0
      AND ${_unseenAfterReadMarkersSql('m.sync_id')}
      AND m.role = 'assistant' AND m.status = 'sent'
      AND (m.tool_calls IS NULL OR trim(m.tool_calls) IN ('', '[]', 'null')
        OR CASE WHEN json_valid(m.tool_calls) THEN
          json_type(m.tool_calls) = 'array' AND NOT EXISTS (
            SELECT 1 FROM json_each(m.tool_calls) call
            WHERE NOT EXISTS (
              SELECT 1 FROM messages result
              WHERE result.conversation_id = m.conversation_id
                AND result.is_deleted = 0 AND result.role = 'tool'
                AND result.tool_call_id = CASE WHEN call.type = 'object'
                  THEN json_extract(call.value, '\$.id') END
                AND (result.created_at, result.id) < (m.created_at, m.id)
            )
          ) ELSE 0 END)
      AND (length(trim(m.content, char(9) || char(10) || char(13) || ' ')) > 0
        OR EXISTS (SELECT 1 FROM attachments a WHERE a.message_id = m.id))
      AND (rc.conversation_id IS NOT NULL OR NOT EXISTS (
        SELECT 1 FROM messages p
        WHERE p.id = (
          SELECT q.id FROM messages q
          WHERE q.conversation_id = m.conversation_id AND q.is_deleted = 0
            AND (q.created_at, q.id) < (m.created_at, m.id)
          ORDER BY q.created_at DESC, q.id DESC
          LIMIT 1
        )
          AND p.role IN ('user', 'tool')
          AND p.created_at <= c.last_read_at
      ))
  )
''';

  @override
  Stream<Set<int>> watchUnseenLocalConversationIds() {
    final query = _db.customSelect(
      _unseenLocalConversationsSql,
      readsFrom: {
        _db.conversations,
        _db.conversationReadCursors,
        _db.messages,
        _db.attachments,
      },
    );
    return watchConversationStore(
          _db,
          TableUpdateQuery.onAllTables([
            _db.conversations,
            _db.conversationReadCursors,
            _db.messages,
            _db.attachments,
          ]),
          query.get,
          equivalent: sameQueryRows,
          workKind: UiWorkKind.listProjection,
        )
        .map((rows) => {for (final row in rows) row.read<int>('id')})
        // Streaming writes re-run the query; rows rebuild only on a change.
        .distinct(setEquals);
  }

  @override
  Stream<Set<int>> watchUnseenHermesConversationIds() {
    final tables = <TableInfo>{
      _db.conversations,
      _db.conversationReadCursors,
      _db.messages,
      _db.hermesMessageBindings,
      _db.hermesMessagePromptStates,
      _db.hermesMessageMedia,
    };
    final query = _db.customSelect(
      // created_at stays at first delivery when a message is edited. In
      // particular, b.sequence and c.updated_at are activity, not unread.
      // A seen draft becoming visible still needs an indexed first-content
      // marker; the message's creation time cannot notify that transition.
      '''
SELECT c.id FROM conversations c
LEFT JOIN conversation_read_cursors rc ON rc.conversation_id=c.id
WHERE c.kind='hermesRelay' AND c.is_deleted=0 AND EXISTS (
  SELECT 1 FROM messages m
  JOIN hermes_message_bindings b ON b.local_message_id=m.id
  WHERE m.conversation_id=c.id
    AND ${_unseenAfterReadMarkersSql('COALESCE(m.sync_id,b.relay_message_id)')}
    AND m.hermes_unread_eligible=1
)
''',
      readsFrom: tables,
    );
    return watchConversationStore(
          _db,
          TableUpdateQuery.onAllTables(tables),
          query.get,
          equivalent: sameQueryRows,
          workKind: UiWorkKind.listProjection,
        )
        .map((rows) => {for (final row in rows) row.read<int>('id')})
        .distinct(setEquals);
  }
}
