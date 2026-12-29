// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../utils/log_ref.dart';
import 'package:drift/drift.dart';

import '../../services/logging/app_logger.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_fields.dart';
import 'database.dart';
import 'conversation_preferences_store.dart';
import '../../features/chat/domain/conversation_read_boundary.dart';

/// Exact transcript positions supplement the legacy whole-second watermark.
/// A running exchange keeps its prompt outside the completed read prefix.
class ConversationReadCursorStore {
  ConversationReadCursorStore(this.db);
  final AppDatabase db;

  /// A remote endpoint is not an ordinal until its stable identity resolves.
  /// Missing history remains in the preference for a later sync/import pass.
  Future<void> resolve(
    int conversationId,
    String? endpoints,
  ) => db.transaction(() async {
    if (endpoints == null) return;
    await db.customStatement(
      'UPDATE conversations SET last_read_at=last_read_at WHERE id=?',
      [conversationId],
    );
    final values = (jsonDecode(endpoints) as Map).cast<String, int>();
    final previous = await (db.select(
      db.conversationReadCursors,
    )..where((r) => r.conversationId.equals(conversationId))).getSingleOrNull();
    var id = previous?.messageId ?? 0;
    var at = previous?.messageCreatedAt ?? 0;
    String? identity = previous?.messageIdentity;
    for (final entry in values.entries) {
      final row = await db
          .customSelect(
            'SELECT m.id,m.created_at FROM messages m LEFT JOIN hermes_message_bindings b ON b.local_message_id=m.id '
            'WHERE m.conversation_id=? AND (m.sync_id=? OR b.relay_message_id=?) LIMIT 1',
            variables: [
              Variable(conversationId),
              Variable(entry.key),
              Variable(entry.key),
            ],
          )
          .getSingleOrNull();
      if (row == null) continue;
      final nextId = row.read<int>('id');
      final nextAt = row.read<int>('created_at');
      if (nextAt > at || nextAt == at && nextId > id) {
        id = nextId;
        at = nextAt;
        identity = entry.key;
      }
    }
    if (identity == null) return;
    final seen = ConversationPreferencesStore.mergeCursorJson(
      previous?.seenIdentitiesJson,
      endpoints,
    );
    if (id == previous?.messageId && seen == previous?.seenIdentitiesJson) {
      return;
    }
    await db
        .into(db.conversationReadCursors)
        .insertOnConflictUpdate(
          ConversationReadCursorsCompanion.insert(
            conversationId: Value(conversationId),
            messageId: id,
            messageCreatedAt: at,
            messageIdentity: Value(identity),
            seenIdentitiesJson: Value(seen),
          ),
        );
    AppLogger.instance.event(
      LogEvents.storageReadCursorRepairOk,
      fields: {
        'count': LogValue.count(1),
        'scope': LogValue.token('read_cursor_repair'),
        'phase': LogValue.token('resolved'),
        'conversationId': LogValue.ref(LogRef.rowId(conversationId)),
      },
    );
  });

  Future<void> advance(
    int conversationId,
    DateTime readThrough, {
    ConversationReadBoundary? boundary,
  }) => db.transaction(() async {
    await db.customStatement(
      'UPDATE conversations SET last_read_at=last_read_at WHERE id=?',
      [conversationId],
    );
    final pending = await db
        .customSelect(
          '''
SELECT id FROM messages WHERE conversation_id=? AND is_deleted=0
  AND status IN ('sending','streaming') ORDER BY created_at,id LIMIT 1
''',
          variables: [Variable(conversationId)],
        )
        .getSingleOrNull();
    final pendingId = boundary == null
        ? pending?.read<int>('id')
        : boundary.pendingMessageId;
    final rows = await db
        .customSelect(
          '''
SELECT m.id,m.created_at,m.sync_id,b.relay_message_id FROM messages m
LEFT JOIN hermes_message_bindings b ON b.local_message_id=m.id
WHERE m.conversation_id=? AND m.is_deleted=0 AND m.created_at<=?
  AND (? IS NULL OR m.id=?)
  AND (? IS NULL OR (m.created_at,m.id)<(
    SELECT created_at,id FROM messages WHERE id=?))
ORDER BY m.created_at DESC,m.id DESC LIMIT 1
''',
          variables: [
            Variable(conversationId),
            Variable(
              boundary == null
                  ? readThrough.millisecondsSinceEpoch ~/ 1000
                  : 9223372036854775807,
            ),
            Variable(boundary?.messageId),
            Variable(boundary?.messageId),
            Variable(pendingId),
            Variable(pendingId),
          ],
        )
        .get();
    final previous = await (db.select(
      db.conversationReadCursors,
    )..where((r) => r.conversationId.equals(conversationId))).getSingleOrNull();
    final row = rows.firstOrNull;
    final id = row?.read<int>('id') ?? 0;
    final at = row?.read<int>('created_at') ?? 0;
    if (previous != null &&
        (at < previous.messageCreatedAt ||
            at == previous.messageCreatedAt && id < previous.messageId)) {
      return;
    }
    final pendingIdentity = pendingId == null
        ? null
        : await db
              .customSelect(
                'SELECT COALESCE(m.sync_id,b.relay_message_id) AS identity FROM messages m '
                'LEFT JOIN hermes_message_bindings b ON b.local_message_id=m.id '
                'WHERE m.conversation_id=? AND m.id=?',
                variables: [Variable(conversationId), Variable(pendingId)],
              )
              .getSingleOrNull();
    await db
        .into(db.conversationReadCursors)
        .insertOnConflictUpdate(
          ConversationReadCursorsCompanion.insert(
            conversationId: Value(conversationId),
            messageId: id,
            messageCreatedAt: at,
            messageIdentity: Value(
              row?.readNullable<String>('sync_id') ??
                  row?.readNullable<String>('relay_message_id'),
            ),
            pendingMessageId: Value(pendingId),
            pendingIdentity: Value(
              pendingIdentity?.readNullable<String>('identity'),
            ),
          ),
        );
    final identity =
        row?.readNullable<String>('sync_id') ??
        row?.readNullable<String>('relay_message_id');
    if (identity != null) {
      await ConversationPreferencesStore(
        db,
      ).saveReadCursor(conversationId, identity, at);
    }
    final seenRows = await db
        .customSelect(
          'SELECT COALESCE(m.sync_id,b.relay_message_id) AS identity FROM messages m '
          'LEFT JOIN hermes_message_bindings b ON b.local_message_id=m.id '
          'WHERE m.conversation_id=? AND m.created_at=? AND m.id<=?',
          variables: [Variable(conversationId), Variable(at), Variable(id)],
        )
        .get();
    final seen = ConversationPreferencesStore.mergeCursorJson(
      previous?.seenIdentitiesJson,
      jsonEncode({
        for (final seenRow in seenRows)
          if (seenRow.readNullable<String>('identity') case final String key)
            key: at,
      }),
    );
    await (db.update(
      db.conversationReadCursors,
    )..where((r) => r.conversationId.equals(conversationId))).write(
      ConversationReadCursorsCompanion(seenIdentitiesJson: Value(seen)),
    );
    AppLogger.instance.event(
      LogEvents.storageReadCursorRepairOk,
      fields: {
        'count': LogValue.count(1),
        'scope': LogValue.token('exact_read_cursor'),
        'phase': LogValue.token('advanced'),
        'conversationId': LogValue.ref(LogRef.rowId(conversationId)),
      },
    );
  });
}
