// SPDX-License-Identifier: MIT
part of 'runtime_v2_sync_service.dart';

extension _RuntimeV2SyncIdentity on RuntimeV2SyncService {
  Future<void> _normalizeSkillIdentities() => _db.transaction(() async {
    _owner();
    final heads = await (_db.select(
      _db.agentSkills,
    )..where((row) => row.isDeleted.equals(false))).get();
    for (final head in heads) {
      String? historicalKey;
      if (head.bundledKey == null &&
          head.syncId != bundledSkillSyncId(head.name)) {
        // An adoption needs an explicit retained adopt record. Probe only its
        // small metadata first: ordinary recipes must not hydrate up to 50 full
        // packages twice per idle cycle. Re-query each pass so history insertion
        // and pruning invalidate negative evidence without a lifetime cache.
        final history = _db.agentSkillVersions;
        final reasons =
            await (_db.selectOnly(history)
                  ..addColumns([history.reason])
                  ..where(
                    history.skillId.equals(head.id) &
                        history.versionNumber.isSmallerOrEqualValue(
                          head.currentVersion,
                        ),
                  )
                  ..orderBy([OrderingTerm.asc(history.versionNumber)])
                  ..limit(50))
                .get();
        final hasAdoption = reasons.any(
          (row) => row.read(history.reason) == 'adopt',
        );
        final versions = !hasAdoption
            ? <AgentSkillVersion>[]
            : await (_db.select(_db.agentSkillVersions)
                    ..where(
                      (row) =>
                          row.skillId.equals(head.id) &
                          row.versionNumber.isSmallerOrEqualValue(
                            head.currentVersion,
                          ),
                    )
                    ..orderBy([(row) => OrderingTerm.asc(row.versionNumber)])
                    ..limit(50))
                  .get();
        try {
          historicalKey = adoptedStockLineage(head.name, [
            for (final version in versions)
              (
                number: version.versionNumber,
                reason: version.reason,
                snapshot: version.snapshotJson,
              ),
          ])?.key;
        } on FormatException catch (error) {
          AppLogger.instance.event(
            LogEvents.syncPullDegraded,
            fields: {
              'entityType': LogValue.token('agent_skill'),
              'rowRef': LogValue.ref(LogRef.rowId(head.id)),
              'reason': LogValue.token('unverified_skill_lineage'),
            },
            error: error,
          );
        }
      }
      await normalizeBundledSkillIdentity(
        _db,
        head.id,
        verifiedHistoricalKey: historicalKey,
      );
    }
    _owner();
  });

  Future<RuntimeV2SyncAliase?> _identityAlias(String type, String syncId) =>
      (_db.select(_db.runtimeV2SyncAliases)..where(
            (row) =>
                row.entityType.equals(type) & row.remoteSyncId.equals(syncId),
          ))
          .getSingleOrNull();

  Future<void> _rememberIdentityAlias(
    String type,
    String syncId,
    int localId,
    int revision,
    String? stableKey,
  ) async {
    await _db
        .into(_db.runtimeV2SyncAliases)
        .insertOnConflictUpdate(
          RuntimeV2SyncAliasesCompanion.insert(
            entityType: type,
            remoteSyncId: syncId,
            localEntityId: localId,
            remoteRevision: Value(revision),
            stableKey: Value(stableKey),
          ),
        );
  }

  Future<AgentSkill?> _skillForRemoteIdentity(String syncId) async {
    final direct = await (_db.select(
      _db.agentSkills,
    )..where((row) => row.syncId.equals(syncId))).getSingleOrNull();
    if (direct != null) return direct;
    final alias = await _identityAlias('agent_skill', syncId);
    if (alias == null) return null;
    return (_db.select(
      _db.agentSkills,
    )..where((row) => row.id.equals(alias.localEntityId))).getSingleOrNull();
  }

  Future<bool> _applySkillIdentity(
    String syncId,
    _RuntimeV2Remote remote,
    _RuntimeV2Pending? replacing,
  ) async {
    var head = await _skillForRemoteIdentity(syncId);
    final stockKey = remote.payload['bundled_key'] as String?;
    if (head == null && stockKey != null) {
      final sameName =
          await (_db.select(_db.agentSkills)..where(
                (row) =>
                    row.name.equals(
                      _runtimeV2RequiredString(remote.payload, 'name'),
                    ) &
                    row.isDeleted.equals(false),
              ))
              .getSingleOrNull();
      if (sameName?.bundledKey == stockKey ||
          sameName?.syncId == bundledSkillSyncId(stockKey)) {
        head = sameName;
      }
    }
    if (head?.bundledKey != null) {
      await normalizeBundledSkillIdentity(_db, head!.id);
      head = await (_db.select(
        _db.agentSkills,
      )..where((row) => row.id.equals(head!.id))).getSingle();
    }
    final canonical =
        head?.syncId ??
        (stockKey == null ? syncId : bundledSkillSyncId(stockKey));
    // Adoption is an explicit policy change for this canonical stock recipe.
    // A legacy stock publisher cannot make it bundled again, regardless of
    // that device's clock or its historical alias revision.
    final adopted =
        head != null &&
        head.bundledKey == null &&
        stockKey != null &&
        head.syncId == bundledSkillSyncId(stockKey);
    if (adopted) {
      // The canonical receipt also fences stock support from this exact
      // ignored head publication. An accepted adopted head clears only this
      // receipt; historical random stock aliases remain retired permanently.
      await _rememberIdentityAlias(
        'agent_skill',
        syncId,
        head.id,
        remote.revision,
        stockKey,
      );
      if (syncId == canonical && remote.revision >= head.localRevision) {
        await (_db.update(
          _db.agentSkills,
        )..where((row) => row.id.equals(head!.id))).write(
          AgentSkillsCompanion(
            localRevision: Value(remote.revision + 1),
            pendingSync: const Value(true),
          ),
        );
      }
      return false;
    }
    if (stockKey == null && head != null && syncId == canonical) {
      await (_db.delete(_db.runtimeV2SyncAliases)..where(
            (row) =>
                row.entityType.equals('agent_skill') &
                row.remoteSyncId.equals(syncId),
          ))
          .go();
    }
    if (canonical == syncId) return _applySkill(syncId, remote, replacing);

    final alias = await _identityAlias('agent_skill', syncId);
    if (alias != null && alias.remoteRevision >= remote.revision) return false;
    var applied = false;
    // A duplicate legacy tombstone retires that alias only. The canonical
    // identity's tombstone remains the sole deletion authority for the merged
    // graph; otherwise deleting one historical stock copy erases another.
    if (!remote.deleted) {
      final local = head == null
          ? null
          : await _currentRow('agent_skill', head.id);
      if (local == null || !_localIsNewer(local, remote)) {
        final base = head == null
            ? 1
            : head.localRevision + (head.pendingSync ? 0 : 1);
        applied = await _applySkill(
          canonical,
          _RuntimeV2Remote(
            revision: base,
            deleted: false,
            payload: remote.payload,
            row: remote.row,
          ),
          null,
          compare: false,
        );
        head = await (_db.select(
          _db.agentSkills,
        )..where((row) => row.syncId.equals(canonical))).getSingle();
        await (_db.update(
          _db.agentSkills,
        )..where((row) => row.id.equals(head!.id))).write(
          AgentSkillsCompanion(
            localRevision: Value(base),
            pendingSync: const Value(true),
          ),
        );
      }
    }
    if (head != null) {
      await _rememberIdentityAlias(
        'agent_skill',
        syncId,
        head.id,
        remote.revision,
        stockKey ?? alias?.stableKey,
      );
    }
    return applied;
  }

  Future<bool> _applySkillFileIdentity(
    String syncId,
    _RuntimeV2Remote remote,
    _RuntimeV2Pending? replacing,
  ) async {
    final remoteParent = _runtimeV2RequiredString(
      remote.payload,
      'skill_sync_id',
    );
    final parent = await _skillForRemoteIdentity(remoteParent);
    if (parent == null) {
      if (remote.deleted) return _applySkillFile(syncId, remote, replacing);
      throw const RuntimeV2SyncDependencyMissing('skill');
    }
    final parentAlias = await _identityAlias('agent_skill', remoteParent);
    final stockKey = parent.bundledKey ?? parentAlias?.stableKey;
    if (stockKey == null) {
      return _applySkillFile(syncId, remote, replacing, arbitratePath: true);
    }
    final canonicalParent = parent.syncId!;
    final path = _runtimeV2RequiredString(remote.payload, 'path');
    final canonical = bundledSkillFileSyncId(canonicalParent, path);
    final alias = await _identityAlias('agent_skill_file', syncId);
    final payload = Map<String, dynamic>.of(remote.payload)
      ..['skill_sync_id'] = canonicalParent;
    final translated = _RuntimeV2Remote(
      revision: remote.revision,
      deleted: remote.deleted,
      payload: payload,
      row: remote.row,
    );
    if (syncId == canonical) {
      return _applySkillFile(syncId, translated, replacing);
    }
    if (alias != null && alias.remoteRevision >= remote.revision) return false;
    var file = alias == null
        ? await (_db.select(_db.agentSkillFiles)..where(
                (row) => row.skillId.equals(parent.id) & row.path.equals(path),
              ))
              .getSingleOrNull()
        : await (_db.select(_db.agentSkillFiles)
                ..where((row) => row.id.equals(alias.localEntityId)))
              .getSingleOrNull();
    if (parent.bundledKey == null && parentAlias?.stableKey != null) {
      // Historical children route to the adopted package but cannot add back
      // removed stock support files or replace the user's current support.
      if (file != null) {
        await _rememberIdentityAlias(
          'agent_skill_file',
          syncId,
          file.id,
          remote.revision,
          '$stockKey/$path',
        );
      }
      return false;
    }
    var applied = false;
    if (!remote.deleted) {
      final local = file == null
          ? null
          : await _currentRow('agent_skill_file', file.id);
      if (local == null || !_localIsNewer(local, translated)) {
        final base = file == null
            ? 1
            : file.localRevision + (file.pendingSync ? 0 : 1);
        final identity = file?.syncId ?? canonical;
        applied = await _applySkillFile(
          identity,
          _RuntimeV2Remote(
            revision: base,
            deleted: false,
            payload: payload,
            row: remote.row,
          ),
          null,
          compare: false,
        );
        file =
            await (_db.select(_db.agentSkillFiles)..where(
                  (row) =>
                      row.skillId.equals(parent.id) & row.path.equals(path),
                ))
                .getSingle();
        await (_db.update(
          _db.agentSkillFiles,
        )..where((row) => row.id.equals(file!.id))).write(
          AgentSkillFilesCompanion(
            localRevision: Value(base),
            pendingSync: const Value(true),
          ),
        );
      }
    }
    if (file != null) {
      await _rememberIdentityAlias(
        'agent_skill_file',
        syncId,
        file.id,
        remote.revision,
        '$stockKey/$path',
      );
    }
    return applied;
  }
}
