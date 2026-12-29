// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/database/database.dart';
import '../../../../core/database/database_provider.dart';
import '../../../../core/database/tables.dart';
import '../../../../services/analytics/engagement_analytics_service.dart';
import '../../../../services/sync/sync_providers.dart';
import '../../../../services/sync/queue/held_conversation_deletes.dart';
import '../../../../services/sync/sync_queue_manager.dart';
import '../../domain/repositories/folder_repository.dart' as domain;

// Re-export the domain interface so existing imports of this file keep
// resolving `FolderRepository` while presentation code migrates over.
export '../../domain/repositories/folder_repository.dart';

final folderRepositoryProvider = Provider<domain.FolderRepository>((ref) {
  final database = ref.watch(databaseProvider);
  final syncQueueManager = ref.watch(syncQueueManagerProvider);
  return FolderRepositoryImpl(
    database,
    syncQueueManager,
    ref.watch(engagementAnalyticsServiceProvider),
  );
});

/// Drift-backed implementation of [domain.FolderRepository].
///
/// Owns the `Folders` table CRUD path. Mutations are funnelled through
/// the [SyncQueueManager] so folder changes propagate through the push
/// pipeline (see `docs/sync_protocol.md`); structural events (create /
/// delete) are also surfaced to [EngagementAnalyticsService] for the
/// activation funnel.
///
/// Both the sync queue and analytics reference are optional so the
/// repository stays usable in tests and headless contexts.
class FolderRepositoryImpl implements domain.FolderRepository {
  final AppDatabase _db;
  final SyncQueueManager? _syncQueueManager;
  final EngagementAnalyticsService? _engagement;

  FolderRepositoryImpl(this._db, [this._syncQueueManager, this._engagement]);

  /// Get all folders (excludes soft-deleted)
  @override
  Future<List<Folder>> getAllFolders() async {
    return (_db.select(_db.folders)
          ..where((t) => t.isDeleted.equals(false))
          ..orderBy([(t) => OrderingTerm.asc(t.name)]))
        .get();
  }

  /// Get a folder by ID
  @override
  Future<Folder?> getFolderById(int id) async {
    return (_db.select(
      _db.folders,
    )..where((f) => f.id.equals(id))).getSingleOrNull();
  }

  /// Create a new folder
  @override
  Future<Folder> createFolder({required String name, String? icon}) async {
    final folder = await _db.transaction(() async {
      final id = await _db
          .into(_db.folders)
          .insert(
            FoldersCompanion.insert(
              name: name,
              icon: Value(icon),
              pendingSync: const Value(true),
              localRevision: const Value(1),
            ),
          );
      if (_syncQueueManager != null) {
        await _syncQueueManager.enqueue(
          entityType: 'folder',
          entityId: id,
          operation: SyncOperation.create,
          skipIfExists: true,
        );
      }
      return (await getFolderById(id))!;
    });
    _engagement?.recordFeatureDetached('folder_create');
    return folder;
  }

  /// Update a folder
  @override
  Future<Folder> updateFolder({required int id, String? name, String? icon}) {
    return _db.transaction(() async {
      final folder = await getFolderById(id);
      if (folder == null) throw StateError('Folder $id no longer exists');
      final updated =
          await (_db.update(_db.folders)
                ..where((f) => f.id.equals(id))
                ..where((f) => f.localRevision.equals(folder.localRevision)))
              .write(
                FoldersCompanion(
                  name: name != null ? Value(name) : const Value.absent(),
                  icon: icon != null ? Value(icon) : const Value.absent(),
                  updatedAt: Value(DateTime.now()),
                  pendingSync: const Value(true),
                  localRevision: Value(folder.localRevision + 1),
                ),
              );
      if (updated != 1) throw StateError('Folder $id changed during update');
      if (_syncQueueManager != null) {
        await _syncQueueManager.enqueue(
          entityType: 'folder',
          entityId: id,
          syncId: folder.syncId,
          operation: folder.syncId != null
              ? SyncOperation.update
              : SyncOperation.create,
          skipIfExists: true,
        );
      }
      return (await getFolderById(id))!;
    });
  }

  /// Delete a folder (soft delete for sync, sets folderId to null on conversations)
  @override
  Future<bool> deleteFolder(int id) {
    return _db.transaction(() async {
      final folder = await getFolderById(id);
      if (folder == null) return false;
      final deletePlan = _syncQueueManager == null
          ? (hardDelete: true, syncId: null)
          : await _syncQueueManager.prepareDeleteForEntity(
              entityType: 'folder',
              entityId: id,
              localSyncId: folder.syncId,
            );
      final affected = _db.select(_db.conversations)
        ..where((c) => c.folderId.equals(id));
      if (!deletePlan.hardDelete) {
        // The soft-deleted folder keeps its sync id, so a held delete keeps
        // the folder that pull matches its server copy against.
        affected.where(
          (c) => c.id.isNotInQuery(heldConversationDeleteIds(_db)),
        );
      }
      final affectedConversations = await affected.get();

      for (final conversation in affectedConversations) {
        // Tombstones still hold the foreign key, but their queued deletion
        // must not become an update or acquire a new sync revision.
        if (conversation.kind != ConversationKind.local ||
            conversation.isDeleted) {
          final detached =
              await (_db.update(_db.conversations)
                    ..where((c) => c.id.equals(conversation.id))
                    ..where(
                      (c) => c.localRevision.equals(conversation.localRevision),
                    ))
                  .write(const ConversationsCompanion(folderId: Value(null)));
          if (detached != 1) {
            throw StateError(
              'Conversation ${conversation.id} changed during folder deletion',
            );
          }
          continue;
        }
        final updated =
            await (_db.update(_db.conversations)
                  ..where((c) => c.id.equals(conversation.id))
                  ..where(
                    (c) => c.localRevision.equals(conversation.localRevision),
                  ))
                .write(
                  ConversationsCompanion(
                    folderId: const Value(null),
                    pendingSync: const Value(true),
                    localRevision: Value(conversation.localRevision + 1),
                  ),
                );
        if (updated != 1) {
          throw StateError(
            'Conversation ${conversation.id} changed during folder deletion',
          );
        }
        if (_syncQueueManager != null) {
          await _syncQueueManager.enqueue(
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

      if (deletePlan.hardDelete) {
        await (_db.delete(_db.folders)..where((f) => f.id.equals(id))).go();
        return true;
      }

      final updated =
          await (_db.update(_db.folders)
                ..where((f) => f.id.equals(id))
                ..where((f) => f.localRevision.equals(folder.localRevision)))
              .write(
                FoldersCompanion(
                  syncId: Value(deletePlan.syncId),
                  isDeleted: const Value(true),
                  pendingSync: const Value(true),
                  localRevision: Value(folder.localRevision + 1),
                  updatedAt: Value(DateTime.now()),
                ),
              );
      if (updated != 1) {
        throw StateError('Folder $id changed during deletion');
      }
      await _syncQueueManager!.enqueue(
        entityType: 'folder',
        entityId: id,
        syncId: deletePlan.syncId,
        operation: SyncOperation.delete,
        skipIfExists: true,
      );
      return true;
    });
  }

  /// Watch all folders (excludes soft-deleted, for reactive UI)
  @override
  Stream<List<Folder>> watchAllFolders() {
    return (_db.select(_db.folders)
          ..where((t) => t.isDeleted.equals(false))
          ..orderBy([(t) => OrderingTerm.asc(t.name)]))
        .watch();
  }

  /// Get conversation count for a folder
  @override
  Future<int> getConversationCount(int folderId) async {
    final count =
        await (_db.selectOnly(_db.conversations)
              ..addColumns([_db.conversations.id.count()])
              ..where(_db.conversations.folderId.equals(folderId)))
            .map((row) => row.read(_db.conversations.id.count()))
            .getSingle();
    return count ?? 0;
  }

  /// Watch conversation count for a folder
  @override
  Stream<int> watchConversationCount(int folderId) {
    return (_db.selectOnly(_db.conversations)
          ..addColumns([_db.conversations.id.count()])
          ..where(_db.conversations.folderId.equals(folderId)))
        .map((row) => row.read(_db.conversations.id.count()) ?? 0)
        .watchSingle();
  }
}
