// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/database/database_provider.dart';
import '../../../core/local_data/local_data_partition_controller.dart';
import '../../projects/data/repositories/project_repository.dart';
import '../domain/workspace_file_store.dart';
import '../domain/workspace_path.dart';
import 'drift_workspace_file_store.dart';
import 'legacy_project_mount_backend.dart';
import 'workspace_storage_paths.dart';

final workspaceFileStoreProvider = FutureProvider<WorkspaceFileStore>((
  ref,
) async {
  final db = ref.watch(databaseProvider);
  final project = ref.watch(projectRepositoryProvider);
  final admission = ref.watch(localDataWorkAdmissionBarrierProvider);
  final generation = admission.graphGeneration;
  return DriftWorkspaceFileStore(
    db,
    await WorkspaceStoragePaths.forIdentity(
      db.localDataIdentity,
      admission: admission,
      admissionGeneration: generation,
    ),
    legacyProjects: LegacyProjectMountBackend(project),
  );
});

final watchWorkspaceDirProvider =
    StreamProvider.family<
      List<WorkspaceEntry>,
      (WorkspaceScopeBinding, WorkspacePath)
    >((ref, args) async* {
      final store = await ref.watch(workspaceFileStoreProvider.future);
      yield* store.watch(args.$1, args.$2);
    });
