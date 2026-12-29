// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart' show listEquals;

import '../../../../core/errors/exceptions.dart';
import '../../../../core/performance/ui_work_context.dart';
import '../conversation_store_watch.dart';
import 'package:drift/native.dart' show SqliteException;
import 'package:path/path.dart' as p;

import '../../../../core/database/cascade_delete.dart';
import '../../../../core/database/database.dart';
import '../../../../core/database/tables.dart';
import '../../../../core/utils/log_ref.dart';
import '../../../workspace/data/workspace_storage_paths.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/sync/sync_log.dart';
import '../../../../services/sync/sync_queue_manager.dart';
import '../../domain/repositories/message_repository.dart';
import '../../domain/agent_message_metadata.dart';
import '../../domain/ui_blocks/ui_block_state.dart';

part 'message_repository_session_search.dart';
part 'message_repository_substring_search.dart';
part 'message_repository_attachment_cleanup.dart';
part 'message_repository_watch.dart';

/// Drift-backed implementation of [MessageRepository].
///
/// Owns the `Messages` table CRUD path. Like
/// [ConversationRepositoryImpl] this enqueues mutations into the
/// [SyncQueueManager] when one is wired in, so writes propagate through
/// the push pipeline (see `docs/sync_protocol.md`). The sync queue is
/// optional so tests and one-shot scripts can run without sync.
class MessageRepositoryImpl implements MessageRepository {
  final AppDatabase _db;
  final SyncQueueManager? _syncQueueManager;
  final Future<WorkspaceStoragePaths> Function()? _workspaceStorage;

  MessageRepositoryImpl(
    this._db, [
    this._syncQueueManager,
    this._workspaceStorage,
  ]);

  @override
  Future<Message?> createMessage({
    required int conversationId,
    required String content,
    required MessageRole role,
    MessageStatus status = MessageStatus.sent,
    String? modelId,
    int? tokenCount,
  }) async {
    return _db.transaction(() async {
      final shouldSync = status != MessageStatus.streaming;
      final row = await _insertIfConversationExists(
        conversationId: conversationId,
        companion: MessagesCompanion.insert(
          conversationId: conversationId,
          content: content,
          role: role,
          status: status,
          modelId: Value(modelId),
          tokenCount: Value(tokenCount),
          pendingSync: Value(shouldSync),
          localRevision: Value(shouldSync ? 1 : 0),
        ),
      );
      if (row == null) return null;
      final id = row.id;

      Conversation? conversation;
      if (shouldSync) {
        conversation = await (_db.select(
          _db.conversations,
        )..where((t) => t.id.equals(conversationId))).getSingleOrNull();
        if (conversation != null) {
          final updated =
              await (_db.update(_db.conversations)
                    ..where((t) => t.id.equals(conversationId))
                    ..where(
                      (t) =>
                          t.localRevision.equals(conversation!.localRevision),
                    ))
                  .write(
                    ConversationsCompanion(
                      updatedAt: Value(DateTime.now()),
                      pendingSync: const Value(true),
                      localRevision: Value(conversation.localRevision + 1),
                    ),
                  );
          if (updated != 1) {
            throw StateError(
              'Conversation $conversationId changed during message creation',
            );
          }
        }
      }

      // Queue completed messages for sync. Streaming assistant placeholders stay
      // local-only until their final content is persisted.
      if (shouldSync && _syncQueueManager != null) {
        await _syncQueueManager.enqueue(
          entityType: 'message',
          entityId: id,
          operation: SyncOperation.create,
          skipIfExists: true,
        );
        // Also queue the conversation update
        if (conversation != null) {
          await _syncQueueManager.enqueue(
            entityType: 'conversation',
            entityId: conversationId,
            syncId: conversation.syncId,
            operation: conversation.syncId != null
                ? SyncOperation.update
                : SyncOperation.create,
            skipIfExists: true,
          );
        }
      }

      return row;
    });
  }

  Future<Message?> _insertIfConversationExists({
    required int conversationId,
    required MessagesCompanion companion,
  }) async {
    final message = await _db.transaction<Message?>(() async {
      final conversation = await (_db.select(
        _db.conversations,
      )..where((t) => t.id.equals(conversationId))).getSingleOrNull();
      if (conversation == null || conversation.isDeleted) return null;

      try {
        final id = await _db.into(_db.messages).insert(companion);
        return (_db.select(
          _db.messages,
        )..where((t) => t.id.equals(id))).getSingle();
      } catch (error) {
        // SQLITE_CONSTRAINT_FOREIGNKEY. The transaction's existence check is
        // deterministic; this remains a backstop for external/native writers.
        final cause = SyncLog.unwrapCause(error);
        if (cause is SqliteException && cause.extendedResultCode == 787) {
          return null;
        }
        rethrow;
      }
    });

    if (message == null) {
      AppLogger.instance.event(
        LogEvents.chatMessagePersistenceBlocked,
        fields: {
          'phase': LogValue.token('insert'),
          'conversationId': LogValue.ref(LogRef.rowId(conversationId)),
          'errorCode': LogValue.errorCode(AppErrorCode.agentRunCancelled),
          'errorRuntimeType': LogValue.errorType(null),
        },
      );
    }
    return message;
  }

  @override
  Future<List<Message>> getMessages(int conversationId) async {
    final query = _db.select(_db.messages)
      ..where((t) => t.isDeleted.equals(false)) // Filter out soft-deleted
      ..where((t) => t.conversationId.equals(conversationId))
      ..orderBy([
        (t) => OrderingTerm.asc(t.createdAt),
        (t) => OrderingTerm.asc(t.id),
      ]);

    return query.get();
  }

  @override
  Future<List<Message>> getMessagesPaginated(
    int conversationId, {
    int limit = 50,
    MessagePageCursor? before,
  }) async {
    var query = _db.select(_db.messages)
      ..where((t) => t.isDeleted.equals(false))
      ..where((t) => t.conversationId.equals(conversationId));

    if (before != null) {
      query = query
        ..where(
          (t) =>
              t.createdAt.isSmallerThanValue(before.createdAt) |
              (t.createdAt.equals(before.createdAt) &
                  t.id.isSmallerThanValue(before.id)),
        );
    }

    // Fetch newest-first, using id as a stable tie-breaker, then return the
    // page in chronological order.
    query = query
      ..orderBy([
        (t) => OrderingTerm.desc(t.createdAt),
        (t) => OrderingTerm.desc(t.id),
      ])
      ..limit(limit);

    final results = await query.get();
    // Reverse to get chronological order (oldest first)
    return results.reversed.toList();
  }

  @override
  Future<int> getMessageCount(int conversationId) async {
    final count =
        await (_db.selectOnly(_db.messages)
              ..addColumns([_db.messages.id.count()])
              ..where(_db.messages.conversationId.equals(conversationId))
              ..where(_db.messages.isDeleted.equals(false)))
            .map((row) => row.read(_db.messages.id.count()))
            .getSingle();
    return count ?? 0;
  }

  @override
  Future<Message?> getMessage(int id) async {
    final query = _db.select(_db.messages)..where((t) => t.id.equals(id));

    return query.getSingleOrNull();
  }

  Future<bool> _updateMessageFields(int id, MessagesCompanion fields) {
    return _db.transaction(() async {
      final message = await getMessage(id);
      if (message == null || message.isDeleted) return false;

      final shouldSync = message.status != MessageStatus.streaming;
      final updated =
          await (_db.update(_db.messages)
                ..where((t) => t.id.equals(id))
                ..where((t) => t.localRevision.equals(message.localRevision)))
              .write(
                shouldSync
                    ? fields.copyWith(
                        pendingSync: const Value(true),
                        localRevision: Value(message.localRevision + 1),
                      )
                    : fields,
              );
      if (updated == 0 || !shouldSync || _syncQueueManager == null) {
        return updated > 0;
      }

      await _syncQueueManager.enqueueMessage(
        messageId: id,
        syncId: message.syncId,
        operation: message.syncId == null
            ? SyncOperation.create
            : SyncOperation.update,
      );
      return true;
    });
  }

  @override
  Future<bool> updateStatus(int id, MessageStatus status) {
    return _db.transaction(() async {
      final message = await getMessage(id);
      if (message == null) return false;

      // Streaming mutations remain local until completion. The sent
      // transition is the one syncable mutation and therefore consumes one
      // local revision.
      final shouldSync = status == MessageStatus.sent;
      final updated =
          await (_db.update(_db.messages)
                ..where((t) => t.id.equals(id))
                ..where((t) => t.localRevision.equals(message.localRevision)))
              .write(
                MessagesCompanion(
                  status: Value(status),
                  pendingSync: shouldSync
                      ? const Value(true)
                      : const Value.absent(),
                  localRevision: shouldSync
                      ? Value(message.localRevision + 1)
                      : const Value.absent(),
                ),
              );
      if (updated == 0 || !shouldSync || _syncQueueManager == null) {
        return updated > 0;
      }

      await _syncQueueManager.enqueue(
        entityType: 'message',
        entityId: id,
        syncId: message.syncId,
        operation: message.syncId != null
            ? SyncOperation.update
            : SyncOperation.create,
        skipIfExists: true,
      );
      return true;
    });
  }

  @override
  Future<bool> updateContent(int id, String content) {
    return _db.transaction(() async {
      final message = await getMessage(id);
      if (message == null || message.isDeleted) return false;
      // Terminal paths can verify the same snapshot more than once.
      if (message.status == MessageStatus.streaming &&
          message.content == content) {
        return true;
      }
      return _updateMessageFields(
        id,
        MessagesCompanion(content: Value(content)),
      );
    });
  }

  @override
  Future<bool> updateStreamingContent(int id, String content) async {
    final updated =
        await (_db.update(_db.messages)
              ..where((t) => t.id.equals(id))
              ..where((t) => t.isDeleted.equals(false))
              ..where((t) => t.status.equalsValue(MessageStatus.streaming)))
            .write(MessagesCompanion(content: Value(content)));
    if (updated > 0) return true;
    return updateContent(id, content);
  }

  @override
  Future<StreamingContentAppendResult> appendStreamingContent(
    int id,
    String suffix,
    int expectedBytes,
  ) async {
    final updated = await _db.customUpdate(
      'UPDATE messages SET content = content || ? '
      'WHERE id = ? AND is_deleted = 0 AND status = ? '
      'AND length(CAST(content AS BLOB)) = ?',
      variables: [
        Variable<String>(suffix),
        Variable<int>(id),
        Variable<String>(MessageStatus.streaming.name),
        Variable<int>(expectedBytes),
      ],
      updates: {_db.messages},
    );
    if (updated == 1) return StreamingContentAppendResult.appended;
    final row =
        await (_db.select(_db.messages)
              ..where((t) => t.id.equals(id))
              ..where((t) => t.isDeleted.equals(false)))
            .getSingleOrNull();
    return row == null
        ? StreamingContentAppendResult.missing
        : StreamingContentAppendResult.mismatch;
  }

  @override
  Future<Message?> prepareUserMessageForResend({
    required int conversationId,
    required int userMessageId,
    required String content,
    required int tokenCount,
  }) async {
    return _db.transaction(() async {
      final activeMessages =
          await (_db.select(_db.messages)
                ..where((t) => t.conversationId.equals(conversationId))
                ..where((t) => t.isDeleted.equals(false))
                ..orderBy([
                  (t) => OrderingTerm.asc(t.createdAt),
                  (t) => OrderingTerm.asc(t.id),
                ]))
              .get();
      final targetIndex = activeMessages.indexWhere(
        (message) => message.id == userMessageId,
      );
      if (targetIndex < 0) return null;

      final target = activeMessages[targetIndex];
      if (target.role != MessageRole.user) return null;

      final updated =
          await (_db.update(_db.messages)
                ..where((t) => t.id.equals(userMessageId))
                ..where((t) => t.localRevision.equals(target.localRevision)))
              .write(
                MessagesCompanion(
                  content: Value(content),
                  tokenCount: Value(tokenCount),
                  status: const Value(MessageStatus.sent),
                  pendingSync: const Value(true),
                  localRevision: Value(target.localRevision + 1),
                ),
              );
      if (updated == 0) return null;
      if (updated != 1) {
        throw StateError('Message $userMessageId changed during resend');
      }

      final now = DateTime.now();
      final conversation = await (_db.select(
        _db.conversations,
      )..where((t) => t.id.equals(conversationId))).getSingleOrNull();
      if (conversation != null) {
        final conversationUpdated =
            await (_db.update(_db.conversations)
                  ..where((t) => t.id.equals(conversationId))
                  ..where(
                    (t) => t.localRevision.equals(conversation.localRevision),
                  ))
                .write(
                  ConversationsCompanion(
                    updatedAt: Value(now),
                    pendingSync: const Value(true),
                    localRevision: Value(conversation.localRevision + 1),
                  ),
                );
        if (conversationUpdated != 1) {
          throw StateError(
            'Conversation $conversationId changed during message resend',
          );
        }
      }

      final syncQueueManager = _syncQueueManager;
      if (syncQueueManager != null) {
        await syncQueueManager.enqueue(
          entityType: 'message',
          entityId: target.id,
          syncId: target.syncId,
          operation: target.syncId == null
              ? SyncOperation.create
              : SyncOperation.update,
          skipIfExists: true,
        );

        if (conversation != null) {
          await syncQueueManager.enqueue(
            entityType: 'conversation',
            entityId: conversationId,
            syncId: conversation.syncId,
            operation: conversation.syncId == null
                ? SyncOperation.create
                : SyncOperation.update,
            skipIfExists: true,
          );
        }
      }

      return (_db.select(
        _db.messages,
      )..where((t) => t.id.equals(userMessageId))).getSingleOrNull();
    });
  }

  @override
  Future<bool> commitUserMessageResend({
    required int conversationId,
    required int userMessageId,
    required int assistantMessageId,
  }) async {
    final attachmentPaths = <String>{};
    final committed = await _db.transaction(() async {
      final activeMessages =
          await (_db.select(_db.messages)
                ..where((t) => t.conversationId.equals(conversationId))
                ..where((t) => t.isDeleted.equals(false))
                ..orderBy([
                  (t) => OrderingTerm.asc(t.createdAt),
                  (t) => OrderingTerm.asc(t.id),
                ]))
              .get();
      final targetIndex = activeMessages.indexWhere(
        (message) => message.id == userMessageId,
      );
      final placeholderIndex = activeMessages.indexWhere(
        (message) => message.id == assistantMessageId,
      );
      if (targetIndex < 0 || placeholderIndex <= targetIndex) return false;
      if (activeMessages[targetIndex].role != MessageRole.user ||
          activeMessages[placeholderIndex].role != MessageRole.assistant) {
        return false;
      }

      final suffix = activeMessages.sublist(targetIndex + 1, placeholderIndex);
      for (final message in suffix) {
        await _removeMessage(message, attachmentPaths, userDelete: false);
      }
      return true;
    });
    if (committed) await _deleteAttachmentFiles(attachmentPaths);
    return committed;
  }

  /// Removes one message for a resend suffix or a [deleteMessage] call.
  ///
  /// [userDelete] is true for every [deleteMessage] call. That includes
  /// placeholder cleanup, which calls the same [deleteMessage]: today it
  /// writes no tombstone, because a local chat has no agent binding, but a
  /// future agent placeholder removed this way would write one.
  ///
  /// Returns the number of agent-message tombstones the delete wrote.
  /// A soft delete keeps its agent binding, so it never needs one.
  Future<int> _removeMessage(
    Message message,
    Set<String> attachmentPaths, {
    required bool userDelete,
  }) async {
    final syncQueueManager = _syncQueueManager;
    final deletePlan = await syncQueueManager?.prepareDeleteForEntity(
      entityType: 'message',
      entityId: message.id,
      localSyncId: message.syncId,
    );
    if (syncQueueManager == null || deletePlan!.hardDelete) {
      return _deleteLocalMessage(
        message.id,
        attachmentPaths,
        userDelete: userDelete,
      );
    }
    await _deleteMessageChildren(message.id, attachmentPaths);
    final updated =
        await (_db.update(_db.messages)
              ..where((t) => t.id.equals(message.id))
              ..where((t) => t.localRevision.equals(message.localRevision)))
            .write(
              MessagesCompanion(
                syncId: Value(deletePlan.syncId),
                isDeleted: const Value(true),
                uiBlockState: const Value(null),
                pendingSync: const Value(true),
                localRevision: Value(message.localRevision + 1),
              ),
            );
    if (updated != 1) {
      throw StateError('Message ${message.id} changed during deletion');
    }
    await syncQueueManager.enqueueMessage(
      messageId: message.id,
      syncId: deletePlan.syncId,
      operation: SyncOperation.delete,
    );
    return 0;
  }

  Future<void> _deleteMessageChildren(
    int id,
    Set<String> attachmentPaths,
  ) async {
    await _collectAttachmentPaths(id, attachmentPaths);
    await (_db.delete(
      _db.attachments,
    )..where((t) => t.messageId.equals(id))).go();
    await (_db.delete(
      _db.citations,
    )..where((t) => t.messageId.equals(id))).go();
    await (_db.delete(
      _db.searchImages,
    )..where((t) => t.messageId.equals(id))).go();
  }

  Future<void> _collectAttachmentPaths(
    int id,
    Set<String> attachmentPaths,
  ) async {
    final attachments = await (_db.select(
      _db.attachments,
    )..where((t) => t.messageId.equals(id))).get();
    for (final attachment in attachments) {
      attachmentPaths.add(attachment.filePath);
      final thumbnailPath = attachment.thumbnailPath;
      if (thumbnailPath != null) attachmentPaths.add(thumbnailPath);
    }
  }

  Future<void> _deleteAttachmentFiles(Set<String> attachmentPaths) =>
      _deleteRepositoryAttachmentFiles(this, attachmentPaths);

  Future<int> _deleteLocalMessage(
    int id,
    Set<String> attachmentPaths, {
    required bool userDelete,
  }) async {
    await _collectAttachmentPaths(id, attachmentPaths);
    return _db.deleteMessageCascade(id, tombstoneAgentMessages: userDelete);
  }

  @override
  Future<bool> completeStreamingMessage(int id, String content) async {
    return _db.transaction(() async {
      final message = await getMessage(id);
      if (message == null || message.isDeleted) return false;

      if (message.content == content) {
        return _completeMatchingStreamingMessage(message);
      }

      final updated =
          await (_db.update(_db.messages)
                ..where((t) => t.id.equals(id))
                ..where((t) => t.localRevision.equals(message.localRevision)))
              .write(
                MessagesCompanion(
                  content: Value(content),
                  status: const Value(MessageStatus.sent),
                  pendingSync: const Value(true),
                  localRevision: Value(message.localRevision + 1),
                ),
              );
      if (updated == 0) return false;
      if (_syncQueueManager == null) return true;

      await _syncQueueManager.enqueue(
        entityType: 'message',
        entityId: id,
        syncId: message.syncId,
        operation: message.syncId != null
            ? SyncOperation.update
            : SyncOperation.create,
        skipIfExists: true,
      );
      return true;
    });
  }

  Future<bool> _completeMatchingStreamingMessage(Message message) async {
    final updated =
        await (_db.update(_db.messages)
              ..where((t) => t.id.equals(message.id))
              ..where((t) => t.isDeleted.equals(false))
              ..where((t) => t.localRevision.equals(message.localRevision)))
            .write(
              MessagesCompanion(
                status: const Value(MessageStatus.sent),
                pendingSync: const Value(true),
                localRevision: Value(message.localRevision + 1),
              ),
            );
    if (updated == 0) return false;
    if (_syncQueueManager == null) return true;
    await _syncQueueManager.enqueue(
      entityType: 'message',
      entityId: message.id,
      syncId: message.syncId,
      operation: message.syncId != null
          ? SyncOperation.update
          : SyncOperation.create,
      skipIfExists: true,
    );
    return true;
  }

  @override
  Future<int> reconcileInterruptedStreamingMessages() {
    return _db.transaction(() async {
      final interrupted =
          await (_db.select(_db.messages)
                ..where((t) => t.isDeleted.equals(false))
                ..where((t) => t.status.equalsValue(MessageStatus.streaming)))
              .get();
      var reconciled = 0;
      for (final message in interrupted) {
        final updated =
            await (_db.update(_db.messages)
                  ..where((t) => t.id.equals(message.id))
                  ..where((t) => t.status.equalsValue(MessageStatus.streaming))
                  ..where((t) => t.localRevision.equals(message.localRevision)))
                .write(
                  MessagesCompanion(
                    status: const Value(MessageStatus.interrupted),
                    pendingSync: const Value(true),
                    localRevision: Value(message.localRevision + 1),
                  ),
                );
        if (updated != 1) continue;
        reconciled++;
        await _syncQueueManager?.enqueueMessage(
          messageId: message.id,
          syncId: message.syncId,
          operation: message.syncId == null
              ? SyncOperation.create
              : SyncOperation.update,
        );
      }
      return reconciled;
    });
  }

  @override
  Future<void> updateTokenCount(int id, int tokenCount) async {
    await _updateMessageFields(
      id,
      MessagesCompanion(tokenCount: Value(tokenCount)),
    );
  }

  @override
  Future<void> updateTokenUsage(
    int id, {
    int? promptTokens,
    int? completionTokens,
  }) async {
    await _updateMessageFields(
      id,
      MessagesCompanion(
        promptTokens: Value(promptTokens),
        completionTokens: Value(completionTokens),
      ),
    );
  }

  @override
  Future<bool> updateThinkingContent(int id, String thinkingContent) {
    return _updateMessageFields(
      id,
      MessagesCompanion(thinkingContent: Value(thinkingContent)),
    );
  }

  @override
  Future<void> updateGenerationId(int id, String generationId) async {
    await _updateMessageFields(
      id,
      MessagesCompanion(generationId: Value(generationId)),
    );
  }

  @override
  Future<void> updateCost(int id, double cost) async {
    await _updateMessageFields(id, MessagesCompanion(cost: Value(cost)));
  }

  @override
  Future<bool> incrementCost(int id, double amount) {
    return _db.transaction(() async {
      final message = await getMessage(id);
      if (message == null || message.isDeleted) return false;

      final shouldSync = message.status != MessageStatus.streaming;
      final updated = await _db.customUpdate(
        shouldSync
            ? 'UPDATE messages '
                  'SET cost = COALESCE(cost, 0.0) + ?, '
                  'pending_sync = 1, '
                  'local_revision = local_revision + 1 '
                  'WHERE id = ? AND is_deleted = 0'
            : 'UPDATE messages '
                  'SET cost = COALESCE(cost, 0.0) + ? '
                  'WHERE id = ? AND is_deleted = 0',
        variables: [Variable<double>(amount), Variable<int>(id)],
        updates: {_db.messages},
      );
      if (updated == 0 || !shouldSync || _syncQueueManager == null) {
        return updated > 0;
      }

      await _syncQueueManager.enqueueMessage(
        messageId: id,
        syncId: message.syncId,
        operation: message.syncId == null
            ? SyncOperation.create
            : SyncOperation.update,
      );
      return true;
    });
  }

  @override
  Future<bool> holdAgentCost(int id, String generationId, double? amount) =>
      _writeAgentCostReceipt(id, generationId, heldAmount: amount);

  @override
  Future<bool> settleAgentCost(int id, String generationId, double amount) =>
      _writeAgentCostReceipt(id, generationId, settledAmount: amount);

  Future<bool> _writeAgentCostReceipt(
    int id,
    String generationId, {
    double? heldAmount,
    double? settledAmount,
  }) {
    if (generationId.isEmpty ||
        (heldAmount != null && (!heldAmount.isFinite || heldAmount < 0)) ||
        (settledAmount != null &&
            (!settledAmount.isFinite || settledAmount < 0))) {
      throw ArgumentError('Invalid agent cost contribution');
    }
    return _db.transaction(() async {
      final message = await getMessage(id);
      if (message == null || message.isDeleted) return false;
      final metadata = message.requestMetadata == null
          ? <String, dynamic>{}
          : Map<String, dynamic>.from(
              jsonDecode(message.requestMetadata!) as Map,
            );
      final previous = AgentMessageCostReceipt.fromMetadata(
        message.requestMetadata,
      );
      if (metadata.containsKey(AgentMessageCostReceipt.metadataKey) &&
          previous == null) {
        throw const FormatException('Invalid agent cost receipt');
      }
      final receipt =
          previous ?? AgentMessageCostReceipt(legacyCost: message.cost);
      if (receipt.settled.containsKey(generationId)) return true;
      if (settledAmount == null && receipt.held.containsKey(generationId)) {
        return true;
      }
      final settled = Map<String, double>.from(receipt.settled);
      final held = Map<String, double?>.from(receipt.held);
      if (settledAmount == null) {
        held[generationId] = heldAmount;
      } else {
        held.remove(generationId);
        settled[generationId] = settledAmount;
      }
      final updatedReceipt = AgentMessageCostReceipt(
        settled: settled,
        held: held,
        legacyCost: receipt.legacyCost,
      );
      metadata[AgentMessageCostReceipt.metadataKey] = updatedReceipt.toJson();
      final shouldSync = message.status != MessageStatus.streaming;
      final updated =
          await (_db.update(_db.messages)
                ..where((row) => row.id.equals(id))
                ..where((row) => row.isDeleted.equals(false)))
              .write(
                MessagesCompanion(
                  requestMetadata: Value(jsonEncode(metadata)),
                  cost: settledAmount == null
                      ? const Value.absent()
                      : Value(updatedReceipt.settledCost),
                  pendingSync: shouldSync
                      ? const Value(true)
                      : const Value.absent(),
                  localRevision: shouldSync
                      ? Value(message.localRevision + 1)
                      : const Value.absent(),
                ),
              );
      if (updated == 0 || !shouldSync || _syncQueueManager == null) {
        return updated > 0;
      }
      await _syncQueueManager.enqueueMessage(
        messageId: id,
        syncId: message.syncId,
        operation: message.syncId == null
            ? SyncOperation.create
            : SyncOperation.update,
      );
      return true;
    });
  }

  @override
  Future<bool> incrementSearchCost(int id, double amount) {
    return _db.transaction(() async {
      final message = await getMessage(id);
      if (message == null || message.isDeleted) return false;

      final shouldSync = message.status != MessageStatus.streaming;
      final updated = await _db.customUpdate(
        shouldSync
            ? 'UPDATE messages '
                  'SET search_cost = COALESCE(search_cost, 0.0) + ?, '
                  'web_search_used = 1, '
                  'pending_sync = 1, '
                  'local_revision = local_revision + 1 '
                  'WHERE id = ? AND is_deleted = 0'
            : 'UPDATE messages '
                  'SET search_cost = COALESCE(search_cost, 0.0) + ?, '
                  'web_search_used = 1 '
                  'WHERE id = ? AND is_deleted = 0',
        variables: [Variable<double>(amount), Variable<int>(id)],
        updates: {_db.messages},
      );
      if (updated == 0 || !shouldSync || _syncQueueManager == null) {
        return updated > 0;
      }

      await _syncQueueManager.enqueueMessage(
        messageId: id,
        syncId: message.syncId,
        operation: message.syncId == null
            ? SyncOperation.create
            : SyncOperation.update,
      );
      return true;
    });
  }

  @override
  Future<double> getConversationCost(int conversationId) async {
    // Use SQL SUM for efficiency instead of fetching all messages
    final result = await _db
        .customSelect(
          'SELECT COALESCE(SUM(cost), 0.0) '
          'as total FROM messages WHERE conversation_id = ? AND is_deleted = 0',
          variables: [Variable.withInt(conversationId)],
        )
        .getSingle();
    return result.read<double>('total');
  }

  @override
  Future<void> updateWebSearchInfo(
    int id, {
    required bool webSearchUsed,
    double? searchCost,
  }) async {
    await _updateMessageFields(
      id,
      MessagesCompanion(
        webSearchUsed: Value(webSearchUsed),
        searchCost: Value(searchCost),
      ),
    );
  }

  @override
  Future<void> updateUiBlockState(
    int id,
    String key,
    Map<String, dynamic>? state, {
    bool Function()? isCurrent,
  }) => _db.transaction(() async {
    if (isCurrent?.call() == false) return;
    final row =
        await (_db.select(_db.messages)
              ..where((t) => t.id.equals(id) & t.isDeleted.equals(false)))
            .getSingleOrNull();
    if (row == null || isCurrent?.call() == false) return;
    await (_db.update(
      _db.messages,
    )..where((t) => t.id.equals(id) & t.isDeleted.equals(false))).write(
      MessagesCompanion(
        uiBlockState: Value(UiBlockState.merge(row.uiBlockState, key, state)),
      ),
    );
  });

  @override
  Future<void> updateRequestMetadata(int id, String? requestMetadata) async {
    await _updateMessageFields(
      id,
      MessagesCompanion(requestMetadata: Value(requestMetadata)),
    );
  }

  @override
  Future<void> updateToolCalls(int id, String? toolCallsJson) async {
    await _updateMessageFields(
      id,
      MessagesCompanion(toolCalls: Value(toolCallsJson)),
    );
  }

  @override
  Future<void> updateToolCallId(int id, String? toolCallId) async {
    await _updateMessageFields(
      id,
      MessagesCompanion(toolCallId: Value(toolCallId)),
    );
  }

  @override
  Future<Message?> createToolResultMessage({
    required int conversationId,
    required String content,
    required String toolCallId,
    String? modelId,
  }) async {
    return _db.transaction(() async {
      final message = await _insertIfConversationExists(
        conversationId: conversationId,
        companion: MessagesCompanion.insert(
          conversationId: conversationId,
          content: content,
          role: MessageRole.tool,
          status: MessageStatus.sent,
          modelId: Value(modelId),
          toolCallId: Value(toolCallId),
          pendingSync: const Value(true),
          localRevision: const Value(1),
        ),
      );
      if (message == null) return null;
      final conversation = await (_db.select(
        _db.conversations,
      )..where((t) => t.id.equals(conversationId))).getSingleOrNull();
      if (conversation != null) {
        final updated =
            await (_db.update(_db.conversations)
                  ..where((t) => t.id.equals(conversationId))
                  ..where(
                    (t) => t.localRevision.equals(conversation.localRevision),
                  ))
                .write(
                  ConversationsCompanion(
                    updatedAt: Value(DateTime.now()),
                    pendingSync: const Value(true),
                    localRevision: Value(conversation.localRevision + 1),
                  ),
                );
        if (updated != 1) {
          throw StateError(
            'Conversation $conversationId changed during tool result creation',
          );
        }
      }
      final syncQueueManager = _syncQueueManager;
      if (syncQueueManager != null) {
        await syncQueueManager.enqueue(
          entityType: 'message',
          entityId: message.id,
          operation: SyncOperation.create,
          skipIfExists: true,
        );
        if (conversation != null) {
          await syncQueueManager.enqueue(
            entityType: 'conversation',
            entityId: conversation.id,
            syncId: conversation.syncId,
            operation: conversation.syncId == null
                ? SyncOperation.create
                : SyncOperation.update,
            skipIfExists: true,
          );
        }
      }

      return message;
    });
  }

  @override
  Future<double> getConversationSearchCost(int conversationId) async {
    // Use SQL SUM for efficiency instead of fetching all messages
    final result = await _db
        .customSelect(
          'SELECT COALESCE(SUM(search_cost), 0.0) as total '
          'FROM messages WHERE conversation_id = ? AND is_deleted = 0',
          variables: [Variable.withInt(conversationId)],
        )
        .getSingle();
    return result.read<double>('total');
  }

  // === Citation methods ===

  @override
  Future<Citation> addCitation({
    required int messageId,
    required String url,
    String? title,
    String? snippet,
    int? startIndex,
    int? endIndex,
    int? citationIndex,
  }) async {
    final id = await _db
        .into(_db.citations)
        .insert(
          CitationsCompanion.insert(
            messageId: messageId,
            url: url,
            title: Value(title),
            snippet: Value(snippet),
            startIndex: Value(startIndex),
            endIndex: Value(endIndex),
            citationIndex: Value(citationIndex),
          ),
        );

    return (_db.select(
      _db.citations,
    )..where((t) => t.id.equals(id))).getSingle();
  }

  @override
  Future<List<Citation>> getCitations(int messageId) async {
    return (_db.select(_db.citations)
          ..where((t) => t.messageId.equals(messageId))
          ..orderBy([(t) => OrderingTerm.asc(t.citationIndex)]))
        .get();
  }

  @override
  Stream<List<Citation>> watchCitations(int messageId) =>
      _watchCitations(messageId);

  @override
  Future<void> deleteCitations(int messageId) async {
    await (_db.delete(
      _db.citations,
    )..where((t) => t.messageId.equals(messageId))).go();
  }

  // === Search image methods ===

  @override
  Future<SearchImage> addSearchImage({
    required int messageId,
    required String url,
    String? thumbnailUrl,
    String? title,
    String? sourceUrl,
    String? sourceName,
    int? width,
    int? height,
  }) async {
    final id = await _db
        .into(_db.searchImages)
        .insert(
          SearchImagesCompanion.insert(
            messageId: messageId,
            url: url,
            thumbnailUrl: Value(thumbnailUrl),
            title: Value(title),
            sourceUrl: Value(sourceUrl),
            sourceName: Value(sourceName),
            width: Value(width),
            height: Value(height),
          ),
        );

    return (_db.select(
      _db.searchImages,
    )..where((t) => t.id.equals(id))).getSingle();
  }

  @override
  Future<List<SearchImage>> getSearchImages(int messageId) async {
    return (_db.select(_db.searchImages)
          ..where((t) => t.messageId.equals(messageId))
          ..orderBy([(t) => OrderingTerm.asc(t.createdAt)]))
        .get();
  }

  @override
  Stream<List<SearchImage>> watchSearchImages(int messageId) =>
      _watchSearchImages(messageId);

  @override
  Future<void> deleteSearchImages(int messageId) async {
    await (_db.delete(
      _db.searchImages,
    )..where((t) => t.messageId.equals(messageId))).go();
  }

  @override
  Future<void> deleteMessage(int id) async {
    final attachmentPaths = <String>{};
    final tombstones = await _db.transaction(() async {
      final message = await getMessage(id);
      if (message == null) return 0;
      return _removeMessage(message, attachmentPaths, userDelete: true);
    });
    if (tombstones > 0) {
      // Reported by the owner after commit: a count only, never ids or text.
      AppLogger.instance.event(
        LogEvents.apiHermesPathObserved,
        fields: {
          'stage': LogValue.token('local_delete_tombstone'),
          'operation': LogValue.token('written'),
          'count': LogValue.count(tombstones),
        },
      );
    }
    await _deleteAttachmentFiles(attachmentPaths);
  }

  @override
  Future<void> deleteAllMessages(int conversationId) async {
    // Use transaction with SQL subqueries for efficient bulk deletion
    await _db.transaction(() async {
      // Delete attachments for all messages in this conversation
      await _db.customStatement(
        'DELETE FROM attachments WHERE message_id IN '
        '(SELECT id FROM messages WHERE conversation_id = ?)',
        [conversationId],
      );

      // Delete citations for all messages in this conversation
      await _db.customStatement(
        'DELETE FROM citations WHERE message_id IN '
        '(SELECT id FROM messages WHERE conversation_id = ?)',
        [conversationId],
      );

      // Delete search images for all messages in this conversation
      await _db.customStatement(
        'DELETE FROM search_images WHERE message_id IN '
        '(SELECT id FROM messages WHERE conversation_id = ?)',
        [conversationId],
      );

      // Finally delete all messages
      await (_db.delete(
        _db.messages,
      )..where((t) => t.conversationId.equals(conversationId))).go();
    });
  }

  @override
  Stream<List<Message>> watchMessages(int conversationId) =>
      _watchMessages(conversationId);

  @override
  Stream<String?> watchLatestMessageContent(int conversationId) {
    return _db
        .customSelect(
          'SELECT content FROM messages '
          'WHERE conversation_id = ? AND is_deleted = 0 '
          "AND role IN ('user', 'assistant') "
          "AND NOT (role = 'assistant' AND tool_calls IS NOT NULL "
          "AND trim(content) = '') "
          'ORDER BY created_at DESC, id DESC LIMIT 1',
          variables: [Variable.withInt(conversationId)],
          readsFrom: {_db.messages},
        )
        .watchSingleOrNull()
        .map((row) => row?.read<String>('content'));
  }

  @override
  Future<List<MessageSearchResult>> searchMessages(String query) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) return [];

    // FTS finds whole tokens with diacritic folding ("cafe" -> "Café"); the
    // substring search finds partial words and folds non-ASCII case. Both
    // always contribute so partial matches never disappear behind a token hit.
    List<MessageSearchResult> ftsResults;
    try {
      ftsResults = await _searchWithFts5(trimmed);
    } catch (e) {
      // FTS5 table may not exist on older databases; substring search remains.
      ftsResults = const [];
    }
    final substringResults = await _searchMessagesBySubstring(this, trimmed);

    // A row found by both keeps its FTS highlight ranges.
    final byId = <int, MessageSearchResult>{
      for (final result in substringResults) result.message.id: result,
      for (final result in ftsResults) result.message.id: result,
    };
    final merged = byId.values.toList()
      ..sort((a, b) {
        final byTime = b.message.createdAt.compareTo(a.message.createdAt);
        return byTime != 0 ? byTime : b.message.id.compareTo(a.message.id);
      });
    return merged.take(_searchResultLimit).toList();
  }

  static const _searchResultLimit = 50;

  @override
  Future<List<ConversationSearchHit>> searchConversations(
    String query, {
    int limit = 10,
    int? currentConversationId,
    Set<int> excludeConversationIds = const {},
    DateTime? after,
    DateTime? before,
    String? sort,
    Set<MessageRole> roles = const {MessageRole.user, MessageRole.assistant},
  }) => _searchConversations(
    this,
    query,
    limit: limit,
    currentConversationId: currentConversationId,
    excludeConversationIds: excludeConversationIds,
    after: after,
    before: before,
    sort: sort,
    roles: roles,
  );

  /// Search using FTS5 full-text search (fast, supports word matching)
  Future<List<MessageSearchResult>> _searchWithFts5(String query) async {
    final ftsQuery = _ftsMatchQuery(query);

    final results = await _db
        .customSelect(
          '''
      SELECT m.*,
        c.id as conv_id,
        c.title as conv_title,
        highlight(messages_fts, 0, ?, ?) as highlighted_content
      FROM messages m
      INNER JOIN messages_fts ON m.id = messages_fts.rowid
      INNER JOIN conversations c ON c.id = m.conversation_id
      WHERE messages_fts MATCH ?
        AND m.is_deleted = 0
        AND c.is_deleted = 0
        AND (c.kind != ? OR m.role IN (?, ?))
      ORDER BY m.created_at DESC, m.id DESC
      LIMIT $_searchResultLimit
      ''',
          variables: [
            Variable.withString(_ftsStartMarker),
            Variable.withString(_ftsEndMarker),
            Variable.withString(ftsQuery),
            Variable.withString(ConversationKind.hermesRelay.name),
            Variable.withString(MessageRole.user.name),
            Variable.withString(MessageRole.assistant.name),
          ],
        )
        .get();

    return results.map((row) {
      final message = _messageFromRow(row);
      final marked = _extractMarkedRanges(
        row.read<String>('highlighted_content'),
      );
      final ranges = marked.ranges.isNotEmpty
          ? marked.ranges
          : SearchTextRange.literalMatches(message.content, query);
      final metadata = _buildSearchSnippet(message.content, ranges);
      return MessageSearchResult(
        message: message,
        conversationId: row.read<int>('conv_id'),
        conversationTitle: row.read<String>('conv_title'),
        snippet: metadata.snippet,
        primaryMatchRange: metadata.primaryRange,
      );
    }).toList();
  }

  static const _ftsStartMarker = '\uE000UC_SEARCH_START\uE000';
  static const _ftsEndMarker = '\uE000UC_SEARCH_END\uE000';

  static String _ftsMatchQuery(String query) {
    final terms = query
        .split(RegExp(r'\s+'))
        .map((term) => term.trim())
        .where((term) => term.isNotEmpty)
        .toList();
    if (terms.isEmpty) return '""';
    return terms.map((term) => '"${term.replaceAll('"', '""')}"').join(' AND ');
  }

  Message _messageFromRow(QueryRow row) {
    // Search selects m.*; use the table mapper so dates use the same storage
    // format and local-time conversion as ordinary message reads.
    return _db.messages.map(row.data);
  }

  _MarkedText _extractMarkedRanges(String markedText) {
    final buffer = StringBuffer();
    final ranges = <SearchTextRange>[];
    var source = 0;
    var output = 0;
    int? activeStart;

    while (source < markedText.length) {
      if (markedText.startsWith(_ftsStartMarker, source)) {
        activeStart ??= output;
        source += _ftsStartMarker.length;
        continue;
      }

      if (markedText.startsWith(_ftsEndMarker, source)) {
        if (activeStart != null && output > activeStart) {
          ranges.add(SearchTextRange(start: activeStart, end: output));
        }
        activeStart = null;
        source += _ftsEndMarker.length;
        continue;
      }

      buffer.write(markedText[source]);
      source++;
      output++;
    }

    final strippedText = buffer.toString();
    return _MarkedText(
      ranges: SearchTextRange.sanitizeForText(strippedText, ranges),
    );
  }

  _SearchSnippetMetadata _buildSearchSnippet(
    String content,
    List<SearchTextRange> ranges,
  ) {
    final cleanRanges = SearchTextRange.sanitizeForText(content, ranges);
    if (cleanRanges.isEmpty) {
      final snippetText = content.length > 120
          ? '${content.substring(0, 120)}...'
          : content;
      return _SearchSnippetMetadata(snippet: SearchSnippet(text: snippetText));
    }

    final primary = cleanRanges.first;
    const before = 40;
    const after = 80;
    final snippetStart = (primary.start - before)
        .clamp(0, content.length)
        .toInt();
    final snippetEnd = (primary.end + after).clamp(0, content.length).toInt();
    final prefix = snippetStart > 0 ? '...' : '';
    final suffix = snippetEnd < content.length ? '...' : '';
    final text = '$prefix${content.substring(snippetStart, snippetEnd)}$suffix';
    final adjustedRanges = cleanRanges
        .where(
          (range) => range.start >= snippetStart && range.end <= snippetEnd,
        )
        .map(
          (range) => SearchTextRange(
            start: range.start - snippetStart + prefix.length,
            end: range.end - snippetStart + prefix.length,
          ),
        )
        .toList();

    return _SearchSnippetMetadata(
      snippet: SearchSnippet(
        text: text,
        ranges: SearchTextRange.sanitizeForText(text, adjustedRanges),
      ),
      primaryRange: primary,
    );
  }

  @override
  Future<double> getCostInDateRange(DateTime start, DateTime end) async {
    final result = await _db
        .customSelect(
          'SELECT COALESCE(SUM(cost), 0.0) '
          'as total FROM messages WHERE created_at >= ? AND created_at < ? '
          'AND is_deleted = 0',
          variables: [Variable.withDateTime(start), Variable.withDateTime(end)],
        )
        .getSingle();
    return result.read<double>('total');
  }
}

class _MarkedText {
  final List<SearchTextRange> ranges;

  const _MarkedText({required this.ranges});
}

class _SearchSnippetMetadata {
  final SearchSnippet snippet;
  final SearchTextRange? primaryRange;

  const _SearchSnippetMetadata({required this.snippet, this.primaryRange});
}
