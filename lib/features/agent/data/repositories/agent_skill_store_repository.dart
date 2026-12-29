// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../../../../core/local_data/partition_write_admission.dart';
import '../../../../core/local_data/local_data_partition_controller.dart';
import 'dart:io' show Platform;

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';

import '../../../../core/database/database.dart';
import '../../../../core/database/runtime_v2_sync_identity.dart';
import '../../../../services/agent/runtime/contracts/prompt_types.dart';
import '../../../../services/sync/runtime_v2_sync_revision.dart';
import '../../../workspace/domain/workspace_file_store.dart';
import '../../../workspace/domain/workspace_path.dart';
import '../../domain/skills/skill_batch_planner.dart';
import '../../domain/skills/skill_model.dart';
import '../../domain/skills/skill_package_hash.dart';
import '../../domain/skills/skill_read_models.dart';

part 'bound_skill_repository.dart';

/// One saved revision of a skill.
class SkillVersionInfo {
  const SkillVersionInfo({
    required this.versionNumber,
    required this.actor,
    required this.reason,
    required this.createdAt,
    this.learningJobId,
    this.isCurrent = false,
  });
  final int versionNumber;
  final SkillActor actor;
  final String reason;
  final DateTime createdAt;
  final int? learningJobId;

  /// Remote edits advance the head without adding local rollback snapshots.
  final bool isCurrent;
}

/// Names and revision numbers written by one atomic skill change.
class SkillCommitResult {
  const SkillCommitResult({required this.changedNames, required this.versions});
  final List<String> changedNames;
  final Map<String, int> versions;
}

/// Persistent skill access and the synchronous view used by the batch planner.
abstract interface class SkillRepository
    implements SkillStoreView, SkillIndexSource {
  Future<void> refresh({int? projectId});

  /// Captures a fixed catalog and scope, advancing only acknowledged own writes.
  ///
  /// External changes remain fenced by content and protected head metadata;
  /// counters and timestamps do not alter that authority.
  Future<SkillRepository> snapshotForScope({int? projectId});
  Future<List<SkillPackage>> all({
    bool includeArchived = false,
    int? projectId,
  });
  Future<SkillCommitResult> commit(
    List<SkillMutation> mutations, {
    required SkillActor actor,
    required String reason,
    int? learningJobId,
    int? runId,
  });
  Future<List<SkillVersionInfo>> versions(String name);
  Future<SkillPackage?> versionSnapshot(String name, int versionNumber);
  Future<SkillCommitResult> rollback(
    String name,
    int versionNumber, {
    required SkillActor actor,
  });
  Future<void> recordView(String name);
  Future<void> recordUse(String name);
  Future<void> setPinned(String name, bool pinned);
  Future<void> setState(String name, SkillState state);
  Future<SkillPackage> adopt(String name);
  Future<SkillPackage> importPackage(
    SkillPackage package, {
    required SkillProvenance provenance,
  });
  Stream<List<SkillPackage>> watchAll({bool includeArchived = false});
}

/// Drift-backed skill store with a refreshable planner snapshot.
class DriftSkillRepository implements SkillRepository {
  DriftSkillRepository(
    this._db, {
    WorkspaceFileStore? projectFiles,
    LocalDataWorkAdmissionBarrier? admission,
  }) : _projectFiles = projectFiles,
       _writeAdmission = PartitionWriteAdmission(
         identity: _db.localDataIdentity,
         barrier: admission,
       );

  final AppDatabase _db;

  /// An atomic caller must use this exact connection, not merely its namespace.
  bool ownsDatabase(AppDatabase database) => identical(_db, database);

  final PartitionWriteAdmission _writeAdmission;
  final WorkspaceFileStore? _projectFiles;
  Map<String, SkillPackage> _snapshot = {};
  Map<String, SkillPackage> _projects = {};
  int? _projectId;

  @override
  SkillPackage? getPackage(String name) => _projects[name] ?? _snapshot[name];

  @override
  Iterable<String> listNames() => {..._snapshot.keys, ..._projects.keys};

  @override
  Future<void> refresh({int? projectId}) async {
    _snapshot = {for (final skill in await _loadAll()) skill.name: skill};
    if (_projectId != projectId || projectId != null) {
      _projects = await _loadProject(projectId);
      _projectId = projectId;
    }
  }

  @override
  Future<SkillRepository> snapshotForScope({int? projectId}) async {
    final global = {for (final skill in await _loadAll()) skill.name: skill};
    final projects = await _loadProject(projectId);
    return _BoundSkillRepository(this, projectId, global, projects);
  }

  Future<List<SkillPackage>> _loadAll() => _db.transaction(() async {
    final heads = await (_db.select(
      _db.agentSkills,
    )..where((t) => t.isDeleted.equals(false))).get();
    final files = await (_db.select(
      _db.agentSkillFiles,
    )..where((t) => t.isDeleted.equals(false))).get();
    final byId = <int, Map<String, SkillFile>>{};
    for (final file in files) {
      if (file.isBinary) continue;
      byId.putIfAbsent(file.skillId, () => {})[file.path] = SkillFile(
        content: file.content,
        kind: SkillFileKind.values.byName(file.kind),
      );
    }
    return [for (final head in heads) _fromRow(head, byId[head.id] ?? {})];
  });

  SkillPackage _fromRow(AgentSkill row, Map<String, SkillFile> files) =>
      SkillPackage(
        name: row.name,
        category: row.category,
        frontmatter: (jsonDecode(row.frontmatterJson) as Map)
            .cast<String, Object?>(),
        body: row.body,
        files: files,
        provenance: SkillProvenance.values.byName(row.provenance),
        state: SkillState.values.byName(row.state),
        pinned: row.pinned,
        viewCount: row.viewCount,
        useCount: row.useCount,
        patchCount: row.patchCount,
        createdAt: row.createdAt,
        updatedAt: row.updatedAt,
        lastViewedAt: row.lastViewedAt,
        lastUsedAt: row.lastUsedAt,
        lastPatchedAt: row.lastPatchedAt,
      );

  Future<Map<String, SkillPackage>> _loadProject(int? projectId) async {
    if (projectId == null || _projectFiles == null) return {};
    final scope = WorkspaceScopeBinding(projectId: projectId);
    final root = WorkspacePath.parse('/project/.skills');
    Future<Map<String, WorkspaceEntry>> inventory() async {
      final entries = await _projectFiles.list(
        scope,
        root,
        recursive: true,
        limit: 5001,
      );
      if (entries.length >= 5001) {
        throw const FormatException(
          'Project skill catalog exceeds snapshot limit',
        );
      }
      final result = <String, WorkspaceEntry>{};
      for (final entry in entries) {
        if (entry.kind != WorkspaceEntryKind.file) continue;
        if (!entry.path.isWithin(root) ||
            result.containsKey(entry.path.relative)) {
          throw const FormatException('Project skill catalog evidence changed');
        }
        result[entry.path.relative] = entry;
      }
      return result;
    }

    final entries = await inventory();
    Future<String> read(WorkspaceEntry entry) async {
      final hash = entry.contentHash;
      if (entry.fileUuid.isEmpty ||
          entry.revision < 1 ||
          hash == null ||
          !RegExp(r'^[0-9a-f]{64}$').hasMatch(hash) ||
          entry.sizeBytes < 0 ||
          entry.sizeBytes > 1048576) {
        throw const FormatException(
          'Project skill file has no bounded revision proof',
        );
      }
      final bytes = await _projectFiles.readBytes(
        scope,
        entry.path,
        maxBytes: 1048576,
      );
      final current = await _projectFiles.stat(scope, entry.path);
      if (bytes.length != entry.sizeBytes ||
          sha256.convert(bytes).toString() != hash ||
          current == null ||
          !_sameProjectEntry(entry, current)) {
        throw const FormatException(
          'Project skill source changed during capture',
        );
      }
      return utf8.decode(bytes);
    }

    final paths = entries.keys;
    final result = <String, SkillPackage>{};
    for (final path in paths.where((path) => path.endsWith('/SKILL.md'))) {
      final segments = path.split('/');
      if (segments.length != 3 || segments.first != '.skills') continue;
      final name = segments[1];
      if (!isValidSkillName(name)) continue;
      final parsed = SkillPackage.fromSkillMd(
        await read(entries[path]!),
        category: 'project',
        provenance: SkillProvenance.user,
      );
      if (parsed.name != name) continue;
      final support = <String, SkillFile>{};
      for (final child in paths.where(
        (candidate) =>
            candidate.startsWith('.skills/$name/') && candidate != path,
      )) {
        final relative = child.substring('.skills/$name/'.length);
        if (validateSkillFilePath(relative) != null) continue;
        support[relative] = SkillFile(
          content: await read(entries[child]!),
          kind: kindForPath(relative),
        );
      }
      result[name] = parsed.copyWith(files: support);
    }
    final finalEntries = await inventory();
    if (entries.length != finalEntries.length ||
        entries.entries.any(
          (entry) =>
              finalEntries[entry.key] == null ||
              !_sameProjectEntry(entry.value, finalEntries[entry.key]!),
        )) {
      throw const FormatException(
        'Project skill catalog changed during capture',
      );
    }
    return result;
  }

  bool _sameProjectEntry(WorkspaceEntry expected, WorkspaceEntry actual) =>
      expected.fileUuid == actual.fileUuid &&
      expected.path == actual.path &&
      expected.kind == actual.kind &&
      expected.revision == actual.revision &&
      expected.sizeBytes == actual.sizeBytes &&
      expected.contentHash == actual.contentHash;

  @override
  Future<List<SkillPackage>> all({
    bool includeArchived = false,
    int? projectId,
  }) async {
    if (projectId == null) {
      _snapshot = {for (final skill in await _loadAll()) skill.name: skill};
    } else {
      await refresh(projectId: projectId);
    }
    final combined = projectId == null
        ? _snapshot.values
        : {..._snapshot, ..._projects}.values;
    return [
      for (final skill in combined)
        if (includeArchived || skill.state != SkillState.archived) skill,
    ];
  }

  @override
  Future<Map<String, List<SkillIndexEntry>>> index({
    required Set<String> availableTools,
    int? projectId,
  }) async => buildSkillIndex(
    await all(projectId: projectId),
    availableTools: availableTools,
    platform: Platform.operatingSystem,
  );

  @override
  Future<SkillCommitResult> commit(
    List<SkillMutation> mutations, {
    required SkillActor actor,
    required String reason,
    int? learningJobId,
    int? runId,
  }) => _commitAgainst(
    mutations,
    actor: actor,
    reason: reason,
    learningJobId: learningJobId,
    runId: runId,
    expected: Map.of(_snapshot),
    projectNames: Set.of(_projects.keys),
    projectId: _projectId,
  );

  Future<SkillCommitResult> _commitAgainst(
    List<SkillMutation> mutations, {
    required SkillActor actor,
    required String reason,
    int? learningJobId,
    int? runId,
    required Map<String, SkillPackage> expected,
    required Set<String> projectNames,
    required int? projectId,
    bool detachBundled = false,
    bool strictSnapshot = false,
    bool insertOnly = false,
  }) => _writeAdmission.run(() async {
    if (mutations.map((m) => m.name).toSet().length != mutations.length) {
      throw const FormatException('Duplicate skill in one batch.');
    }
    final versions = <String, int>{};
    await _db.transaction(() async {
      for (final mutation in mutations) {
        if (projectNames.contains(mutation.name)) {
          throw const FormatException('Project skills are read-only.');
        }
        final prior = await _row(mutation.name);
        // Import's earlier name check is advisory; only this transaction can
        // exclude a runtime or sync writer that installed the name meanwhile.
        if (insertOnly && prior != null) {
          throw const FormatException('A skill with this name already exists.');
        }
        final package = mutation.package;
        final loaded = expected[mutation.name];
        if (strictSnapshot &&
            ((loaded == null && prior != null) ||
                (loaded != null &&
                    (prior == null || !_matchesCapturedHead(loaded, prior))))) {
          throw const FormatException(
            'Skill changed since it was loaded. '
            'Retry in a new turn with a fresh skill snapshot.',
          );
        }
        if (package != null && package.name != mutation.name) {
          throw const FormatException('Skill name does not match mutation.');
        }
        if (prior == null && package == null) continue;
        if (prior == null && package != null) {
          final id = await _db
              .into(_db.agentSkills)
              .insert(_headInsert(package, actor));
          await _replaceFiles(id, package.files);
          await _appendVersion(
            id,
            1,
            package,
            actor,
            reason,
            learningJobId,
            runId,
          );
          versions[mutation.name] = 1;
        } else {
          final current = prior!;
          final previous = await _loadPackage(current);
          final loaded = expected[mutation.name];
          if (loaded != null && !_matchesCapturedHead(loaded, current)) {
            throw const FormatException(
              'Skill changed since it was loaded. '
              'Retry in a new turn with a fresh skill snapshot.',
            );
          }
          final next = package ?? previous.copyWith(state: SkillState.archived);
          final version = current.currentVersion + 1;
          await (_db.update(_db.agentSkills)
                ..where((t) => t.id.equals(current.id)))
              .write(runtimeV2Edit(_headUpdate(next, actor, version)));
          if (detachBundled) {
            await (_db.update(
              _db.agentSkills,
            )..where((t) => t.id.equals(current.id))).write(
              const AgentSkillsCompanion(
                bundledKey: Value(null),
                bundledVersion: Value(null),
                bundledContentHash: Value(null),
                bundledUpdateAvailable: Value(false),
              ),
            );
          }
          await _replaceFiles(current.id, next.files);
          await _appendVersion(
            current.id,
            version,
            next,
            actor,
            reason,
            learningJobId,
            runId,
          );
          versions[mutation.name] = version;
        }
      }
    });
    if (!strictSnapshot) await refresh(projectId: projectId);
    return SkillCommitResult(
      changedNames: versions.keys.toList(),
      versions: versions,
    );
  });

  Future<AgentSkill?> _row(String name) async =>
      (_db.select(_db.agentSkills)
            ..where((t) => t.name.equals(name) & t.isDeleted.equals(false)))
          .getSingleOrNull();

  Future<SkillPackage> _loadPackage(AgentSkill row) async {
    final files =
        await (_db.select(_db.agentSkillFiles)..where(
              (t) => t.skillId.equals(row.id) & t.isDeleted.equals(false),
            ))
            .get();
    return _fromRow(row, {
      for (final file in files)
        if (!file.isBinary)
          file.path: SkillFile(
            content: file.content,
            kind: SkillFileKind.values.byName(file.kind),
          ),
    });
  }

  // Content and protected ownership/state metadata fence captured writers.
  // Usage counters and timestamps are observations, not write authority.
  bool _matchesCapturedHead(SkillPackage loaded, AgentSkill current) =>
      _hash(loaded) == current.contentHash &&
      loaded.provenance.name == current.provenance &&
      loaded.state.name == current.state &&
      loaded.pinned == current.pinned;

  String _hash(SkillPackage package) => skillPackageContentHash(
    frontmatter: package.frontmatter,
    body: package.body,
    files: {
      for (final entry in package.files.entries) entry.key: entry.value.content,
    },
  );

  AgentSkillsCompanion _headInsert(SkillPackage package, SkillActor actor) =>
      AgentSkillsCompanion.insert(
        name: package.name,
        category: Value(package.category),
        description: package.description,
        frontmatterJson: jsonEncode(package.frontmatter),
        body: package.body,
        provenance: package.provenance.name,
        state: Value(package.state.name),
        pinned: Value(package.pinned),
        viewCount: Value(package.viewCount),
        useCount: Value(package.useCount),
        patchCount: Value(package.patchCount),
        lastViewedAt: Value(package.lastViewedAt),
        lastUsedAt: Value(package.lastUsedAt),
        lastPatchedAt: Value(package.lastPatchedAt),
        contentHash: _hash(package),
        syncId: Value(
          package.provenance == SkillProvenance.bundled
              ? bundledSkillSyncId(package.name)
              : null,
        ),
        bundledKey: Value(
          package.provenance == SkillProvenance.bundled ? package.name : null,
        ),
        bundledVersion: Value(
          package.provenance == SkillProvenance.bundled ? '1' : null,
        ),
        bundledContentHash: Value(
          package.provenance == SkillProvenance.bundled ? _hash(package) : null,
        ),
        localRevision: const Value(1),
        pendingSync: const Value(true),
        createdBy: actor.name,
        updatedBy: actor.name,
        createdAt: Value(package.createdAt ?? DateTime.now().toUtc()),
        updatedAt: Value(package.updatedAt ?? DateTime.now().toUtc()),
        archivedAt: Value(
          package.state == SkillState.archived ? DateTime.now().toUtc() : null,
        ),
      );

  AgentSkillsCompanion _headUpdate(
    SkillPackage package,
    SkillActor actor,
    int version,
  ) => AgentSkillsCompanion(
    category: Value(package.category),
    description: Value(package.description),
    frontmatterJson: Value(jsonEncode(package.frontmatter)),
    body: Value(package.body),
    provenance: Value(package.provenance.name),
    state: Value(package.state.name),
    pinned: Value(package.pinned),
    patchCount: Value(package.patchCount),
    lastPatchedAt: Value(package.lastPatchedAt),
    contentHash: Value(_hash(package)),
    currentVersion: Value(version),
    updatedBy: Value(actor.name),
    updatedAt: Value(DateTime.now().toUtc()),
    archivedAt: Value(
      package.state == SkillState.archived ? DateTime.now().toUtc() : null,
    ),
    pendingSync: const Value(true),
  );

  Future<void> _replaceFiles(int skillId, Map<String, SkillFile> files) async {
    final head = await (_db.select(
      _db.agentSkills,
    )..where((row) => row.id.equals(skillId))).getSingle();
    final stockIdentity = head.bundledKey != null ? head.syncId : null;
    final previous = await (_db.select(
      _db.agentSkillFiles,
    )..where((t) => t.skillId.equals(skillId))).get();
    final byPath = {for (final row in previous) row.path: row};
    for (final row in previous) {
      if (files.containsKey(row.path) || row.isDeleted) continue;
      await (_db.update(
        _db.agentSkillFiles,
      )..where((t) => t.id.equals(row.id))).write(
        runtimeV2Edit(
          AgentSkillFilesCompanion(
            isDeleted: const Value(true),
            pendingSync: const Value(true),
            updatedAt: Value(DateTime.now().toUtc()),
          ),
        ),
      );
    }
    for (final entry in files.entries) {
      final content = entry.value.content;
      final hash = sha256.convert(utf8.encode(content)).toString();
      final old = byPath[entry.key];
      if (old != null) {
        if (!old.isDeleted && old.contentHash == hash) continue;
        await (_db.update(
          _db.agentSkillFiles,
        )..where((t) => t.id.equals(old.id))).write(
          runtimeV2Edit(
            AgentSkillFilesCompanion(
              content: Value(content),
              kind: Value(entry.value.kind.name),
              sizeBytes: Value(utf8.encode(content).length),
              contentHash: Value(hash),
              isDeleted: const Value(false),
              pendingSync: const Value(true),
              updatedAt: Value(DateTime.now().toUtc()),
            ),
          ),
        );
      } else {
        await _db
            .into(_db.agentSkillFiles)
            .insert(
              AgentSkillFilesCompanion.insert(
                skillId: skillId,
                syncId: Value(
                  stockIdentity == null
                      ? null
                      : bundledSkillFileSyncId(stockIdentity, entry.key),
                ),
                path: entry.key,
                kind: entry.value.kind.name,
                content: content,
                sizeBytes: utf8.encode(content).length,
                contentHash: hash,
                localRevision: const Value(1),
                pendingSync: const Value(true),
              ),
            );
      }
    }
  }

  Map<String, Object?> _snapshotJson(SkillPackage package) => {
    'name': package.name,
    'category': package.category,
    'skillMd': package.toSkillMd(),
    'provenance': package.provenance.name,
    'contentHash': _hash(package),
    if (package.provenance == SkillProvenance.bundled)
      'bundledKey': package.name,
    'state': package.state.name,
    'pinned': package.pinned,
    'viewCount': package.viewCount,
    'useCount': package.useCount,
    'patchCount': package.patchCount,
    'createdAt': package.createdAt?.toIso8601String(),
    'updatedAt': package.updatedAt?.toIso8601String(),
    'lastViewedAt': package.lastViewedAt?.toIso8601String(),
    'lastUsedAt': package.lastUsedAt?.toIso8601String(),
    'lastPatchedAt': package.lastPatchedAt?.toIso8601String(),
    'files': {
      for (final entry in package.files.entries) entry.key: entry.value.content,
    },
  };

  SkillPackage _decodeSnapshot(String source) {
    final data = (jsonDecode(source) as Map).cast<String, Object?>();
    final files = (data['files'] as Map).cast<String, Object?>();
    final parsed = SkillPackage.fromSkillMd(
      data['skillMd'] as String,
      category: data['category'] as String?,
      provenance: SkillProvenance.values.byName(data['provenance'] as String),
    );
    return SkillPackage(
      name: parsed.name,
      frontmatter: parsed.frontmatter,
      body: parsed.body,
      skillMdSource: parsed.skillMdSource,
      category: parsed.category,
      provenance: parsed.provenance,
      state: SkillState.values.byName(data['state'] as String),
      pinned: data['pinned'] == true,
      viewCount: data['viewCount'] as int? ?? 0,
      useCount: data['useCount'] as int? ?? 0,
      patchCount: data['patchCount'] as int? ?? 0,
      createdAt: _date(data['createdAt']),
      updatedAt: _date(data['updatedAt']),
      lastViewedAt: _date(data['lastViewedAt']),
      lastUsedAt: _date(data['lastUsedAt']),
      lastPatchedAt: _date(data['lastPatchedAt']),
      files: {
        for (final entry in files.entries)
          entry.key: SkillFile(
            content: entry.value as String,
            kind: kindForPath(entry.key),
          ),
      },
    );
  }

  DateTime? _date(Object? value) =>
      value is String ? DateTime.parse(value) : null;

  Future<void> _appendVersion(
    int id,
    int number,
    SkillPackage package,
    SkillActor actor,
    String reason,
    int? learningJobId,
    int? runId,
  ) async {
    await _db
        .into(_db.agentSkillVersions)
        .insert(
          AgentSkillVersionsCompanion.insert(
            skillId: id,
            versionNumber: number,
            snapshotJson: jsonEncode(_snapshotJson(package)),
            actor: actor.name,
            reason: reason,
            learningJobId: Value(learningJobId),
            runId: Value(runId),
          ),
        );
    final old =
        await (_db.select(_db.agentSkillVersions)
              ..where((t) => t.skillId.equals(id))
              ..orderBy([(t) => OrderingTerm.desc(t.versionNumber)])
              ..limit(100, offset: 50))
            .get();
    for (final row in old) {
      await (_db.delete(
        _db.agentSkillVersions,
      )..where((t) => t.id.equals(row.id))).go();
    }
  }

  @override
  Future<List<SkillVersionInfo>> versions(String name) async {
    final row = await _row(name);
    if (row == null) return [];
    final saved =
        await (_db.select(_db.agentSkillVersions)
              ..where((t) => t.skillId.equals(row.id))
              ..orderBy([(t) => OrderingTerm.desc(t.versionNumber)]))
            .get();
    return [
      for (final entry in saved)
        SkillVersionInfo(
          versionNumber: entry.versionNumber,
          isCurrent: entry.versionNumber == row.currentVersion,
          actor: SkillActor.values.byName(entry.actor),
          reason: entry.reason,
          createdAt: entry.createdAt,
          learningJobId: entry.learningJobId,
        ),
    ];
  }

  @override
  Future<SkillPackage?> versionSnapshot(String name, int versionNumber) async {
    final row = await _row(name);
    if (row == null) return null;
    final saved =
        await (_db.select(_db.agentSkillVersions)..where(
              (t) =>
                  t.skillId.equals(row.id) &
                  t.versionNumber.equals(versionNumber),
            ))
            .getSingleOrNull();
    return saved == null ? null : _decodeSnapshot(saved.snapshotJson);
  }

  @override
  Future<SkillCommitResult> rollback(
    String name,
    int versionNumber, {
    required SkillActor actor,
  }) async {
    final snapshot = await versionSnapshot(name, versionNumber);
    if (snapshot == null) throw const FormatException('Version not found.');
    return commit(
      [SkillMutation(name, snapshot)],
      actor: actor,
      reason: 'rollback',
    );
  }

  @override
  Future<void> recordView(String name) =>
      _recordCurrentCounter(name, use: false);

  @override
  Future<void> recordUse(String name) => _recordCurrentCounter(name, use: true);

  Future<void> _recordCurrentCounter(String name, {required bool use}) async {
    final scope = _projectId;
    final expected = _snapshot[name];
    final projectScoped = _projects.containsKey(name);
    await _recordLocalCounter(
      name,
      use: use,
      expectedGlobal: expected,
      projectScoped: projectScoped,
    );
    await refresh(projectId: scope);
  }

  /// View/use counters describe this device's activity, never content intent.
  /// A bound turn records only the global package it actually loaded; a project
  /// overlay or a replacement under the same name cannot inherit the activity.
  Future<void> _recordLocalCounter(
    String name, {
    required bool use,
    required SkillPackage? expectedGlobal,
    required bool projectScoped,
  }) => _writeAdmission.run(() async {
    if (projectScoped || expectedGlobal == null) return;
    await _db.transaction(() async {
      final row = await _row(name);
      if (row == null || row.contentHash != _hash(expectedGlobal)) return;
      final counter = use
          ? _db.agentSkills.useCount
          : _db.agentSkills.viewCount;
      await (_db.update(
        _db.agentSkills,
      )..where((t) => t.id.equals(row.id))).write(
        AgentSkillsCompanion.custom(
          useCount: use ? counter + const Constant(1) : null,
          viewCount: use ? null : counter + const Constant(1),
          lastUsedAt: use ? Variable(DateTime.now().toUtc()) : null,
          lastViewedAt: use ? null : Variable(DateTime.now().toUtc()),
        ),
      );
    });
  });

  @override
  Future<void> setPinned(String name, bool pinned) =>
      _writeAdmission.run(() async {
        if (_projects.containsKey(name)) {
          throw const FormatException('Project skills are read-only.');
        }
        final row = await _row(name);
        if (row == null) throw const FormatException('Skill not found.');
        await (_db.update(
          _db.agentSkills,
        )..where((t) => t.id.equals(row.id))).write(
          runtimeV2Edit(
            AgentSkillsCompanion(
              pinned: Value(pinned),
              updatedAt: Value(DateTime.now().toUtc()),
              pendingSync: const Value(true),
            ),
          ),
        );
        await refresh(projectId: _projectId);
      });

  @override
  Future<void> setState(String name, SkillState state) =>
      _writeAdmission.run(() async {
        final scope = _projectId;
        if (_projects.containsKey(name)) {
          throw const FormatException('Project skills are read-only.');
        }
        await _db.transaction(() async {
          final row = await _row(name);
          if (row == null) throw const FormatException('Skill not found.');
          final next = (await _loadPackage(row)).copyWith(state: state);
          final version = row.currentVersion + 1;
          // State-only edits retain all file rows, but must advance history so
          // a receipt cannot undo an intervening archive/restore decision.
          await (_db.update(
            _db.agentSkills,
          )..where((t) => t.id.equals(row.id))).write(
            runtimeV2Edit(
              AgentSkillsCompanion(
                state: Value(state.name),
                currentVersion: Value(version),
                updatedBy: Value(SkillActor.user.name),
                archivedAt: Value(
                  state == SkillState.archived ? DateTime.now().toUtc() : null,
                ),
                updatedAt: Value(DateTime.now().toUtc()),
                pendingSync: const Value(true),
              ),
            ),
          );
          await _appendVersion(
            row.id,
            version,
            next,
            SkillActor.user,
            'user_edit',
            null,
            null,
          );
        });
        await refresh(projectId: scope);
      });

  @override
  Future<SkillPackage> adopt(String name) => _writeAdmission.run(() async {
    final scope = _projectId;
    final row = await _row(name);
    if (row != null) await normalizeBundledSkillIdentity(_db, row.id);
    final snapshot = await snapshotForScope(projectId: scope);
    // The bound commit clears stock metadata in the content transaction, so
    // an in-flight acknowledgement never observes a partly adopted package.
    final adopted = await snapshot.adopt(name);
    await refresh(projectId: scope);
    return adopted;
  });

  @override
  Future<SkillPackage> importPackage(
    SkillPackage package, {
    required SkillProvenance provenance,
  }) async {
    if (await _row(package.name) != null) {
      throw const FormatException('A skill with this name already exists.');
    }
    final imported = SkillPackage(
      name: package.name,
      category: package.category,
      frontmatter: package.frontmatter,
      body: package.body,
      skillMdSource: package.skillMdSource,
      files: package.files,
      provenance: provenance,
      state: package.state,
      pinned: package.pinned,
    );
    await _commitAgainst(
      [SkillMutation(imported.name, imported)],
      actor: SkillActor.user,
      reason: 'import',
      expected: Map.of(_snapshot),
      projectNames: Set.of(_projects.keys),
      projectId: _projectId,
      insertOnly: true,
    );
    return getPackage(imported.name)!;
  }

  @override
  Stream<List<SkillPackage>> watchAll({bool includeArchived = false}) => _db
      .customSelect(
        'SELECT 1 AS invalidation',
        readsFrom: {_db.agentSkills, _db.agentSkillFiles},
      )
      .watch()
      .asyncMap((_) => all(includeArchived: includeArchived));

  /// Installs new stock skills and updates only copies still equal to stock.
  Future<void> syncBundled(
    Map<String, SkillPackage> bundled,
  ) => _writeAdmission.run(() async {
    await refresh();
    await _db.transaction(() async {
      for (final entry in bundled.entries) {
        final name = entry.key;
        final package = entry.value;
        final hash = _hash(package);
        final row = await _row(name);
        if (row == null) {
          await importPackage(package, provenance: SkillProvenance.bundled);
          final inserted = (await _row(name))!;
          await (_db.update(
            _db.agentSkills,
          )..where((t) => t.id.equals(inserted.id))).write(
            AgentSkillsCompanion(
              bundledKey: Value(name),
              bundledContentHash: Value(hash),
              bundledVersion: const Value('1'),
            ),
          );
        } else if (row.bundledKey != null) {
          await normalizeBundledSkillIdentity(_db, row.id);
          if (row.contentHash == row.bundledContentHash) {
            if (row.contentHash != hash) {
              final stock = SkillPackage(
                name: package.name,
                category: package.category,
                frontmatter: package.frontmatter,
                body: package.body,
                skillMdSource: package.skillMdSource,
                files: package.files,
                provenance: SkillProvenance.bundled,
                state: SkillState.values.byName(row.state),
                pinned: row.pinned,
              );
              await commit(
                [SkillMutation(name, stock)],
                actor: SkillActor.user,
                reason: 'bundled_update',
              );
            }
            if (row.bundledContentHash != hash || row.bundledUpdateAvailable) {
              await (_db.update(
                _db.agentSkills,
              )..where((t) => t.id.equals(row.id))).write(
                runtimeV2Edit(
                  AgentSkillsCompanion(
                    bundledContentHash: Value(hash),
                    bundledUpdateAvailable: const Value(false),
                    pendingSync: const Value(true),
                    updatedAt: Value(DateTime.now().toUtc()),
                  ),
                ),
              );
            }
          } else if (row.bundledContentHash != hash &&
              !row.bundledUpdateAvailable) {
            await (_db.update(
              _db.agentSkills,
            )..where((t) => t.id.equals(row.id))).write(
              runtimeV2Edit(
                AgentSkillsCompanion(
                  bundledUpdateAvailable: const Value(true),
                  pendingSync: const Value(true),
                  updatedAt: Value(DateTime.now().toUtc()),
                ),
              ),
            );
          }
        }
      }
      final rows =
          await (_db.select(_db.agentSkills)..where(
                (t) => t.bundledKey.isNotNull() & t.isDeleted.equals(false),
              ))
              .get();
      for (final row in rows) {
        if (!bundled.containsKey(row.name) && row.state != 'archived') {
          await commit(
            [
              SkillMutation(
                row.name,
                (await _loadPackage(row)).copyWith(state: SkillState.archived),
              ),
            ],
            actor: SkillActor.user,
            reason: 'bundled_update',
          );
        }
      }
    });
    await refresh(projectId: _projectId);
  });
}
