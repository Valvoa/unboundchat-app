// SPDX-License-Identifier: MIT
part of 'runtime_v2_sync_service.dart';

extension _RuntimeV2SyncPaths on RuntimeV2SyncService {
  /// Reserves a logical path in the publication transaction, preserving both
  /// independently created files. The stable file UUID decides its owner;
  /// the displaced file retains its bytes and queues only a logical rename.
  Future<String?> _reserveWorkspacePath({
    required String scope,
    required int? projectId,
    required int? conversationId,
    required String requested,
    required String fileUuid,
    required int? replacingId,
    required String syncId,
    required _RuntimeV2Remote remote,
  }) async {
    Future<WorkspaceFile?> at(String path) =>
        (_db.select(_db.workspaceFiles)..where(
              (t) =>
                  t.scope.equals(scope) &
                  (projectId == null
                      ? t.projectId.isNull()
                      : t.projectId.equals(projectId)) &
                  (conversationId == null
                      ? t.conversationId.isNull()
                      : t.conversationId.equals(conversationId)) &
                  t.path.equals(path) &
                  t.isDeleted.equals(false),
            ))
            .getSingleOrNull();
    final occupant = await at(requested);
    if (occupant == null || occupant.id == replacingId) return requested;
    // This semantic singleton must keep the no-history deletion policy. It
    // cannot be made an ordinary retained sibling merely to clear an index.
    if (workspaceKeepsNoHistory(scope, requested)) {
      return _reserveMemoryArchive(
        occupant,
        syncId,
        remote,
        incomingId: replacingId,
      );
    }
    final incomingOwnsPath = fileUuid.compareTo(occupant.fileUuid) < 0;
    final displacedUuid = incomingOwnsPath ? occupant.fileUuid : fileUuid;
    final folder = p.posix.dirname(requested);
    final originalName = p.posix.basename(requested);
    final extension = p.posix.extension(originalName);
    final stem = p.posix.basenameWithoutExtension(originalName);
    for (var attempt = 0; attempt < 64; attempt++) {
      final fingerprint = sha256
          .convert(utf8.encode('$displacedUuid\u0000$requested\u0000$attempt'))
          .toString();
      final suffix = ' (conflict $fingerprint)$extension';
      // A mount path has the same limits as a locally created WorkspacePath.
      // Truncate by Unicode scalars so UTF-8 and surrogate pairs stay intact.
      final parentBytes = folder == '.' ? 0 : utf8.encode('$folder/').length;
      final budget = 255 - utf8.encode(suffix).length;
      final pathBudget = 1018 - parentBytes - utf8.encode(suffix).length;
      final retained = StringBuffer();
      var used = 0;
      for (final rune in stem.runes) {
        final scalar = String.fromCharCode(rune);
        final bytes = utf8.encode(scalar).length;
        if (used + bytes > budget || used + bytes > pathBudget) break;
        retained.write(scalar);
        used += bytes;
      }
      if (budget < 0 || pathBudget < 0) {
        throw const FormatException('workspace_path_invalid');
      }
      final name = '$retained$suffix';
      final candidate = folder == '.' ? name : '$folder/$name';
      final reserved = await at(candidate);
      final ownId = incomingOwnsPath ? occupant.id : replacingId;
      if (reserved != null && reserved.id != ownId) continue;
      if (!incomingOwnsPath) return candidate;
      final now = DateTime.now().toUtc();
      final updated = now.isAfter(occupant.updatedAt)
          ? now
          : occupant.updatedAt.add(const Duration(microseconds: 1));
      await (_db.update(
        _db.workspaceFiles,
      )..where((t) => t.id.equals(occupant.id))).write(
        runtimeV2Edit(
          WorkspaceFilesCompanion(
            path: Value(candidate),
            name: Value(name),
            updatedAt: Value(updated),
            pendingSync: Value(
              occupant.syncDisposition != 'localOnly' &&
                  occupant.syncDisposition != 'detached',
            ),
          ),
        ),
      );
      return requested;
    }
    throw StateError('runtime_v2_conflict_path_capacity');
  }

  /// Independent support identities retain both contents. The smallest stable
  /// identity owns the requested path; the other queues a portable sibling
  /// rename on its own revision base rather than losing data to the live index.
  Future<String> _reserveSkillFilePath({
    required AgentSkill parent,
    required String requested,
    required String syncId,
    required int? replacingId,
  }) async {
    Future<AgentSkillFile?> at(String path) =>
        (_db.select(_db.agentSkillFiles)..where(
              (row) =>
                  row.skillId.equals(parent.id) &
                  row.path.equals(path) &
                  row.isDeleted.equals(false),
            ))
            .getSingleOrNull();
    var occupant = await at(requested);
    if (occupant == null || occupant.id == replacingId) return requested;
    if (occupant.syncId == null) {
      final assigned = RuntimeV2SyncService._uuid.v4();
      await (_db.update(_db.agentSkillFiles)
            ..where((row) => row.id.equals(occupant!.id)))
          .write(AgentSkillFilesCompanion(syncId: Value(assigned)));
      occupant = occupant.copyWith(syncId: Value(assigned));
    }
    final incomingOwns = syncId.compareTo(occupant.syncId!) < 0;
    final loser = incomingOwns ? occupant.syncId! : syncId;
    final folder = p.posix.dirname(requested);
    final extension = p.posix.extension(requested);
    final stem = p.posix.basenameWithoutExtension(requested);
    for (var attempt = 0; attempt < 64; attempt++) {
      final hash = sha256
          .convert(utf8.encode('$loser\u0000$requested\u0000$attempt'))
          .toString();
      final suffix = ' (conflict $hash)$extension';
      final budget = 512 - '$folder/'.length - suffix.length;
      final retained = StringBuffer();
      for (final scalar in stem.runes) {
        final value = String.fromCharCode(scalar);
        if (retained.length + value.length > budget) break;
        retained.write(value);
      }
      // A legal original can spend its entire path budget on directories or
      // an extension. Retain the kind root when a sibling cannot fit there.
      final candidate = budget < 0
          ? '${requested.split('/').first}/conflict-$hash'
          : '$folder/$retained$suffix';
      final reserved = await at(candidate);
      final ownId = incomingOwns ? occupant.id : replacingId;
      if (reserved != null && reserved.id != ownId) continue;
      // A durable cohort marker keeps the head hash honest after later support
      // pulls, even when another device still publishes its pre-collision head.
      if (await _identityAlias('agent_skill_name', parent.syncId!) == null) {
        await _rememberIdentityAlias(
          'agent_skill_name',
          parent.syncId!,
          parent.id,
          parent.localRevision,
          parent.name,
        );
      }
      AppLogger.instance.event(
        LogEvents.syncRuntimeV2ConflictObserved,
        fields: {
          'entityType': LogValue.token('agent_skill_file'),
          'rowRef': LogValue.ref(LogRef.rowId(occupant.id)),
          'resolution': LogValue.token('path_renamed'),
          'stage': LogValue.token('pull'),
        },
      );
      if (!incomingOwns) return candidate;
      final now = DateTime.now().toUtc();
      await (_db.update(
        _db.agentSkillFiles,
      )..where((row) => row.id.equals(occupant!.id))).write(
        runtimeV2Edit(
          AgentSkillFilesCompanion(
            path: Value(candidate),
            pendingSync: const Value(true),
            updatedAt: Value(
              now.isAfter(occupant.updatedAt)
                  ? now
                  : occupant.updatedAt.add(const Duration(microseconds: 1)),
            ),
          ),
        ),
      );
      return requested;
    }
    throw StateError('runtime_v2_skill_file_path_capacity');
  }
}
