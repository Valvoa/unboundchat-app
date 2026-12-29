// SPDX-License-Identifier: MIT
import '../../../../core/database/database.dart';

/// Abstract repository for folder management.
///
/// This is the domain-layer contract consumed by `presentation/` widgets.
/// The concrete implementation lives in `lib/features/folders/data/`.
///
/// Folder is currently the Drift-generated row type from
/// `core/database/database.dart` — a future refactor may introduce a
/// domain entity that decouples the public API from the storage model.
abstract class FolderRepository {
  /// Returns every non-deleted folder, ordered by name.
  Future<List<Folder>> getAllFolders();

  /// Returns a folder by primary key, or `null` if absent / deleted.
  Future<Folder?> getFolderById(int id);

  /// Creates a folder and (if a queue manager is wired) enqueues it for
  /// sync. Returns the freshly-inserted folder row.
  Future<Folder> createFolder({required String name, String? icon});

  /// Updates `name` and/or `icon` on an existing folder. Increments the
  /// local revision and marks the folder as pending sync.
  Future<Folder> updateFolder({required int id, String? name, String? icon});

  /// Soft-deletes the folder for sync. Any conversations referencing it
  /// have their `folderId` cleared and are themselves re-queued.
  /// Returns `true` when the folder existed and was deleted.
  Future<bool> deleteFolder(int id);

  /// Reactive stream of non-deleted folders, ordered by name.
  Stream<List<Folder>> watchAllFolders();

  /// One-shot count of conversations currently in the folder.
  Future<int> getConversationCount(int folderId);

  /// Reactive stream of the conversation count for a folder.
  Stream<int> watchConversationCount(int folderId);
}
