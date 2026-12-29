// SPDX-License-Identifier: MIT
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

import '../../../core/database/database.dart';
import '../../../core/database/tables.dart' show SyncOperation;
import '../../../core/errors/exceptions.dart';
import '../../../core/local_data/local_data_identity.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../bounded_postgrest.dart';
import '../sync_encryption_service.dart';
import '../sync_identity_guard.dart';
import '../sync_log.dart';
import '../sync_queue_manager.dart';
import '../sync_remote_pager.dart';
import '../sync_types.dart';
import 'initial_sync_enqueuer.dart';

/// Queues, once, what an older build reported as synced after a Guest import
/// without sending it: live rows with neither a sync id nor a pending flag.
///
/// Runs only after a complete pull, so every live cloud chat already has a
/// local row with a sync id and every delete made elsewhere is applied. A row
/// whose creation time belongs to a live or deleted cloud row is a restored
/// copy of it and stays local.
final class UnsentImportRepair {
  UnsentImportRepair(
    this._db,
    this._queueManager,
    this._encryption,
    this._supabase,
    this._ownershipGuard,
    this._timeouts,
  );

  static const _doneKey = 'unsent_import_repair_v1';
  static const _choiceKey = 'legacy_guest_workspace_choice_v1';
  static const _unsent = "is_deleted = 0 AND COALESCE(sync_id, '') = ''";

  final AppDatabase _db;
  final SyncQueueManager _queueManager;
  final SyncEncryptionService _encryption;
  final SupabaseClient _supabase;
  final SyncIdentityGuard _ownershipGuard;
  final SyncTimeouts _timeouts;

  /// Whether rows were queued. They must be sent in this same cycle: a delete
  /// made elsewhere before the next one would keep a copy of the chat.
  /// A failure goes to [notApplied] and is tried again in the next cycle.
  Future<bool> run(
    String runId,
    void Function(Iterable<SyncQuarantinedRow>) notApplied,
  ) async {
    try {
      return await _run(runId) > 0;
    } on SyncOwnershipException {
      rethrow;
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.syncQueueMaintenanceFailed,
        fields: {'action': LogValue.token('repair_unsent_import')},
        error: SyncLog.unwrapCause(error),
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      notApplied([
        SyncQuarantinedRow(
          entityType: 'conversation',
          syncRef: SyncLog.ref(null),
          step: 'unsent_import_repair',
          summary: AppErrorCode.syncPullStateInvalid,
        ),
      ]);
      // What was queued before the failure is sent now all the same.
      return true;
    }
  }

  String _requireOwner() =>
      _ownershipGuard.requireOwnedAuthenticatedPartition();

  Future<int> _run(String runId) async {
    String key(String name) =>
        localDataPreferenceKey(_db.localDataIdentity, name);
    // Account preferences outlive sign-out, a restore and an update.
    final preferences = await SharedPreferences.getInstance();
    if (preferences.containsKey(key(_doneKey)) ||
        !const {
          'import_completed',
          'automatic_import_completed',
        }.contains(preferences.getString(key(_choiceKey)))) {
      return 0;
    }

    final folders = await _alreadyInCloud('folder');
    final projects = await _alreadyInCloud('folder', local: 'projects');
    final conversations = await _alreadyInCloud('conversation');
    _requireOwner();
    // Before the folders: an interruption then finds the same chats again.
    final queued =
        await _returnToFolders(folders) +
        await _sendProjects(projects, conversations) +
        await InitialSyncEnqueuer(_db).enqueueUnsent(
          exceptFolders: folders,
          exceptProjects: projects,
          exceptConversations: conversations,
        ) +
        // Last: it reads all memories of the cloud, and one may be unreadable.
        await _releaseRefusedEdits();
    if (!await preferences.setBool(key(_doneKey), true)) {
      throw StateError('Failed to record the unsent import repair');
    }
    AppLogger.instance.event(
      LogEvents.syncQueueMaintenanceObserved,
      fields: {
        'action': LogValue.token('repair_unsent_import'),
        'count': LogValue.count(queued),
        'skipped': LogValue.count(folders.length + conversations.length),
        'runRef': LogValue.ref(SyncLog.runRef(runId)),
      },
    );
    return queued;
  }

  /// Refused edits with base 0 become creates: the server counts from 1, so it
  /// never had them. A memory it knows by its UUID under another id takes that
  /// id instead and stays held: the next pull settles it as a conflict.
  Future<int> _releaseRefusedEdits() async {
    final edits = await _db
        .customSelect(
          'SELECT q.id, r.id AS row_id, uuid FROM sync_queue q JOIN ('
          "SELECT 'tool_data' AS type, NULL AS uuid, id, sync_id, is_deleted, "
          'conversation_id, NULL AS project_id FROM tool_data UNION ALL '
          "SELECT 'agent_memory', memory_uuid, id, sync_id, is_deleted, "
          'conversation_id, project_id FROM agent_memories) r '
          'ON r.type = q.entity_type AND r.id = q.entity_id '
          "WHERE q.operation = 'update' AND q.base_revision = 0 "
          "AND r.is_deleted = 0 AND r.sync_id != '' "
          'AND (r.conversation_id IS NULL OR r.conversation_id IN (SELECT id '
          "FROM conversations WHERE is_deleted = 0 AND kind = 'local')) "
          // Not of a deleted project, nor of a copy, which has no id.
          'AND (r.project_id IS NULL OR r.project_id IN (SELECT id FROM '
          "projects WHERE is_deleted = 0 AND sync_id != ''))",
        )
        .get();
    final memories = edits.any((edit) => edit.data['uuid'] != null);
    final cloud = {
      for (final deleted in [
        if (memories) ...const [true, false],
      ])
        await for (final (syncId, data) in _cloudRows(
          'agent_memory',
          'agent_memories',
          deleted,
        ))
          data['memory_uuid'] as String: syncId,
    };
    _requireOwner();
    for (final edit in edits) {
      if (cloud[edit.readNullable<String>('uuid')] case final syncId?) {
        await _queueManager.markRevisionConflictFailed(edit.read<int>('id'));
        await _db.customStatement(
          'UPDATE agent_memories SET sync_id = ? WHERE id = ?',
          [syncId, edit.read<int>('row_id')],
        );
      } else {
        await _db.customStatement(
          "UPDATE sync_queue SET operation = 'create', base_revision = NULL, "
          'has_attempted_write = 0, retry_count = 0, last_attempt = NULL, '
          "error_message = NULL WHERE id = ? AND operation = 'update'",
          [edit.read<int>('id')],
        );
      }
    }
    return edits.length;
  }

  /// Marks projects that an import before runtime sync left without id and flag:
  /// their chats would wait for ever. A folder shares the cloud row, and so the
  /// id, of its project. A chat of a restored [copies] project moves to the live
  /// original project or folder, or to none, unless the chat is a copy itself.
  Future<int> _sendProjects(Set<int> copies, Set<int> exceptChats) async {
    String original(String table) =>
        '(SELECT o.id FROM $table o JOIN projects c ON c.name = o.name '
        'AND c.created_at = o.created_at WHERE o.is_deleted = 0 '
        "AND o.sync_id != '' AND c.id = conversations.project_id LIMIT 1)";
    await _db.customStatement(
      'UPDATE conversations SET project_id = ${original('projects')}, '
      'folder_id = ${original('folders')} '
      'WHERE project_id IN (${copies.join(',')}) '
      'AND id NOT IN (${exceptChats.join(',')})',
    );
    // Before the folders: a folder with an id would make its project a copy.
    final marked = await _db.customUpdate(
      'UPDATE projects SET pending_sync = 1, local_revision = 1 WHERE $_unsent '
      'AND pending_sync = 0 AND id NOT IN (${copies.join(',')})',
      updates: {_db.projects},
    );
    final folders = await _db
        .customSelect(
          'SELECT f.id, p.sync_id FROM folders f JOIN projects p '
          "ON p.legacy_folder_id = f.id WHERE COALESCE(f.sync_id, '') = '' "
          'AND f.is_deleted = 0 AND p.is_deleted = 0 '
          'AND p.id NOT IN (${copies.join(',')})',
        )
        .get();
    for (final folder in folders) {
      // Ignored when the pull has already created a folder for the project.
      await _db.customStatement(
        'UPDATE OR IGNORE folders SET sync_id = ? WHERE id = ?',
        [
          folder.readNullable<String>('sync_id') ?? const Uuid().v4(),
          folder.read<int>('id'),
        ],
      );
    }
    return marked;
  }

  /// Queues, as an edit, every sent chat whose folder or project never was. The
  /// pull has already replaced the folder of a chat moved on another device.
  Future<int> _returnToFolders(Set<int> exceptFolders) =>
      _db.transaction(() async {
        final chats = await _db
            .customSelect(
              'SELECT id, sync_id FROM conversations WHERE is_deleted = 0 '
              "AND kind = 'local' AND sync_id != '' AND pending_sync = 0 "
              'AND (project_id IN (SELECT id FROM projects WHERE $_unsent) '
              'OR project_id IS NULL AND folder_id IN '
              '(SELECT id FROM folders WHERE $_unsent '
              'AND id NOT IN (${exceptFolders.join(',')})))',
            )
            .get();
        for (final chat in chats) {
          final id = chat.read<int>('id');
          await _db.customStatement(
            'UPDATE conversations SET pending_sync = 1, '
            'local_revision = local_revision + 1 WHERE id = ?',
            [id],
          );
          await _queueManager.enqueue(
            entityType: 'conversation',
            entityId: id,
            syncId: chat.read<String>('sync_id'),
            operation: SyncOperation.update,
          );
        }
        return chats.length;
      });

  /// Unsent rows of the [local] table that are a copy of a cloud row.
  /// The pull keeps a folder for every project, also of clients without them.
  Future<Set<int>> _alreadyInCloud(String entityType, {String? local}) async {
    final table = '${entityType}s';
    final source = local ?? table;
    final unsent = await _db
        .customSelect(
          'SELECT id, created_at FROM $source WHERE $_unsent'
          "${table == 'conversations' ? " AND kind = 'local'" : ''}",
        )
        .get();
    if (unsent.isEmpty) return const {};
    final cloud = {
      for (final row
          in await _db
              .customSelect("SELECT created_at FROM $table WHERE sync_id != ''")
              .get())
        row.read<int>('created_at'),
    };
    await for (final (_, data) in _cloudRows(entityType, table, true)) {
      final created = DateTime.parse(data['created_at'] as String);
      cloud.add(created.millisecondsSinceEpoch ~/ 1000);
    }
    return {
      for (final row in unsent)
        if (cloud.contains(row.read<int>('created_at'))) row.read<int>('id'),
    };
  }

  Stream<(String, Map<String, dynamic>)> _cloudRows(
    String entityType,
    String table,
    bool deleted,
  ) async* {
    await for (final page in SyncRemotePager.pages(
      buildQuery: () => _supabase
          .from('sync_$table')
          .select()
          .eq('user_id', _requireOwner())
          .eq('is_deleted', deleted),
      boundPage: (operation) => boundedRemote(
        operation,
        event: LogEvents.syncPullTimedOut,
        within: _timeouts.read,
        fields: {'entityType': LogValue.token(entityType)},
      ),
    )) {
      for (final row in page) {
        final data = await _encryption.decryptJson(
          EncryptedSyncData(
            encryptedContent: row['encrypted_data'] as String,
            nonce: row['nonce'] as String,
          ),
          context: SyncCiphertextContext(
            ownerUserId: _requireOwner(),
            recordType: 'sync_$table',
            recordId: row['sync_id'] as String,
            revision: row['revision'] as int? ?? 1,
          ),
        );
        yield (row['sync_id'] as String, data);
      }
    }
  }
}
