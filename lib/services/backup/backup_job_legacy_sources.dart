// SPDX-License-Identifier: MIT
part of 'backup_job_engine.dart';

extension _BackupLegacySources on BackupJobEngine {
  // Authority is the filtered snapshot row, not a recursive directory scan.
  // Guest/shared bytes may still be referenced by an older account database.
  // Never use suffix matching to adopt an arbitrary old installation's path.
  Future<({String path, String relative})?> _legacySource(
    BackupJobOperation operation,
    Directory root,
    String source,
    String sourceKind,
    Map<({String reason, String kind}), int> skipped,
  ) async {
    final app = await AppDirectories.getAppDataDirectory();
    final folder = sourceKind == 'attachment'
        ? 'attachments'
        : 'project_vaults';
    final legacy = p.join(app.path, folder);
    final current = root.absolute.path;
    // localPathFor also exposes native workspace blobs and mapped legacy
    // project/agent bytes to attachment rows. Ownership follows the partition,
    // not the row's historical storage category.
    final roots = <({String current, String shared, String accounts})>[
      for (final name in ['attachments', 'project_vaults', 'agent_workspaces'])
        (
          current: operation.identity.isGuest
              ? p.join(app.path, name)
              : p.join(
                  app.path,
                  name,
                  'accounts',
                  operation.identity.namespace,
                ),
          shared: p.join(app.path, name),
          accounts: p.join(app.path, name, 'accounts'),
        ),
      (
        current: operation.identity.isGuest
            ? p.join(app.path, 'workspace_v2', 'guest')
            : p.join(
                app.path,
                'workspace_v2',
                'accounts',
                operation.identity.namespace,
              ),
        shared: p.join(app.path, 'workspace_v2', 'guest'),
        accounts: p.join(app.path, 'workspace_v2', 'accounts'),
      ),
    ];
    void skip(String reason) {
      final key = (reason: reason, kind: sourceKind);
      skipped.update(key, (count) => count + 1, ifAbsent: () => 1);
    }

    // Reject traversal before normalization can erase a linked component.
    if (p.split(source).contains('..')) {
      skip('literal_outside_root');
      return null;
    }
    final candidates = <String>[];
    if (p.isAbsolute(source)) {
      candidates.add(source);
    } else {
      // Both root-relative and app-relative locators exist in retained data.
      final relative = p.normalize(source);
      if ([
        'attachments',
        'project_vaults',
        'agent_workspaces',
        'workspace_v2',
      ].contains(p.split(relative).firstOrNull)) {
        candidates.add(p.join(app.path, relative));
      } else {
        candidates.add(p.join(current, relative));
        if (operation.identity.isAuthenticated) {
          candidates.add(p.join(legacy, relative));
        }
      }
    }
    for (final candidate in candidates) {
      final normalized = await BackupOwnedPaths.platformPath(candidate);
      String? selectedRoot;
      for (final allowed in roots) {
        final inAccounts =
            p.equals(allowed.accounts, normalized) ||
            p.isWithin(allowed.accounts, normalized);
        if (operation.identity.isAuthenticated &&
            p.isWithin(allowed.current, normalized)) {
          selectedRoot = allowed.current;
          break;
        }
        if (!inAccounts && p.isWithin(allowed.shared, normalized)) {
          selectedRoot = allowed.shared;
          break;
        }
      }
      if (selectedRoot == null) {
        final inAccounts = roots.any(
          (allowed) =>
              p.equals(allowed.accounts, normalized) ||
              p.isWithin(allowed.accounts, normalized),
        );
        skip(
          inAccounts
              ? operation.identity.isGuest
                    ? 'guest_accounts_child'
                    : 'other_account'
              : 'literal_outside_root',
        );
        return null;
      }
      final file = File(normalized);
      try {
        await BackupOwnedPaths.requireUnlinked(normalized);
      } on BackupException {
        // This boundary owns the content-free counted exclusion diagnostic.
        skip('linked_source');
        return null;
      }
      if (!await file.exists()) continue;
      final allowedRoot = Directory(selectedRoot);
      final canonicalRoot = await allowedRoot.resolveSymbolicLinks();
      final canonicalSource = await file.resolveSymbolicLinks();
      if (!p.isWithin(canonicalRoot, canonicalSource)) {
        skip('canonical_outside_root');
        return null;
      }
      _requireCurrentOperation(operation);
      return (
        path: normalized,
        relative: p.relative(normalized, from: allowedRoot.path),
      );
    }
    skip('missing_source');
    return null;
  }
}
