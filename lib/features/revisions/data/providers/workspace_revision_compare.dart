// SPDX-License-Identifier: MIT
part of 'revision_compare_provider.dart';

/// Captures the exact graph and logical file lifetime before opening a sheet.
RevisionCompareTarget captureWorkspaceRevisionCompareTarget(
  WidgetRef ref, {
  required WorkspaceScopeBinding scope,
  required WorkspacePath path,
  required String fileUuid,
}) {
  final identity = ref.read(databaseProvider).localDataIdentity;
  final admission = ref.read(localDataWorkAdmissionBarrierProvider);
  return RevisionCompareTarget.workspace(
    identity: identity,
    generation: admission.captureGeneration(identity),
    scope: scope,
    path: path,
    fileUuid: fileUuid,
    displayName: path.name,
  );
}

extension _WorkspaceRevisionCompare on RevisionCompareController {
  bool _workspaceCurrent(RevisionCompareTarget target) {
    try {
      return target.scope != null &&
          target.path != null &&
          target.fileUuid != null &&
          _workspaceOwnerIsCurrent?.call(target) == true;
    } on LocalDataWorkAdmissionException {
      // A closed or replaced graph is an unavailable comparison target.
      AppLogger.instance.event(
        LogEvents.uiWorkspaceRevisionCompareUnavailable,
        fields: {'stage': LogValue.token('current_guard')},
      );
      return false;
    }
  }

  Future<WorkspaceEntry?> _workspaceHead(
    WorkspaceFileStore store,
    RevisionCompareTarget target,
  ) async {
    if (!_workspaceCurrent(target)) return null;
    final entry = await store.stat(target.scope!, target.path!);
    return _workspaceCurrent(target) && entry?.fileUuid == target.fileUuid
        ? entry
        : null;
  }

  Future<List<RevisionSummary>> _workspaceRevisions(
    RevisionCompareTarget target,
  ) async {
    if (!_workspaceCurrent(target) || _workspaceStore == null) return const [];
    final store = await _workspaceStore();
    final head = await _workspaceHead(store, target);
    if (head == null) return const [];
    try {
      final revisions = await store.revisions(target.scope!, target.path!);
      if (await _workspaceHead(store, target) == null) return const [];
      return [
        for (final revision in revisions)
          RevisionSummary(
            revisionNumber: revision.revision,
            fileSize: revision.sizeBytes,
            createdAt: revision.createdAt,
            mimeType: head.mimeType,
          ),
      ];
    } on WorkspaceException catch (error) {
      if (error.errorCode == AppErrorCode.workspaceNotFound) return const [];
      rethrow;
    } on LocalDataWorkAdmissionException {
      AppLogger.instance.event(
        LogEvents.uiWorkspaceRevisionCompareUnavailable,
        fields: {'stage': LogValue.token('revision_list')},
      );
      return const [];
    }
  }

  Future<RevisionCompareResult> _compareWorkspace({
    required RevisionCompareTarget target,
    required int baseRevision,
    required int targetRevision,
    required int maxExcerpts,
  }) async {
    RevisionCompareResult unavailable() => RevisionCompareResult.unavailable(
      baseRevision: baseRevision,
      targetRevision: targetRevision,
    );
    if (!_workspaceCurrent(target) || _workspaceStore == null) {
      return unavailable();
    }
    try {
      final store = await _workspaceStore();
      final head = await _workspaceHead(store, target);
      if (head == null) return unavailable();
      final revisions = await store.revisions(target.scope!, target.path!);
      final oldRevision = revisions
          .where((row) => row.revision == baseRevision)
          .firstOrNull;
      final newRevision = revisions
          .where((row) => row.revision == targetRevision)
          .firstOrNull;
      if (oldRevision == null ||
          newRevision == null ||
          await _workspaceHead(store, target) == null) {
        return unavailable();
      }
      if (oldRevision.sizeBytes > WorkspaceTextReader.maxSourceBytes ||
          newRevision.sizeBytes > WorkspaceTextReader.maxSourceBytes) {
        return RevisionCompareResult.unsupported(
          baseRevision: baseRevision,
          targetRevision: targetRevision,
        );
      }
      bool matches(List<int> bytes, WorkspaceRevision revision) =>
          bytes.length == revision.sizeBytes &&
          (revision.contentHash == null ||
              sha256.convert(bytes).toString() == revision.contentHash);
      final oldBytes = await store.readRevision(
        target.scope!,
        target.path!,
        baseRevision,
      );
      if (!matches(oldBytes, oldRevision) ||
          await _workspaceHead(store, target) == null) {
        return unavailable();
      }
      final newBytes = await store.readRevision(
        target.scope!,
        target.path!,
        targetRevision,
      );
      if (!matches(newBytes, newRevision) ||
          await _workspaceHead(store, target) == null) {
        return unavailable();
      }
      final result = await _compareBytes(
        oldBytes: oldBytes,
        newBytes: newBytes,
        fileName: target.path!.name,
        mimeType: head.mimeType,
        baseRevision: baseRevision,
        targetRevision: targetRevision,
        maxExcerpts: maxExcerpts,
      );
      return await _workspaceHead(store, target) == null
          ? unavailable()
          : result;
    } on LocalDataWorkAdmissionException {
      AppLogger.instance.event(
        LogEvents.uiWorkspaceRevisionCompareUnavailable,
        fields: {'stage': LogValue.token('comparison')},
      );
      return unavailable();
    } on WorkspaceException catch (error) {
      if (error.errorCode == AppErrorCode.workspaceNotFound ||
          error.errorCode == AppErrorCode.workspaceRevisionConflict) {
        return unavailable();
      }
      if (error.errorCode == AppErrorCode.workspaceTooLarge ||
          error.errorCode == AppErrorCode.workspaceBinaryFile) {
        return RevisionCompareResult.unsupported(
          baseRevision: baseRevision,
          targetRevision: targetRevision,
        );
      }
      rethrow;
    }
  }
}
