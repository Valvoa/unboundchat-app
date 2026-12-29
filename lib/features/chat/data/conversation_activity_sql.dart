// SPDX-License-Identifier: MIT
/// `ConversationActivity` in SQL, over a `conversations` row aliased `c`.
///
/// The newest live message is one seek on `idx_messages_conversation`
/// (`conversation_id, created_at` over live rows). That index is partial:
/// SQLite uses it only where the query itself states `is_deleted = 0`, so
/// that literal stays in the subquery. Tests pin the query plans.
library;

/// A local chat's activity: its newest live message, else its creation.
const localConversationActivitySql = '''
COALESCE(
  (SELECT m.created_at FROM messages m
   WHERE m.conversation_id = c.id AND m.is_deleted = 0
   ORDER BY m.created_at DESC LIMIT 1),
  c.created_at)''';

/// The activity of a chat of either kind; Hermes channels keep `updated_at`.
const conversationActivitySql =
    "CASE WHEN c.kind = 'local' THEN $localConversationActivitySql "
    'ELSE c.updated_at END';
