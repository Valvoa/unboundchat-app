// SPDX-License-Identifier: MIT
part of 'runtime_v2_sync_service.dart';

/// A remote runtime v2 row as a push or pull read it, already decrypted.
final class _RuntimeV2Remote {
  const _RuntimeV2Remote({
    required this.revision,
    required this.deleted,
    required this.payload,
    required this.row,
  });

  final int revision;
  final bool deleted;
  final Map<String, dynamic> payload;

  /// The raw server row, for its blob path and server timestamp.
  final Map<String, dynamic> row;
}

/// Settles two devices' edits of one runtime v2 row: the newest edit wins.
///
/// A queued local row meets a remote write it was
/// not built on when the server revision moved past the one this device last
/// confirmed. Both sides then carry an edit time in their payload's
/// `updated_at`, which every local writer stamps, deletions included. The
/// later one wins on every device, whichever device syncs first; the loser's
/// change is dropped and nothing stays queued.
extension _RuntimeV2SyncConflict on RuntimeV2SyncService {
  /// Whether queued [local] beats [remote].
  ///
  /// Ties are broken without anything device-specific, so both devices pick
  /// the same winner: a deletion beats an edit made in the same second, then
  /// the larger content fingerprint wins.
  bool _localIsNewer(_RuntimeV2Pending local, _RuntimeV2Remote remote) {
    if (local.type == 'agent_skill') {
      final name = local.payload['name'];
      if (name is String && local.syncId == bundledSkillSyncId(name)) {
        final localStock = local.payload['bundled_key'] == name;
        final remoteStock = remote.payload['bundled_key'] == name;
        final localAdopted =
            !localStock && local.payload['provenance'] == 'user';
        final remoteAdopted =
            !remoteStock && remote.payload['provenance'] == 'user';
        if (localAdopted && remoteStock) return true;
        if (localStock && remoteAdopted) return false;
      }
    }
    return syncLocalEditWins(
      local: local.payload,
      localDeleted: local.deleted,
      remote: remote.payload,
      remoteDeleted: remote.deleted,
      remoteUpdatedAt: remote.row['updated_at'],
    );
  }

  /// Settles queued [local] against [remote] during a pull.
  ///
  /// Returns true when [remote] is newer and should replace the local row.
  /// Otherwise the local edit stays queued, rebased onto [remote] so the next
  /// push writes on top of it, or revived when [remote] is a tombstone.
  Future<bool> _settleQueued(
    _RuntimeV2Pending local,
    _RuntimeV2Remote remote,
  ) async {
    if (!_localIsNewer(local, remote)) {
      _logConflict(local, remoteWon: true, stage: 'pull');
      return true;
    }
    if (remote.deleted && !local.deleted) {
      await _revive(local);
      _logConflict(local, remoteWon: false, stage: 'pull', revived: true);
      return false;
    }
    await _rebase(local, remote.revision);
    _logConflict(local, remoteWon: false, stage: 'pull');
    return false;
  }

  /// Makes queued [local]'s next push build on server [remoteRevision].
  ///
  /// A queued row sits one above the server revision it builds on (see
  /// [runtimeV2EditRevision]). Only the revision moves; the queued content,
  /// including any edit made since the decision, goes up unchanged.
  Future<void> _rebase(_RuntimeV2Pending local, int remoteRevision) async {
    final id = local.id;
    final revision = Value(remoteRevision + 1);
    switch (local.type) {
      case 'project':
        await (_db.update(_db.projects)
              ..where((t) => t.id.equals(id) & t.pendingSync.equals(true)))
            .write(ProjectsCompanion(localRevision: revision));
      case 'agent_skill':
        await (_db.update(_db.agentSkills)
              ..where((t) => t.id.equals(id) & t.pendingSync.equals(true)))
            .write(AgentSkillsCompanion(localRevision: revision));
      case 'agent_skill_file':
        await (_db.update(_db.agentSkillFiles)
              ..where((t) => t.id.equals(id) & t.pendingSync.equals(true)))
            .write(AgentSkillFilesCompanion(localRevision: revision));
      case 'task':
        await (_db.update(_db.tasks)
              ..where((t) => t.id.equals(id) & t.pendingSync.equals(true)))
            .write(TasksCompanion(localRevision: revision));
      case 'workspace_file':
        await (_db.update(_db.workspaceFiles)
              ..where((t) => t.id.equals(id) & t.pendingSync.equals(true)))
            .write(WorkspaceFilesCompanion(localRevision: revision));
      default:
        throw ArgumentError.value(local.type, 'type');
    }
  }

  /// Gives queued live [local] a new sync identity of its own.
  ///
  /// The server never undeletes a row (`SYNC_TOMBSTONE_CONFLICT`), so a live
  /// edit that beats a tombstone, or was made after this device saw it, goes
  /// up as a new row. The old identity keeps its tombstone everywhere. Task
  /// and file UUIDs travel in the payload and are unique on every device, so
  /// they are renewed with it.
  Future<void> _revive(
    _RuntimeV2Pending local, {
    String? expectedSyncId,
  }) => _db.transaction(() async {
    _owner();
    final current = await _currentRow(local.type, local.id);
    if (!_sameLocalState(current, local) ||
        current?.syncId != (expectedSyncId ?? local.syncId)) {
      return;
    }
    final id = local.id;
    final identity = Value(RuntimeV2SyncService._uuid.v4());
    const created = Value(1);
    switch (local.type) {
      case 'project':
        await (_db.update(_db.projects)
              ..where((t) => t.id.equals(id) & t.pendingSync.equals(true)))
            .write(ProjectsCompanion(syncId: identity, localRevision: created));
      case 'agent_skill':
        await (_db.update(
          _db.agentSkills,
        )..where((t) => t.id.equals(id) & t.pendingSync.equals(true))).write(
          AgentSkillsCompanion(syncId: identity, localRevision: created),
        );
      case 'agent_skill_file':
        await (_db.update(
          _db.agentSkillFiles,
        )..where((t) => t.id.equals(id) & t.pendingSync.equals(true))).write(
          AgentSkillFilesCompanion(syncId: identity, localRevision: created),
        );
      case 'task':
        await (_db.update(
          _db.tasks,
        )..where((t) => t.id.equals(id) & t.pendingSync.equals(true))).write(
          TasksCompanion(
            taskUuid: identity,
            syncId: identity,
            localRevision: created,
          ),
        );
      case 'workspace_file':
        await (_db.update(
          _db.workspaceFiles,
        )..where((t) => t.id.equals(id) & t.pendingSync.equals(true))).write(
          WorkspaceFilesCompanion(
            fileUuid: identity,
            syncId: identity,
            localRevision: created,
          ),
        );
      default:
        throw ArgumentError.value(local.type, 'type');
    }
    await _requeueRevivedGraph(local.type, id, identity.value);
    _owner();
  });

  void _logConflict(
    _RuntimeV2Pending local, {
    required bool remoteWon,
    required String stage,
    bool revived = false,
  }) => AppLogger.instance.event(
    LogEvents.syncRuntimeV2ConflictObserved,
    fields: {
      'entityType': LogValue.token(local.type),
      'rowRef': LogValue.ref(LogRef.rowId(local.id)),
      'resolution': LogValue.token(remoteWon ? 'remote_won' : 'local_won'),
      'stage': LogValue.token(stage),
      'revived': LogValue.flag(revived),
    },
  );
}
