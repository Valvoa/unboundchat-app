// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';

// ============ DB-inserted builders ============

/// Insert a conversation into the database and return the full row.
Future<Conversation> insertTestConversation(
  AppDatabase db, {
  String title = 'Test Conversation',
  String? emoji,
  String? modelId,
  String? providerId,
  int? folderId,
  bool isBookmarked = false,
  String? syncId,
  bool isDeleted = false,
  bool isAgentic = false,
  DateTime? updatedAt,
}) async {
  final id = await db
      .into(db.conversations)
      .insert(
        ConversationsCompanion.insert(
          title: title,
          emoji: Value(emoji),
          modelId: Value(modelId),
          providerId: Value(providerId),
          folderId: Value(folderId),
          isBookmarked: Value(isBookmarked),
          syncId: Value(syncId),
          isDeleted: Value(isDeleted),
          isAgentic: Value(isAgentic),
          updatedAt: updatedAt == null
              ? const Value.absent()
              : Value(updatedAt),
        ),
      );
  return (db.select(
    db.conversations,
  )..where((t) => t.id.equals(id))).getSingle();
}

/// Insert a message into the database and return the full row.
Future<Message> insertTestMessage(
  AppDatabase db, {
  required int conversationId,
  String content = 'Test message',
  MessageRole role = MessageRole.user,
  MessageStatus status = MessageStatus.sent,
  String? modelId,
  String? syncId,
  String? requestMetadata,
  bool isDeleted = false,
}) async {
  final id = await db
      .into(db.messages)
      .insert(
        MessagesCompanion.insert(
          conversationId: conversationId,
          content: content,
          role: role,
          status: status,
          modelId: Value(modelId),
          syncId: Value(syncId),
          requestMetadata: Value(requestMetadata),
          isDeleted: Value(isDeleted),
        ),
      );
  return (db.select(db.messages)..where((t) => t.id.equals(id))).getSingle();
}

/// Insert a folder into the database and return the full row.
Future<Folder> insertTestFolder(
  AppDatabase db, {
  String name = 'Test Folder',
  String? icon,
  String? syncId,
  bool isDeleted = false,
}) async {
  final id = await db
      .into(db.folders)
      .insert(
        FoldersCompanion.insert(
          name: name,
          icon: Value(icon),
          syncId: Value(syncId),
          isDeleted: Value(isDeleted),
        ),
      );
  return (db.select(db.folders)..where((t) => t.id.equals(id))).getSingle();
}

/// Insert a project into the database and return the full row.
Future<Project> insertTestProject(
  AppDatabase db, {
  String name = 'Test Project',
  String? description,
  String? icon,
  String? syncId,
  bool isDeleted = false,
}) async {
  final now = DateTime.now();
  final id = await db
      .into(db.projects)
      .insert(
        ProjectsCompanion.insert(
          name: name,
          description: Value(description),
          icon: Value(icon),
          syncId: Value(syncId),
          isDeleted: Value(isDeleted),
          createdAt: Value(now),
          updatedAt: Value(now),
        ),
      );
  return (db.select(db.projects)..where((t) => t.id.equals(id))).getSingle();
}

/// Insert a sync queue item into the database and return the full row.
Future<SyncQueueData> insertTestSyncQueueItem(
  AppDatabase db, {
  String entityType = 'message',
  int entityId = 1,
  String? syncId,
  SyncOperation operation = SyncOperation.create,
  int retryCount = 0,
  DateTime? lastAttempt,
  String? errorMessage,
  int? baseRevision,
  bool hasAttemptedWrite = false,
}) async {
  final id = await db
      .into(db.syncQueue)
      .insert(
        SyncQueueCompanion.insert(
          entityType: entityType,
          entityId: entityId,
          syncId: Value(syncId),
          operation: operation,
          retryCount: Value(retryCount),
          lastAttempt: Value(lastAttempt),
          errorMessage: Value(errorMessage),
          baseRevision: Value(baseRevision),
          hasAttemptedWrite: Value(hasAttemptedWrite),
        ),
      );
  return (db.select(db.syncQueue)..where((t) => t.id.equals(id))).getSingle();
}

/// Insert a tool data record into the database and return the full row.
Future<ToolDataData> insertTestToolData(
  AppDatabase db, {
  required int conversationId,
  String category = 'note',
  String data = '{"key": "value"}',
  String? tags,
  String? syncId,
  bool isDeleted = false,
}) async {
  final id = await db
      .into(db.toolData)
      .insert(
        ToolDataCompanion.insert(
          conversationId: conversationId,
          category: category,
          data: data,
          tags: Value(tags),
          syncId: Value(syncId),
          isDeleted: Value(isDeleted),
        ),
      );
  return (db.select(db.toolData)..where((t) => t.id.equals(id))).getSingle();
}

/// Insert a system prompt into the database and return the full row.
Future<SystemPrompt> insertTestSystemPrompt(
  AppDatabase db, {
  required String name,
  String content = 'Test prompt content',
  String? icon,
  bool isDefault = false,
  bool isBuiltIn = false,
}) async {
  final id = await db
      .into(db.systemPrompts)
      .insert(
        SystemPromptsCompanion.insert(
          name: name,
          content: content,
          icon: Value(icon),
          isDefault: Value(isDefault),
          isBuiltIn: Value(isBuiltIn),
        ),
      );
  return (db.select(
    db.systemPrompts,
  )..where((t) => t.id.equals(id))).getSingle();
}

// ============ In-memory model constructors (no DB needed) ============

/// Build a Message instance in memory for encryption tests.
Message buildTestMessage({
  int id = 1,
  int conversationId = 1,
  String content = 'Test message',
  String? thinkingContent,
  MessageRole role = MessageRole.user,
  MessageStatus status = MessageStatus.sent,
  DateTime? createdAt,
  String? modelId,
  int? tokenCount,
  int? promptTokens,
  int? completionTokens,
  String? generationId,
  double? cost,
  String? requestMetadata,
  bool webSearchUsed = false,
  double? searchCost,
  String? toolCalls,
  String? toolCallId,
}) {
  return Message(
    id: id,
    conversationId: conversationId,
    content: content,
    thinkingContent: thinkingContent,
    role: role,
    status: status,
    createdAt: createdAt ?? DateTime(2025, 1, 15, 10, 30),
    modelId: modelId,
    tokenCount: tokenCount,
    promptTokens: promptTokens,
    completionTokens: completionTokens,
    generationId: generationId,
    cost: cost,
    requestMetadata: requestMetadata,
    webSearchUsed: webSearchUsed,
    searchCost: searchCost,
    toolCalls: toolCalls,
    toolCallId: toolCallId,
    localRevision: 0,
    pendingSync: false,
    isDeleted: false,
  );
}

/// Build a Conversation instance in memory for encryption tests.
Conversation buildTestConversation({
  int id = 1,
  String title = 'Test Conversation',
  String? emoji,
  DateTime? createdAt,
  DateTime? updatedAt,
  DateTime? lastReadAt,
  bool isBookmarked = false,
  String? modelId,
  String? providerId,
  bool isAgentic = false,
}) {
  final now = DateTime(2025, 1, 15, 10, 30);
  return Conversation(
    id: id,
    title: title,
    kind: ConversationKind.local,
    emoji: emoji,
    createdAt: createdAt ?? now,
    updatedAt: updatedAt ?? now,
    lastReadAt: lastReadAt,
    isBookmarked: isBookmarked,
    modelId: modelId,
    providerId: providerId,
    isAgentic: isAgentic,
    localRevision: 0,
    pendingSync: false,
    isDeleted: false,
  );
}

/// Build a Folder instance in memory for encryption tests.
Folder buildTestFolder({
  int id = 1,
  String name = 'Test Folder',
  String? icon,
  DateTime? createdAt,
  DateTime? updatedAt,
}) {
  final now = DateTime(2025, 1, 15, 10, 30);
  return Folder(
    id: id,
    name: name,
    icon: icon,
    createdAt: createdAt ?? now,
    updatedAt: updatedAt ?? now,
    localRevision: 0,
    pendingSync: false,
    isDeleted: false,
  );
}

/// Build a Project instance in memory for widget tests.
Project buildTestProject({
  int id = 1,
  String name = 'Test Project',
  String? description,
  String? icon,
  DateTime? createdAt,
  DateTime? updatedAt,
  DateTime? lastOpenedAt,
  String? syncId,
}) {
  final now = DateTime(2025, 1, 15, 10, 30);
  return Project(
    id: id,
    name: name,
    description: description,
    icon: icon,
    createdAt: createdAt ?? now,
    updatedAt: updatedAt ?? now,
    lastOpenedAt: lastOpenedAt,
    syncId: syncId,
    localRevision: 0,
    pendingSync: false,
    isDeleted: false,
  );
}

/// Build a ToolDataData instance in memory for encryption tests.
ToolDataData buildTestToolData({
  int id = 1,
  int conversationId = 1,
  String category = 'note',
  String data = '{"key": "value"}',
  String? tags,
  DateTime? createdAt,
  DateTime? updatedAt,
}) {
  final now = DateTime(2025, 1, 15, 10, 30);
  return ToolDataData(
    id: id,
    conversationId: conversationId,
    category: category,
    data: data,
    tags: tags,
    createdAt: createdAt ?? now,
    updatedAt: updatedAt ?? now,
    localRevision: 0,
    pendingSync: false,
    isDeleted: false,
  );
}

/// Build a Citation instance in memory for encryption tests.
Citation buildTestCitation({
  int id = 1,
  int messageId = 1,
  String url = 'https://example.com',
  String? title,
  String? snippet,
  int? startIndex,
  int? endIndex,
  int? citationIndex,
  DateTime? createdAt,
}) {
  return Citation(
    id: id,
    messageId: messageId,
    url: url,
    title: title,
    snippet: snippet,
    startIndex: startIndex,
    endIndex: endIndex,
    citationIndex: citationIndex,
    createdAt: createdAt ?? DateTime(2025, 1, 15, 10, 30),
  );
}
