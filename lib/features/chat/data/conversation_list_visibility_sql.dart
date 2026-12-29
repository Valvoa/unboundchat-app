// SPDX-License-Identifier: MIT
/// D1 visibility for a conversation aliased as `c`: agent chats need at least
/// one live message, including system and tool messages. Bookkeeping omits it.
const visibleConversationSql = """(c.kind != 'hermesRelay' OR EXISTS (
    SELECT 1 FROM messages agent_message
    WHERE agent_message.conversation_id=c.id AND agent_message.is_deleted=0
  ))""";
