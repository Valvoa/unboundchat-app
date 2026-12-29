// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';

/// Observes the public action after its actual repository SQL has settled.
class CountingProjectRepository extends ProjectRepository {
  CountingProjectRepository(
    super.database,
    WorkspaceStoragePaths storage,
    this.counted,
  ) : super(workspaceStorage: () async => storage);

  final Completer<int>? counted;

  @override
  Future<int> countFilesForDeletion(int id) async {
    final count = await super.countFilesForDeletion(id);
    final receipt = counted;
    if (receipt != null && !receipt.isCompleted) receipt.complete(count);
    return count;
  }
}
