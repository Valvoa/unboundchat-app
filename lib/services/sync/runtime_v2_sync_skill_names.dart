// SPDX-License-Identifier: MIT
part of 'runtime_v2_sync_service.dart';

extension _RuntimeV2SkillNames on RuntimeV2SyncService {
  /// Preserves unrelated recipes that share a name. Stock names retain their
  /// semantic owner; ordinary recipes settle by stable cloud identity.
  Future<String> _reserveSkillName({
    required String requested,
    required String syncId,
    required String? bundledKey,
    required int? replacingId,
  }) async {
    Future<AgentSkill?> at(String name) =>
        (_db.select(_db.agentSkills)..where(
              (row) => row.name.equals(name) & row.isDeleted.equals(false),
            ))
            .getSingleOrNull();
    var occupant = await at(requested);
    if (occupant == null || occupant.id == replacingId) return requested;
    if (occupant.syncId == null) {
      final assigned = RuntimeV2SyncService._uuid.v4();
      await (_db.update(_db.agentSkills)
            ..where((row) => row.id.equals(occupant!.id)))
          .write(AgentSkillsCompanion(syncId: Value(assigned)));
      occupant = occupant.copyWith(syncId: Value(assigned));
    }
    final incomingStock =
        bundledKey == requested || syncId == bundledSkillSyncId(requested);
    final occupantStock =
        occupant.bundledKey == requested ||
        occupant.syncId == bundledSkillSyncId(requested);
    final incomingOwns = incomingStock != occupantStock
        ? incomingStock
        : syncId.compareTo(occupant.syncId!) < 0;
    final displacedIdentity = incomingOwns ? occupant.syncId! : syncId;
    for (var attempt = 0; attempt < 64; attempt++) {
      final hash = sha256
          .convert(
            utf8.encode('$displacedIdentity\u0000$requested\u0000$attempt'),
          )
          .toString();
      final candidate =
          '${requested.substring(0, requested.length.clamp(0, 13))}'
          '-conflict-${hash.substring(0, 40)}';
      final reserved = await at(candidate);
      final ownId = incomingOwns ? occupant.id : replacingId;
      if (reserved != null && reserved.id != ownId) continue;
      if (!incomingOwns) return candidate;
      await _renameSkillHead(occupant, candidate, requested);
      return requested;
    }
    throw StateError('runtime_v2_skill_name_capacity');
  }

  Future<void> _renameSkillHead(
    AgentSkill head,
    String name,
    String originalName,
  ) async {
    final frontmatter = Map<String, Object?>.from(
      jsonDecode(head.frontmatterJson) as Map,
    )..['name'] = name;
    final now = DateTime.now().toUtc();
    await (_db.update(
      _db.agentSkills,
    )..where((row) => row.id.equals(head.id))).write(
      runtimeV2Edit(
        AgentSkillsCompanion(
          name: Value(name),
          frontmatterJson: Value(jsonEncode(frontmatter)),
          updatedAt: Value(
            now.isAfter(head.updatedAt)
                ? now
                : head.updatedAt.add(const Duration(microseconds: 1)),
          ),
          pendingSync: const Value(true),
        ),
      ),
    );
    final identity = head.syncId;
    if (identity == null) {
      // A local-only recipe still needs a stable identity before its rename
      // participates in cross-device arbitration and durable hash repair.
      final assigned = RuntimeV2SyncService._uuid.v4();
      await (_db.update(_db.agentSkills)
            ..where((row) => row.id.equals(head.id)))
          .write(AgentSkillsCompanion(syncId: Value(assigned)));
      await _rememberIdentityAlias(
        'agent_skill_name',
        assigned,
        head.id,
        head.localRevision,
        originalName,
      );
    } else {
      await _rememberIdentityAlias(
        'agent_skill_name',
        identity,
        head.id,
        head.localRevision,
        originalName,
      );
    }
    await _refreshRenamedSkillHash(head.id);
  }

  /// Name or support-path repair invalidates the head's old package hash.
  /// Recompute from the current local cohort after each support write, even if a
  /// prior pull stopped between head and child publication. Existing local
  /// counters, version snapshots and queued revision bases remain intact.
  Future<void> _refreshRenamedSkillHash(int id) async {
    final marker =
        await (_db.select(_db.runtimeV2SyncAliases)
              ..where(
                (row) =>
                    row.entityType.equals('agent_skill_name') &
                    row.localEntityId.equals(id),
              )
              ..limit(1))
            .getSingleOrNull();
    if (marker == null) return;
    final head = await (_db.select(
      _db.agentSkills,
    )..where((row) => row.id.equals(id))).getSingle();
    if (head.isDeleted) return;
    final files =
        await (_db.select(_db.agentSkillFiles)..where(
              (row) =>
                  row.skillId.equals(id) &
                  row.isDeleted.equals(false) &
                  row.isBinary.equals(false),
            ))
            .get();
    final hash = skillPackageContentHash(
      frontmatter: Map<String, Object?>.from(
        jsonDecode(head.frontmatterJson) as Map,
      ),
      body: head.body,
      files: {for (final file in files) file.path: file.content},
    );
    if (hash == head.contentHash) return;
    await (_db.update(
      _db.agentSkills,
    )..where((row) => row.id.equals(id))).write(
      runtimeV2Edit(
        AgentSkillsCompanion(
          contentHash: Value(hash),
          pendingSync: const Value(true),
        ),
      ),
    );
  }
}
