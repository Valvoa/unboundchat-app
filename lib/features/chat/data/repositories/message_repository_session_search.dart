// SPDX-License-Identifier: MIT
part of 'message_repository_impl.dart';

Future<List<ConversationSearchHit>> _searchConversations(
  MessageRepositoryImpl repository,
  String query, {
  int limit = 10,
  int? currentConversationId,
  Set<int> excludeConversationIds = const {},
  DateTime? after,
  DateTime? before,
  String? sort,
  Set<MessageRole> roles = const {MessageRole.user, MessageRole.assistant},
}) async {
  final db = repository._db;
  final trimmed = query.trim();
  final allowedRoles = roles.intersection({
    MessageRole.user,
    MessageRole.assistant,
  });
  if (trimmed.isEmpty || allowedRoles.isEmpty) return const [];
  final boundedLimit = limit.clamp(1, 10);
  final roleNames = allowedRoles.map((role) => role.name).toList();
  if (roleNames.length == 1) roleNames.add(roleNames.single);
  // Rank within each eligible conversation in SQLite, then apply the requested
  // conversation ordering and limit. A busy/current/excluded chat can never
  // consume the candidate budget. Materialize the FTS score before the window:
  // SQLite's bm25 auxiliary cannot run directly inside a window/aggregate.
  return db.transaction(() async {
    final excluded = {
      ...excludeConversationIds,
      ?currentConversationId,
    }.toList()..sort();
    final order = switch (sort) {
      'newest' =>
        'conversation_created_at DESC, conversation_id DESC, rank ASC, message_id ASC',
      'oldest' =>
        'conversation_created_at ASC, conversation_id ASC, rank ASC, message_id ASC',
      _ => 'rank ASC, conversation_id ASC, message_id ASC',
    };
    final rows = await db
        .customSelect(
          '''
      WITH eligible_hits AS MATERIALIZED (
        SELECT m.id AS message_id, c.id AS conversation_id,
               c.created_at AS conversation_created_at, bm25(messages_fts) AS rank
        FROM messages_fts
        JOIN messages m ON m.id = messages_fts.rowid
        JOIN conversations c ON c.id = m.conversation_id
        WHERE messages_fts MATCH ?
          AND m.is_deleted = 0 AND c.is_deleted = 0
          AND m.role IN (?, ?) AND c.kind = 'local'
          ${excluded.isEmpty ? '' : 'AND c.id NOT IN (${List.filled(excluded.length, '?').join(',')})'}
          ${after == null ? '' : 'AND c.created_at >= ?'}
          ${before == null ? '' : 'AND c.created_at < ?'}
          AND CASE WHEN json_valid(c.agent_settings)
            THEN COALESCE(json_extract(c.agent_settings, '\$.privateChat'), 0)
            ELSE 0 END != 1
      ), conversation_hits AS (
        SELECT *, ROW_NUMBER() OVER (
          PARTITION BY conversation_id ORDER BY rank ASC, message_id ASC
        ) AS hit_number FROM eligible_hits
      )
      SELECT message_id, conversation_id, rank FROM conversation_hits
      WHERE hit_number = 1 ORDER BY $order LIMIT ?
      ''',
          variables: [
            Variable.withString(MessageRepositoryImpl._ftsMatchQuery(trimmed)),
            for (final role in roleNames) Variable.withString(role),
            for (final id in excluded) Variable.withInt(id),
            if (after != null) Variable.withDateTime(after),
            if (before != null) Variable.withDateTime(before),
            Variable.withInt(boundedLimit),
          ],
        )
        .get();
    if (rows.isEmpty) return const <ConversationSearchHit>[];
    final conversations =
        await (db.select(db.conversations)..where(
              (t) => t.id.isIn(
                rows.map((row) => row.read<int>('conversation_id')),
              ),
            ))
            .get();
    final messages =
        await (db.select(db.messages)..where(
              (t) => t.id.isIn(rows.map((row) => row.read<int>('message_id'))),
            ))
            .get();
    final byConversation = {
      for (final conversation in conversations) conversation.id: conversation,
    };
    final byMessage = {for (final message in messages) message.id: message};
    return [
      for (final row in rows)
        if (byConversation[row.read<int>('conversation_id')]
            case final conversation?)
          if (byMessage[row.read<int>('message_id')] case final message?)
            ConversationSearchHit(
              conversation: conversation,
              message: message,
              rank: row.read<double>('rank'),
            ),
    ];
  });
}
