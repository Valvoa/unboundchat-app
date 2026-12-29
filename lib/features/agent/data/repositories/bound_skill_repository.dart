// SPDX-License-Identifier: MIT
part of 'agent_skill_store_repository.dart';

/// Captured scope plus acknowledged own writes; external changes stay fenced.
final class _BoundSkillRepository implements SkillRepository {
  _BoundSkillRepository(
    this._owner,
    this._projectId,
    Map<String, SkillPackage> global,
    Map<String, SkillPackage> projects,
  ) : _global = Map.unmodifiable(global.map((k, v) => MapEntry(k, _freeze(v)))),
      _projects = Map.unmodifiable(
        projects.map((k, v) => MapEntry(k, _freeze(v))),
      );

  final DriftSkillRepository _owner;
  final int? _projectId;
  final Map<String, SkillPackage> _global;
  final Map<String, SkillPackage> _projects;
  final Map<String, SkillPackage> _own = {};

  Map<String, SkillPackage> get _expected => {..._global, ..._own};

  static Object? _freezeValue(Object? value) => switch (value) {
    Map value => Map<String, Object?>.unmodifiable({
      for (final entry in value.entries)
        entry.key as String: _freezeValue(entry.value),
    }),
    List value => List<Object?>.unmodifiable(value.map(_freezeValue)),
    _ => value,
  };

  static SkillPackage _freeze(SkillPackage package) => package.copyWith(
    frontmatter: _freezeValue(package.frontmatter) as Map<String, Object?>,
    skillMdSource: package.skillMdSource,
  );

  static SkillPackage _withHead(
    SkillPackage package, {
    bool? pinned,
    SkillProvenance? provenance,
  }) => SkillPackage(
    name: package.name,
    category: package.category,
    frontmatter: package.frontmatter,
    body: package.body,
    skillMdSource: package.skillMdSource,
    files: package.files,
    provenance: provenance ?? package.provenance,
    state: package.state,
    pinned: pinned ?? package.pinned,
    viewCount: package.viewCount,
    useCount: package.useCount,
    patchCount: package.patchCount,
    createdAt: package.createdAt,
    updatedAt: package.updatedAt,
    lastViewedAt: package.lastViewedAt,
    lastUsedAt: package.lastUsedAt,
    lastPatchedAt: package.lastPatchedAt,
  );

  void _requireScope(int? projectId) {
    if (projectId != null && projectId != _projectId) {
      throw const FormatException(
        'A skill snapshot cannot change project scope.',
      );
    }
  }

  @override
  SkillPackage? getPackage(String name) =>
      _projects[name] ?? _own[name] ?? _global[name];
  @override
  Iterable<String> listNames() => {
    ..._global.keys,
    ..._own.keys,
    ..._projects.keys,
  };
  @override
  Future<void> refresh({int? projectId}) async => _requireScope(projectId);
  @override
  Future<SkillRepository> snapshotForScope({int? projectId}) async {
    _requireScope(projectId);
    return this;
  }

  @override
  Future<List<SkillPackage>> all({
    bool includeArchived = false,
    int? projectId,
  }) async {
    _requireScope(projectId);
    return [
      for (final name in listNames())
        if (includeArchived || getPackage(name)!.state != SkillState.archived)
          getPackage(name)!,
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
  }) => _commit(
    mutations,
    actor: actor,
    reason: reason,
    learningJobId: learningJobId,
    runId: runId,
  );

  Future<SkillCommitResult> _commit(
    List<SkillMutation> mutations, {
    required SkillActor actor,
    required String reason,
    int? learningJobId,
    int? runId,
    bool detachBundled = false,
  }) async {
    // Freeze before the first await: caller-owned maps cannot alter the bytes
    // submitted to the transaction or later exposed as acknowledged content.
    final frozen = [
      for (final mutation in mutations)
        SkillMutation(
          mutation.name,
          mutation.package == null ? null : _freeze(mutation.package!),
        ),
    ];
    final expected = Map<String, SkillPackage>.unmodifiable(_expected);
    final result = await _owner._commitAgainst(
      frozen,
      actor: actor,
      reason: reason,
      learningJobId: learningJobId,
      runId: runId,
      expected: expected,
      projectNames: _projects.keys.toSet(),
      projectId: _projectId,
      strictSnapshot: true,
      detachBundled: detachBundled,
    );
    for (final mutation in frozen) {
      if (!result.changedNames.contains(mutation.name) ||
          !result.versions.containsKey(mutation.name)) {
        continue;
      }
      final package =
          mutation.package ??
          expected[mutation.name]!.copyWith(state: SkillState.archived);
      _own[mutation.name] = _freeze(package);
    }
    return result;
  }

  @override
  Future<void> recordView(String name) => _owner._recordLocalCounter(
    name,
    use: false,
    expectedGlobal: _expected[name],
    projectScoped: _projects.containsKey(name),
  );
  @override
  Future<void> recordUse(String name) => _owner._recordLocalCounter(
    name,
    use: true,
    expectedGlobal: _expected[name],
    projectScoped: _projects.containsKey(name),
  );
  @override
  Future<List<SkillVersionInfo>> versions(String name) => _owner.versions(name);
  @override
  Future<SkillPackage?> versionSnapshot(String name, int versionNumber) =>
      _owner.versionSnapshot(name, versionNumber);
  @override
  Future<SkillCommitResult> rollback(
    String name,
    int versionNumber, {
    required SkillActor actor,
  }) async {
    final package = await versionSnapshot(name, versionNumber);
    if (package == null) {
      throw const FormatException('Skill revision not found.');
    }
    return commit(
      [SkillMutation(name, package)],
      actor: actor,
      reason: 'rollback',
    );
  }

  SkillPackage _requirePackage(String name) =>
      getPackage(name) ?? (throw const FormatException('Skill not found.'));
  @override
  Future<void> setPinned(String name, bool pinned) async {
    await commit(
      [SkillMutation(name, _withHead(_requirePackage(name), pinned: pinned))],
      actor: SkillActor.user,
      reason: 'user_edit',
    );
  }

  @override
  Future<void> setState(String name, SkillState state) async {
    await commit(
      [SkillMutation(name, _requirePackage(name).copyWith(state: state))],
      actor: SkillActor.user,
      reason: 'user_edit',
    );
  }

  @override
  Future<SkillPackage> adopt(String name) async {
    final package = _withHead(
      _requirePackage(name),
      provenance: SkillProvenance.user,
    );
    await _commit(
      [SkillMutation(name, package)],
      actor: SkillActor.user,
      reason: 'adopt',
      detachBundled: true,
    );
    return getPackage(name)!;
  }

  @override
  Future<SkillPackage> importPackage(
    SkillPackage package, {
    required SkillProvenance provenance,
  }) async {
    if (getPackage(package.name) != null) {
      throw const FormatException('A skill with this name already exists.');
    }
    final imported = _withHead(package, provenance: provenance);
    await commit(
      [SkillMutation(package.name, imported)],
      actor: SkillActor.user,
      reason: 'import',
    );
    return getPackage(package.name)!;
  }

  @override
  Stream<List<SkillPackage>> watchAll({bool includeArchived = false}) =>
      Stream.fromFuture(all(includeArchived: includeArchived));
}
