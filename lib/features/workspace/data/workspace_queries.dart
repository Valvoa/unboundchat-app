// SPDX-License-Identifier: MIT
part of 'drift_workspace_file_store.dart';

const _workspaceEntryColumns =
    'file_uuid, path, mime_type, size_bytes, current_revision, content_hash, '
    'updated_at, origin';

final class _WorkspaceSqlScope {
  const _WorkspaceSqlScope(this.where, this.variables);
  final String where;
  final List<Variable> variables;
}

extension _WorkspaceQueries on DriftWorkspaceFileStore {
  Future<WorkspaceEntry?> _stat(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
  ) async {
    _scopeId(scope, path);
    if (path.relative.isEmpty) {
      return WorkspaceEntry(
        fileUuid: '',
        path: path,
        kind: WorkspaceEntryKind.directory,
        sizeBytes: 0,
        revision: 0,
        updatedAt: DateTime.fromMillisecondsSinceEpoch(0),
      );
    }
    if (await _isLegacy(path)) {
      final file = await legacyProjects.find(scope.projectId!, path);
      return file == null ? null : legacyProjects.entry(file);
    }
    final file = await _find(scope, path);
    if (file != null) return _entry(file);
    final children = await list(scope, path, limit: 1);
    if (children.isEmpty) return null;
    return WorkspaceEntry(
      fileUuid: '',
      path: path,
      kind: WorkspaceEntryKind.directory,
      sizeBytes: 0,
      revision: 0,
      updatedAt: DateTime.fromMillisecondsSinceEpoch(0),
    );
  }

  Future<WorkspaceFile?> _find(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    bool includeCachedText = false,
  }) async {
    final id = _scopeId(scope, path);
    if (path.relative.isEmpty) return null;
    final predicates = ['scope = ?', 'path = ?', 'is_deleted = 0'];
    final variables = <Variable>[
      Variable(path.mount.name),
      Variable(path.relative),
    ];
    if (path.mount == WorkspaceMount.chat) {
      predicates.add('conversation_id = ?');
      variables.add(Variable(id!));
    } else if (path.mount == WorkspaceMount.project) {
      predicates.add('project_id = ?');
      variables.add(Variable(id!));
    }
    // Never hydrate extracted content for metadata, byte reads or CAS. For
    // text consumers SQLite admits encoded bytes before transferring a string
    // to Dart: length(TEXT) counts characters and is insufficient for Unicode.
    final columns = db.workspaceFiles.$columns
        .where(
          (column) =>
              column.name != 'extracted_text' && column.name != 'metadata',
        )
        .map((column) => column.name)
        .join(', ');
    final cache = includeCachedText
        ? 'CASE WHEN length(CAST(extracted_text AS BLOB)) <= ${WorkspaceTextReader.maxSourceBytes} THEN extracted_text ELSE NULL END'
        : 'NULL';
    final rejected = includeCachedText
        ? 'COALESCE(length(CAST(extracted_text AS BLOB)) > ${WorkspaceTextReader.maxSourceBytes}, 0)'
        : '0';
    final row = await db
        .customSelect(
          'SELECT $columns, NULL AS metadata, $cache AS extracted_text, $rejected AS cache_rejected '
          'FROM workspace_files WHERE ${predicates.join(' AND ')} LIMIT 1',
          variables: variables,
          readsFrom: {db.workspaceFiles},
        )
        .getSingleOrNull();
    if (row == null) return null;
    if (row.read<int>('cache_rejected') != 0) {
      throw const WorkspaceException(AppErrorCode.workspaceTooLarge);
    }
    return db.workspaceFiles.map(row.data);
  }

  // Must run inside the metadata transaction: a native candidate's preflight
  // cannot reserve the implicit directories on either side of its path.
  Future<void> _requireFilePathAvailable(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    int? excludingId,
  }) async {
    final id = _scopeId(scope, path);
    final parts = path.relative.split('/');
    final ancestors = [
      for (var i = 1; i < parts.length; i++) parts.take(i).join('/'),
    ];
    final ancestorClause = ancestors.isEmpty
        ? ''
        : " OR path COLLATE BINARY IN (${List.filled(ancestors.length, '?').join(',')})";
    final conflict = await db
        .customSelect(
          'SELECT id FROM workspace_files WHERE scope=? AND project_id IS ? '
          'AND conversation_id IS ? AND is_deleted=0 AND id IS NOT ? '
          'AND ((path >= ? COLLATE BINARY AND path < ? COLLATE BINARY)'
          '$ancestorClause) LIMIT 1',
          variables: [
            Variable(path.mount.name),
            Variable<int>(path.mount == WorkspaceMount.project ? id : null),
            Variable<int>(path.mount == WorkspaceMount.chat ? id : null),
            Variable<int>(excludingId),
            Variable('${path.relative}/'),
            Variable('${path.relative}0'),
            for (final ancestor in ancestors) Variable(ancestor),
          ],
          readsFrom: {db.workspaceFiles},
        )
        .getSingleOrNull();
    if (conflict == null) return;
    const error = WorkspaceException(AppErrorCode.workspaceRevisionConflict);
    AppLogger.instance.event(
      LogEvents.agentWorkspaceFileMutationDegraded,
      fields: {
        'reason': LogValue.token('path_prefix_conflict'),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(error.errorCode),
      },
    );
    throw error;
  }

  _WorkspaceSqlScope _descendantScope(
    WorkspaceScopeBinding scope,
    WorkspacePath root, {
    bool includeRoot = false,
  }) {
    final owner = _scopeId(scope, root);
    final predicates = ['scope = ?', 'is_deleted = 0'];
    final variables = <Variable>[Variable(root.mount.name)];
    if (root.mount == WorkspaceMount.project) {
      predicates.add('project_id = ?');
      variables.add(Variable(owner!));
    } else if (root.mount == WorkspaceMount.chat) {
      predicates.add('conversation_id = ?');
      variables.add(Variable(owner!));
    }
    void subtree(String relative, {bool exclude = false}) {
      // Binary ranges preserve case and literal '%'/'_' path characters.
      // Slash is immediately followed by '0' in SQLite's BINARY collation.
      const range = '(path >= ? COLLATE BINARY AND path < ? COLLATE BINARY)';
      predicates.add(
        exclude
            ? 'NOT (path = ? OR $range)'
            : includeRoot
            ? '(path = ? OR $range)'
            : range,
      );
      if (exclude || includeRoot) variables.add(Variable(relative));
      variables.addAll([Variable('$relative/'), Variable('${relative}0')]);
    }

    if (root.relative.isNotEmpty) subtree(root.relative);
    for (final hidden in const [
      '/chat/.tool_results',
      '/chat/.images',
      '/project/.skills',
    ]) {
      final path = WorkspacePath.parse(hidden);
      if (root.mount == path.mount && !root.isWithin(path)) {
        subtree(path.relative, exclude: true);
      }
    }
    return _WorkspaceSqlScope(predicates.join(' AND '), variables);
  }

  void _listingLimit(int limit) {
    if (limit < 1 || limit > 5001) {
      throw const WorkspaceException(AppErrorCode.workspacePathInvalid);
    }
  }

  WorkspaceEntry _queryEntry(QueryRow row, WorkspaceMount mount) =>
      WorkspaceEntry(
        fileUuid: row.read<String>('file_uuid'),
        path: WorkspacePath.parse('/${mount.name}/${row.read<String>('path')}'),
        kind: WorkspaceEntryKind.file,
        mimeType: row.readNullable<String>('mime_type'),
        sizeBytes: row.read<int>('size_bytes'),
        revision: row.read<int>('current_revision'),
        contentHash: row.readNullable<String>('content_hash'),
        updatedAt: row.read<DateTime>('updated_at'),
        lastWriter: WorkspaceActor.values
            .where((actor) => actor.name == row.read<String>('origin'))
            .firstOrNull,
      );

  Selectable<QueryRow> _listingQuery(
    WorkspaceScopeBinding scope,
    WorkspacePath root, {
    required bool recursive,
    required int limit,
    bool includeRoot = false,
    String? afterPath,
  }) {
    final bounds = _descendantScope(scope, root, includeRoot: includeRoot);
    if (recursive) {
      return db.customSelect(
        'SELECT $_workspaceEntryColumns FROM workspace_files '
        'WHERE ${bounds.where} ORDER BY path COLLATE BINARY LIMIT ?',
        variables: [...bounds.variables, Variable(limit)],
        readsFrom: {db.workspaceFiles},
      );
    }
    final prefixLength = root.relative.isEmpty
        ? 0
        : root.relative.runes.length + 1;
    final rest = 'substr(path, ${prefixLength + 1})';
    final child =
        "CASE WHEN instr($rest, '/') = 0 THEN path "
        "ELSE substr(path, 1, $prefixLength + instr($rest, '/') - 1) END";
    return db.customSelect(
      'SELECT ${_workspaceEntryColumns.split(', ').map((column) => 'w.$column').join(', ')}, listing.child_path, listing.newest '
      'FROM workspace_files w JOIN ('
      'SELECT MIN(id) AS representative_id, $child AS child_path, '
      'MAX(updated_at) AS newest FROM workspace_files '
      'WHERE ${bounds.where} GROUP BY child_path '
      '${afterPath == null ? '' : 'HAVING child_path > ? COLLATE BINARY '}'
      'ORDER BY child_path COLLATE BINARY LIMIT ?'
      ') listing ON w.id = listing.representative_id '
      'ORDER BY listing.child_path COLLATE BINARY',
      variables: [
        ...bounds.variables,
        if (afterPath != null) Variable(afterPath),
        Variable(limit),
      ],
      readsFrom: {db.workspaceFiles},
    );
  }

  Future<WorkspaceFolderPage> _folderPage(
    WorkspaceScopeBinding scope,
    WorkspacePath root, {
    WorkspaceFolderCursor? after,
    required int limit,
  }) async {
    _scopeId(scope, root);
    if (limit < 1 || limit > 500) {
      throw const WorkspaceException(AppErrorCode.workspacePathInvalid);
    }
    if (await _isLegacy(root)) {
      return legacyProjects.folderPage(
        db,
        scope.projectId!,
        root,
        after: after,
        limit: limit,
      );
    }
    final bounds = _descendantScope(scope, root);
    final unicode = await db
        .customSelect(
          "SELECT 1 FROM workspace_files WHERE ${bounds.where} AND path GLOB '*[^ -~]*' LIMIT 1",
          variables: bounds.variables,
          readsFrom: {db.workspaceFiles},
        )
        .getSingleOrNull();
    if (unicode != null) {
      return selectUnicodeWorkspaceFolderPage(
        after: after,
        limit: limit,
        readChunk: (cursor) async => [
          for (final row in await _listingQuery(
            scope,
            root,
            recursive: false,
            limit: 500,
            afterPath: cursor,
          ).get())
            _listedEntry(row, root.mount, false),
        ],
      );
    }

    final prefix = root.relative.isEmpty ? 0 : root.relative.runes.length + 1;
    final rest = 'substr(path, ${prefix + 1})';
    final child =
        "CASE WHEN instr($rest, '/') = 0 THEN path "
        "ELSE substr(path, 1, $prefix + instr($rest, '/') - 1) END";
    final cursor = after == null
        ? ''
        : 'WHERE (kind_order, sort_name COLLATE NOCASE, child_path COLLATE BINARY) > (?, ?, ?)';
    final rows = await db
        .customSelect(
          'WITH children AS ('
          'SELECT MIN(id) representative_id, $child child_path, '
          "MAX(instr($rest, '/') > 0) is_directory, MAX(updated_at) newest "
          'FROM workspace_files WHERE ${bounds.where} GROUP BY child_path), '
          'ordered AS (SELECT *, substr(child_path, ${prefix + 1}) sort_name, '
          '(1 - is_directory) kind_order FROM children) '
          'SELECT ${_workspaceEntryColumns.split(', ').map((c) => 'w.$c').join(', ')}, '
          'listing.child_path, listing.newest FROM workspace_files w JOIN ('
          'SELECT * FROM ordered '
          '$cursor '
          'ORDER BY kind_order, sort_name COLLATE NOCASE, child_path COLLATE BINARY LIMIT ?'
          ') listing ON w.id = listing.representative_id '
          'ORDER BY listing.kind_order, listing.sort_name COLLATE NOCASE, listing.child_path COLLATE BINARY',
          variables: [
            ...bounds.variables,
            if (after != null) ...[
              Variable(after.directory ? 0 : 1),
              Variable(after.name),
              Variable(after.path),
            ],
            Variable(limit + 1),
          ],
          readsFrom: {db.workspaceFiles},
        )
        .get();
    final entries = [
      for (final row in rows.take(limit)) _listedEntry(row, root.mount, false),
    ];
    final last = entries.lastOrNull;
    return WorkspaceFolderPage(
      entries: entries,
      next: rows.length > limit && last != null
          ? WorkspaceFolderCursor(
              directory: last.kind == WorkspaceEntryKind.directory,
              name: last.path.name,
              path: last.path.relative,
            )
          : null,
    );
  }

  Stream<void> _folderChanges(WorkspaceScopeBinding scope, WorkspacePath root) {
    _scopeId(scope, root);
    // Invalidation carries no file data. Include the migration switch so a live
    // folder follows its backend when legacy project files finish migrating.
    return db
        .customSelect(
          'SELECT 1',
          readsFrom: {db.workspaceFiles, db.projectFiles, db.appDataMigrations},
        )
        .watch()
        .map((_) {});
  }

  Future<List<WorkspaceEntry>> _list(
    WorkspaceScopeBinding scope,
    WorkspacePath root, {
    required bool recursive,
    required int limit,
  }) async {
    _scopeId(scope, root);
    _listingLimit(limit);
    if (await _isLegacy(root)) {
      return legacyProjects.list(scope.projectId!, root, limit: limit);
    }
    final rows = await _listingQuery(
      scope,
      root,
      recursive: recursive,
      limit: limit,
    ).get();
    return [for (final row in rows) _listedEntry(row, root.mount, recursive)];
  }

  WorkspaceEntry _listedEntry(
    QueryRow row,
    WorkspaceMount mount,
    bool recursive,
  ) {
    final entry = _queryEntry(row, mount);
    if (recursive || row.read<String>('child_path') == entry.path.relative) {
      return entry;
    }
    return WorkspaceEntry(
      fileUuid: '',
      path: WorkspacePath.parse(
        '/${mount.name}/${row.read<String>('child_path')}',
      ),
      kind: WorkspaceEntryKind.directory,
      sizeBytes: 0,
      revision: 0,
      updatedAt: row.read<DateTime>('newest'),
    );
  }

  Stream<List<WorkspaceEntry>> _watchFiles(
    WorkspaceScopeBinding scope,
    WorkspacePath root, {
    required int limit,
  }) async* {
    _scopeId(scope, root);
    _listingLimit(limit);
    if (await _isLegacy(root)) {
      yield* legacyProjects.repository
          .watchWorkspaceFiles(
            scope.projectId!,
            limit: limit,
            fileName: root.relative.isEmpty ? null : root.name,
          )
          .map(
            (rows) => rows
                .map(legacyProjects.entry)
                .where((entry) => entry.path.isWithin(root))
                .take(limit)
                .toList(),
          )
          .distinct(sameWorkspaceEntries);
      return;
    }
    yield* _listingQuery(
          scope,
          root,
          recursive: true,
          limit: limit,
          includeRoot: true,
        )
        .watch()
        .map((rows) => [for (final row in rows) _queryEntry(row, root.mount)])
        .distinct(sameWorkspaceEntries);
  }

  Stream<List<WorkspaceEntry>> _watch(
    WorkspaceScopeBinding scope,
    WorkspacePath root,
  ) async* {
    _scopeId(scope, root);
    if (await _isLegacy(root)) {
      yield* _watchFiles(
        scope,
        root,
        limit: 500,
      ).distinct(sameWorkspaceEntries);
      return;
    }
    yield* _listingQuery(scope, root, recursive: false, limit: 500)
        .watch()
        .map(
          (rows) => [
            for (final row in rows) _listedEntry(row, root.mount, false),
          ],
        )
        .distinct(sameWorkspaceEntries);
  }

  Future<int> _countDescendants(
    WorkspaceScopeBinding scope,
    WorkspacePath root,
  ) async {
    _scopeId(scope, root);
    if (await _isLegacy(root)) {
      return (await legacyProjects.list(scope.projectId!, root)).length;
    }
    return _countScoped(_descendantScope(scope, root));
  }

  Future<int> _countScoped(_WorkspaceSqlScope bounds) async =>
      (await db
              .customSelect(
                'SELECT COUNT(*) AS total FROM workspace_files WHERE ${bounds.where}',
                variables: bounds.variables,
                readsFrom: {db.workspaceFiles},
              )
              .getSingle())
          .read<int>('total');

  Future<int> _deleteDescendants(
    WorkspaceScopeBinding scope,
    WorkspacePath root, {
    required WorkspaceActor actor,
    int? expectedCount,
  }) => storage.runAdmitted(() async {
    _scopeId(scope, root);
    if (await _isLegacy(root)) {
      // Legacy files share the repository's mutation admission and transaction.
      return db.transaction(() async {
        final files = await legacyProjects.list(scope.projectId!, root);
        if (expectedCount != null && files.length != expectedCount) {
          throw const WorkspaceException(
            AppErrorCode.workspaceRevisionConflict,
          );
        }
        var removed = 0;
        for (final file in files) {
          if (await legacyProjects.delete(
            scope.projectId!,
            file.path,
            actor,
            expectation: WorkspaceFileExpectation.revision(
              file.revision,
              fileUuid: file.fileUuid,
            ),
          )) {
            removed++;
          }
        }
        return removed;
      });
    }
    if (_privateBackend != null) {
      if (expectedCount != null &&
          await _countScoped(_descendantScope(scope, root)) != expectedCount) {
        throw const WorkspaceException(AppErrorCode.workspaceRevisionConflict);
      }
      storage.checkReadCurrent();
      final result = await _privateBackend.deleteDescendants(
        scope: PrivateWorkspaceScope.values.byName(root.mount.name),
        scopeId: _scopeId(scope, root),
        path: root.relative,
        database: db,
        mutation: PrivateWorkspaceDeletion(
          actor: PrivateWorkspaceActor.values.byName(actor.name),
          changedAt: DateTime.now(),
        ),
        expectedCount: expectedCount,
        checkCurrent: storage.checkReadCurrent,
      );
      storage.checkReadCurrent();
      return result;
    }
    return db.transaction(() async {
      final bounds = _descendantScope(scope, root);
      // A physical backend cannot tombstone engine-owned references. Probe
      // lexically reserved tags before the first feature mutation.
      final reserved = await db
          .customSelect(
            "SELECT storage_path FROM workspace_files WHERE ${bounds.where} "
            "AND lower(ltrim(storage_path)) LIKE 'private-file%' LIMIT 1",
            variables: bounds.variables,
            readsFrom: {db.workspaceFiles},
          )
          .get();
      for (final row in reserved) {
        _refusePrivatePhysical(row.read<String>('storage_path'));
      }
      if (expectedCount != null &&
          await _countScoped(bounds) != expectedCount) {
        throw const WorkspaceException(AppErrorCode.workspaceRevisionConflict);
      }
      final now = DateTime.now();
      return db.customUpdate(
        'UPDATE workspace_files SET is_deleted = 1, deleted_at = ?, '
        'deleted_by = ?, updated_at = ?, '
        'local_revision = CASE WHEN pending_sync THEN local_revision ELSE local_revision + 1 END, '
        "pending_sync = 1, sync_disposition = 'eligible' WHERE ${bounds.where}",
        variables: [
          Variable(now),
          Variable(actor.name),
          Variable(now),
          ...bounds.variables,
        ],
        updates: {db.workspaceFiles},
      );
    });
  });
}
