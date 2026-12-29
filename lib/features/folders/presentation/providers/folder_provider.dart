// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/database/database.dart';
import '../../data/repositories/folder_repository.dart';

/// Provider for all folders (reactive stream).
/// Folders are a free-tier feature (PremiumFeature.folders.isFree == true)
/// so they are always available regardless of subscription status.
final foldersProvider = StreamProvider.autoDispose<List<Folder>>((ref) {
  final repository = ref.watch(folderRepositoryProvider);
  return repository.watchAllFolders();
});

/// Provider for raw folders (not filtered by Pro status).
/// Used internally for folder count display, etc.
final allFoldersRawProvider = StreamProvider.autoDispose<List<Folder>>((ref) {
  final repository = ref.watch(folderRepositoryProvider);
  return repository.watchAllFolders();
});

/// Provider for getting a specific folder by ID
final folderByIdProvider = FutureProvider.family<Folder?, int>((ref, id) async {
  final repository = ref.watch(folderRepositoryProvider);
  return repository.getFolderById(id);
});

/// Provider for conversation count in a folder
final folderConversationCountProvider = StreamProvider.autoDispose
    .family<int, int>((ref, folderId) {
      final repository = ref.watch(folderRepositoryProvider);
      return repository.watchConversationCount(folderId);
    });

/// State notifier for managing folder operations
class FolderNotifier extends AsyncNotifier<void> {
  late FolderRepository _repository;

  @override
  void build() {
    _repository = ref.watch(folderRepositoryProvider);
  }

  /// Create a new folder
  Future<Folder?> createFolder({required String name, String? icon}) async {
    state = const AsyncValue.loading();
    try {
      final folder = await _repository.createFolder(name: name, icon: icon);
      state = const AsyncValue.data(null);
      ref.invalidate(foldersProvider);
      return folder;
    } catch (e, st) {
      state = AsyncValue.error(e, st);
      return null;
    }
  }

  /// Update an existing folder
  Future<Folder?> updateFolder({
    required int id,
    String? name,
    String? icon,
  }) async {
    state = const AsyncValue.loading();
    try {
      final folder = await _repository.updateFolder(
        id: id,
        name: name,
        icon: icon,
      );
      state = const AsyncValue.data(null);
      ref.invalidate(foldersProvider);
      ref.invalidate(folderByIdProvider(id));
      return folder;
    } catch (e, st) {
      state = AsyncValue.error(e, st);
      return null;
    }
  }

  /// Delete a folder
  Future<bool> deleteFolder(int id) async {
    state = const AsyncValue.loading();
    try {
      final result = await _repository.deleteFolder(id);
      state = const AsyncValue.data(null);
      ref.invalidate(foldersProvider);
      return result;
    } catch (e, st) {
      state = AsyncValue.error(e, st);
      return false;
    }
  }
}

final folderNotifierProvider = AsyncNotifierProvider<FolderNotifier, void>(
  FolderNotifier.new,
);
