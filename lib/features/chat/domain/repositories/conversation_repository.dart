// SPDX-License-Identifier: MIT
import '../../../../core/database/database.dart';

/// Minimal, read-only row feed for UI admission and live metadata.
abstract interface class ConversationRecordReader {
  Stream<Conversation?> watchConversation(int id);
}

/// Repository interface for conversation operations
abstract class ConversationRepository {
  /// Create a new conversation
  Future<Conversation> createConversation({
    required String title,
    String? modelId,
    String? providerId,
    int? projectId,
    bool isAgentic = false,
  });

  /// Get all conversations sorted by updatedAt (bookmarked first)
  Future<List<Conversation>> getAllConversations();

  /// Get a single conversation by ID
  Future<Conversation?> getConversation(int id);

  /// Update conversation
  Future<void> updateConversation(Conversation conversation);

  /// Update just the title
  Future<void> updateTitle(int id, String title);

  /// Update title and emoji
  Future<void> updateTitleAndEmoji(int id, String title, String? emoji);

  /// Set a manual Phosphor icon, or restore automatic ownership with null.
  Future<void> updateIcon(int id, String? icon);

  /// Toggle bookmark status
  Future<void> toggleBookmark(int id);

  /// Update last used model
  Future<void> updateLastModel(int id, String modelId, String providerId);

  /// Update system prompt for conversation
  Future<void> updateSystemPrompt(int id, int? systemPromptId);

  /// Update per-conversation agentic chat settings override JSON.
  Future<void> updateAgentSettings(int id, String? agentSettings);

  /// Persist whether this conversation always runs in Agent Mode.
  Future<void> updateAgenticMode(int id, bool isAgentic);

  /// Delete conversation and all associated messages
  Future<void> deleteConversation(int id);

  /// Delete all conversations and their messages
  Future<void> deleteAllConversations();

  /// Hard-delete every local row across conversations, messages, tool
  /// data, attachments, folders, and the sync queue. Used by the
  /// "Delete Account" flow after the server-side delete has succeeded —
  /// the cloud copy is already gone, so a soft-delete + sync queue
  /// would leak deletes to a non-existent account.
  Future<void> wipeAllLocalData();

  /// Watch all conversations, latest activity first (`ConversationActivity`).
  Stream<List<Conversation>> watchAllConversations();

  /// Watch bookmarked conversations, latest activity first.
  Stream<List<Conversation>> watchBookmarkedConversations();

  /// Search conversations by title
  Future<List<Conversation>> searchConversations(String query);

  /// Update folder for conversation
  Future<void> updateFolder(int id, int? folderId);

  /// Update local project attachment for a conversation.
  ///
  /// Project vaults are local + backup only in v1, so this mutation must not
  /// enqueue cloud sync for the conversation row.
  Future<void> updateProject(int id, int? projectId);

  /// Watch conversations in a specific folder: bookmarks first, then latest
  /// activity.
  Stream<List<Conversation>> watchConversationsByFolder(int folderId);

  /// Watch conversations attached to a specific local project: bookmarks
  /// first, then latest activity.
  /// Bookkeeping is unfiltered; visible project lists opt in to D1 by name.
  Stream<List<Conversation>> watchConversationsByProject(
    int projectId, {
    bool hideEmptyAgentChats = false,
  });

  /// Watch conversations without a folder: bookmarks first, then latest
  /// activity.
  Stream<List<Conversation>> watchConversationsWithoutFolder();

  /// Delete inactive conversations (no recent activity) older than the cutoff
  /// A conversation is inactive if it has no messages and was created before
  /// the cutoff, or its most recent message was created before the cutoff.
  /// Returns the number of conversations deleted
  Future<int> deleteInactiveConversations({
    required DateTime olderThan,
    bool excludeBookmarked = true,
    bool Function()? cleanupIsCurrent,
  });

  /// Count inactive conversations that would be deleted
  Future<int> countInactiveConversations({
    required DateTime olderThan,
    bool excludeBookmarked = true,
  });

  /// Mark a conversation as read (update lastReadAt timestamp)
  Future<void> markAsRead(int id, {DateTime? readThrough});

  /// Count all non-deleted conversations
  Future<int> countConversations();

  /// Count conversations that have been synced (have a syncId)
  /// This helps detect if sync was previously set up on this device
  Future<int> countSyncedConversations();

  /// Hard-wipe all local conversation data (for "cloud wins" sync strategy)
  Future<void> hardWipeAllLocalData();
}
