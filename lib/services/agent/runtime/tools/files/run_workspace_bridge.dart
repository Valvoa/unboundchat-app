// SPDX-License-Identifier: MIT
import '../../../../../core/database/database.dart';
import '../../../../../core/database/tables.dart';
import '../../../../../features/agent/data/repositories/agent_workspace_repository.dart';
import '../../../../../features/workspace/domain/workspace_file_store.dart';
import '../../../../../features/workspace/domain/workspace_path.dart';

/// Copies between the persistent mounts and legacy per-run file handles.
class RunWorkspaceBridge {
  RunWorkspaceBridge({
    required AgentWorkspaceRepository runFiles,
    required WorkspaceFileStore store,
  }) : _runFiles = runFiles,
       _store = store;

  final AgentWorkspaceRepository _runFiles;
  final WorkspaceFileStore _store;

  Future<int> exportToRun({
    required AgentRun run,
    required WorkspaceScopeBinding scope,
    required WorkspacePath path,
  }) async {
    final entry = await _store.stat(scope, path);
    final source = await _store.localPathFor(scope, path);
    if (entry == null ||
        source == null ||
        entry.kind != WorkspaceEntryKind.file) {
      throw StateError('Workspace file not found.');
    }
    final kind = entry.mimeType?.startsWith('image/') == true
        ? AgentWorkspaceFileKind.image
        : AgentWorkspaceFileKind.document;
    final result = await _runFiles.addFileFromPath(
      run: run,
      sourcePath: source,
      fileName: path.name,
      kind: kind,
      mimeType: entry.mimeType,
    );
    return result.id;
  }

  Future<List<WorkspaceEntry>> importFromRun({
    required AgentRun run,
    required Iterable<int> runFileIds,
    required WorkspaceScopeBinding scope,
    required WorkspacePath targetDir,
    required WorkspaceActor actor,
  }) async {
    final output = <WorkspaceEntry>[];
    for (final id in runFileIds) {
      final file = await _runFiles.getFile(runId: run.id, fileId: id);
      if (file == null) continue;
      // The run repository checks that the source stays in this run's
      // app-owned workspace before the store opens its path for import.
      final bytes = await _runFiles.readStoredFileBytes(
        runId: run.id,
        fileId: id,
      );
      if (bytes == null) continue;
      output.add(
        await _store.importFile(
          scope,
          targetDir.child(file.fileName),
          file.filePath,
          mimeType: file.mimeType ?? 'application/octet-stream',
          actor: actor,
          originRunId: run.id,
        ),
      );
    }
    return output;
  }
}
