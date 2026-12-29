// SPDX-License-Identifier: MIT
part of 'agent_run_repository.dart';

extension AgentRunExecutionLease on AgentRunRepository {
  /// Permanent empty inodes live beside the partition DB, outside erasure's
  /// payload roots. Never unlink them: another engine may still hold one.
  Future<OwnedFileLock?> tryAcquireExecutionLease(String syncId) async {
    if (!RegExp(r'^[a-zA-Z0-9-]{1,64}$').hasMatch(syncId)) {
      throw const FormatException('Invalid run execution identity');
    }
    final directory =
        AgentRunRepository.executionLeaseDirectoryForTesting ??
        (await AppDatabase.getDatabaseFile(identity: localDataIdentity)).parent;
    final parent = await directory.resolveSymbolicLinks();
    return OwnedFileLock.tryAcquire(
      File('$parent/run-owner-${localDataIdentity.namespace}-$syncId.lock'),
    );
  }

  /// Contention is positive evidence of a live executor, never process death.
  /// Acquisition errors propagate to the startup/schedule diagnostic owner.
  Future<T?> withRetiredExecutionOwner<T>(
    AgentRun run,
    Future<T> Function() action,
  ) async {
    if (run.runType != 'agent_v2_scheduled') return action();
    final syncId = run.syncId;
    // Legacy rows predate execution owners.
    if (syncId == null) return action();
    final lease = await tryAcquireExecutionLease(syncId);
    if (lease == null) {
      AppLogger.instance.event(
        LogEvents.agentRuntimeExecutionOwnerObserved,
        fields: {
          'runId': LogValue.count(run.id),
          'state': LogValue.token('live'),
        },
      );
      return null;
    }
    try {
      return await action();
    } finally {
      await lease.close();
    }
  }
}
