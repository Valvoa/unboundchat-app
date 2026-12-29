// SPDX-License-Identifier: MIT
part of 'runtime_v2_sync_service.dart';

extension _RuntimeV2SyncDependencies on RuntimeV2SyncService {
  /// A local miss proves nothing about the cloud graph. Only an authenticated
  /// successful read proving absence/deletion lets this cursor pass the child.
  /// No server mutation or local-byte deletion is authorized by this probe.
  Future<bool> _skipRemoteWorkspaceOrphan(
    String table,
    String parentSyncId,
    String childSyncId,
  ) async {
    if (parentSyncId.trim().isEmpty) {
      throw const FormatException('Empty remote parent identity');
    }
    final owner = _owner();
    final parent = await _remoteRead(
      _supabase
          .from(table)
          .select()
          .eq('user_id', owner)
          .eq('sync_id', parentSyncId)
          .maybeSingle(),
      'workspace_file',
    );
    _owner();
    if (parent != null && parent['is_deleted'] != true) {
      // An attachment can exist forever after its message was removed. Follow
      // only cleartext foreign keys; a malformed parent is never deletion proof.
      final relation = switch (table) {
        'sync_attachments' => ('sync_messages', 'message_sync_id'),
        'sync_messages' => ('sync_conversations', 'conversation_sync_id'),
        _ => null,
      };
      if (relation == null) return false;
      final ancestor = parent[relation.$2];
      if (ancestor is! String || ancestor.isEmpty) return false;
      return _skipRemoteWorkspaceOrphan(relation.$1, ancestor, childSyncId);
    }
    AppLogger.instance.event(
      LogEvents.syncParentResolutionDegraded,
      fields: {
        'entityType': LogValue.token('workspace_file'),
        'entityRef': LogValue.ref(LogRef.uuid(childSyncId)),
        'parentRef': LogValue.ref(LogRef.uuid(parentSyncId)),
        'relation': LogValue.token(table),
        'reason': LogValue.token(
          parent == null ? 'parent_absent_remote' : 'parent_tombstoned',
        ),
        'disposition': LogValue.token('skip_local_pull'),
      },
      releaseVisible: true,
    );
    return true;
  }
}
