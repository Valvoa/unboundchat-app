// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';
import 'package:path/path.dart' as p;
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

import '../../core/network/http_client_factory.dart';
import '../../core/database/database.dart';
import '../../core/database/runtime_v2_sync_identity.dart';
import '../../core/errors/exceptions.dart';
import '../../core/local_data/local_data_partition_controller.dart';
import '../../core/utils/log_ref.dart';
import '../../features/workspace/data/workspace_history.dart';
import '../../features/workspace/data/workspace_storage_paths.dart';
import '../../features/workspace/domain/workspace_file_store.dart';
import '../../features/tasks/data/tasks_repository.dart';
import '../../features/agent/domain/skills/skill_package_hash.dart';
import '../../features/agent/domain/skills/skill_stock_lineage.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'bounded_postgrest.dart';
import 'presigned_s3_blob_store.dart';
import 'remote_blob_store.dart';
import 'runtime_v2_sync_payload.dart';
import 'runtime_v2_sync_outcome.dart';
import 'sync_types.dart';
import 'sync_queue_manager.dart';
import 'sync_generation_reconciliation.dart'
    show deleteRetiredWorkspaceCleanupIntents;
import '../../core/database/tables.dart' show SyncOperation;

export 'runtime_v2_sync_outcome.dart';
import 'runtime_v2_sync_revision.dart';
import 'sync_edit_order.dart';
import 'sync_encryption_service.dart';
import 'sync_identity_guard.dart';
import 'sync_pipeline/cursor_manager.dart';
import 'sync_pipeline/sync_push_diagnostics.dart';
import 'sync_push_refresh_failure.dart';
import 'sync_remote_pager.dart';

part 'runtime_v2_sync_push.dart';
part 'runtime_v2_sync_push_queue.dart';
part 'runtime_v2_sync_pull.dart';
part 'runtime_v2_sync_dependencies.dart';
part 'runtime_v2_sync_ciphertext.dart';
part 'runtime_v2_sync_conflict.dart';
part 'runtime_v2_sync_identity.dart';
part 'runtime_v2_sync_repair.dart';
part 'runtime_v2_sync_graph.dart';
part 'runtime_v2_sync_paths.dart';
part 'runtime_v2_sync_memory.dart';
part 'runtime_v2_sync_skill_names.dart';

const _runtimeV2SyncMaxBlobBytes = 25 * 1024 * 1024;
const _runtimeV2SyncTypes = <String>[
  'project',
  'agent_skill',
  'agent_skill_file',
  'task',
  'workspace_file',
];

String _runtimeV2Table(String type) => switch (type) {
  'project' => 'sync_folders',
  'agent_skill' => 'sync_agent_skills',
  'agent_skill_file' => 'sync_agent_skill_files',
  'task' => 'sync_tasks',
  'workspace_file' => 'sync_workspace_files',
  _ => throw ArgumentError.value(type, 'type'),
};

DateTime? _runtimeV2Date(Object? value) =>
    value is String ? DateTime.tryParse(value)?.toUtc() : null;

DateTime _runtimeV2RequiredDate(Object? value, String field) =>
    _runtimeV2Date(value) ?? (throw FormatException('Invalid $field'));

String _runtimeV2RequiredString(Map<String, dynamic> data, String field) {
  final value = data[field];
  if (value is! String || value.isEmpty) {
    throw FormatException('Invalid $field');
  }
  return value;
}

/// Syncs only the new runtime-v2 entities through the existing encrypted cloud.
///
/// Sync identities and remote revisions are checked before every local write.
/// Two devices' edits of one row settle by newest edit (see
/// `runtime_v2_sync_conflict.dart`); a damaged row holds its cursor so it can
/// be retried safely.
class RuntimeV2SyncService {
  RuntimeV2SyncService({
    required AppDatabase db,
    required SyncEncryptionService encryption,
    required SupabaseClient supabase,
    required SyncIdentityGuard ownershipGuard,
    required CursorManager cursors,
    required Future<int?> Function() storedResetGeneration,
    HttpClientFactory httpClientFactory = createHttpClient,
    RemoteBlobStore? blobStore,
    WorkspaceStoragePaths? workspaceStorage,
    LocalDataWorkAdmissionBarrier? workspaceAdmission,
    Future<TaskReminderReconciliationReport> Function()? reconcileTaskReminders,
    SyncTimeouts timeouts = const SyncTimeouts(),
  }) : _db = db,
       _encryption = encryption,
       _supabase = supabase,
       _ownershipGuard = ownershipGuard,
       _cursors = cursors,
       _storedResetGeneration = storedResetGeneration,
       _reconcileTaskReminders = reconcileTaskReminders,
       _blobStore =
           blobStore ??
           PresignedS3BlobStore(
             httpClientFactory: httpClientFactory,
             supabase: supabase,
           ),
       _workspaceStorage = workspaceStorage,
       _workspaceAdmission = workspaceAdmission,
       _workspaceAdmissionGeneration = workspaceAdmission?.graphGeneration,
       _timeouts = timeouts;

  final AppDatabase _db;
  final SyncEncryptionService _encryption;
  final SupabaseClient _supabase;
  final SyncIdentityGuard _ownershipGuard;
  final CursorManager _cursors;
  final Future<TaskReminderReconciliationReport> Function()?
  _reconcileTaskReminders;

  /// Rechecks native qualification even when the task change cursor is idle.
  Future<RuntimeV2SyncOutcome> reconcileDeviceTaskReminders() async {
    _owner();
    final result = await _reconcileTaskReminders?.call();
    _owner();
    return RuntimeV2SyncOutcome(
      unavailableDeviceReminders: result?.unavailableCount ?? 0,
      deviceReminderRetryCount: result?.retryCount ?? 0,
    );
  }

  final Future<int?> Function() _storedResetGeneration;
  int _remoteCleanupPendingCount = 0;

  /// Throws [deviceSyncStopped] once device sync is off. The cycle owner sets it.
  Future<void> Function()? requireSyncOn;
  final RemoteBlobStore _blobStore;
  final WorkspaceStoragePaths? _workspaceStorage;
  final LocalDataWorkAdmissionBarrier? _workspaceAdmission;
  final int? _workspaceAdmissionGeneration;
  final SyncTimeouts _timeouts;
  static const _uuid = Uuid();

  /// Sync IDs from groups whose first read or write did not succeed. They go
  /// alone from then on, until a restart, so a line that drops every group still
  /// makes progress.
  final _sendAlone = <String>{};

  String _owner() => _ownershipGuard.requireOwnedAuthenticatedPartition();

  GenerationRemoteBlobStore get _generationBlobStore {
    final store = _blobStore;
    if (store case final GenerationRemoteBlobStore generationStore) {
      return generationStore;
    } else {
      throw RemoteBlobStoreException('Generation-owned storage unavailable');
    }
  }

  /// Reloads server-owned cleanup debt without trusting this process's receipts.
  Future<int> refreshRemoteCleanupPendingCount() async {
    _owner();
    final count = await _generationBlobStore.getCleanupPendingCount();
    _owner();
    return _remoteCleanupPendingCount = count;
  }

  int get remoteCleanupPendingCount => _remoteCleanupPendingCount;

  Future<String> _putGenerationBlob(String logicalKey, Uint8List bytes) async {
    final owner = _owner();
    final generation = await _storedResetGeneration();
    if (_owner() != owner || generation == null || generation < 0) {
      throw StateError('runtime_v2_generation_unavailable');
    }
    final storageKey = await _generationBlobStore.putGenerationObject(
      logicalKey,
      bytes,
      resetGeneration: generation,
    );
    if (_owner() != owner || await _storedResetGeneration() != generation) {
      throw StateError('runtime_v2_generation_changed');
    }
    _owner();
    return storageKey;
  }

  Future<WorkspaceStoragePaths> _storage() async =>
      _workspaceStorage ??
      await WorkspaceStoragePaths.forIdentity(
        _db.localDataIdentity,
        admission: _workspaceAdmission,
        admissionGeneration: _workspaceAdmissionGeneration,
      );

  /// Returns the project identity used as a conversation's folder sync link.
  ///
  /// A project link takes precedence over the legacy folder link. A missing
  /// project identity must delay conversation sync until the parent is pushed.
  /// A project deleted before it got one never will, so the chat goes without.
  Future<String?> folderSyncIdForConversation(Conversation conversation) async {
    _owner();
    if (conversation.projectId case final projectId?) {
      final project = await (_db.select(
        _db.projects,
      )..where((t) => t.id.equals(projectId))).getSingleOrNull();
      final syncId = project?.syncId;
      final deleted = project?.isDeleted ?? true;
      if (deleted && (syncId ?? '').isEmpty) return null;
      if (deleted || syncId == null) {
        throw StateError('runtime_v2_parent_missing:project');
      }
      return syncId;
    }
    if (conversation.folderId case final folderId?) {
      final folder =
          await (_db.select(_db.folders)..where(
                (t) => t.id.equals(folderId) & t.isDeleted.equals(false),
              ))
              .getSingleOrNull();
      return folder?.syncId;
    }
    return null;
  }

  Future<T> _remoteRead<T>(Future<T> operation, String type) => boundedRemote(
    operation,
    event: LogEvents.syncPullTimedOut,
    within: _timeouts.read,
    fields: {
      'entityType': LogValue.token(type),
      'operation': LogValue.token('runtime_v2_read'),
      'budget': LogValue.elapsed(_timeouts.read),
    },
  );

  Future<T> _remoteWrite<T>(Future<T> operation, String type) => boundedRemote(
    operation,
    event: LogEvents.syncPushTimedOut,
    within: _timeouts.write,
    fields: {
      'entityType': LogValue.token(type),
      'operation': LogValue.token('runtime_v2_write'),
      'budget': LogValue.elapsed(_timeouts.write),
    },
  );

  /// Pushes locally pending projects, skills, skill files, tasks and files.
  Future<int> pushPending() async {
    final parents = await pushPhase(RuntimeV2SyncPhase.parents);
    final children = await pushPhase(RuntimeV2SyncPhase.dependents);
    return parents.changedCount + children.changedCount;
  }

  Iterable<String> _phaseTypes(RuntimeV2SyncPhase phase) => switch (phase) {
    RuntimeV2SyncPhase.parents => _runtimeV2SyncTypes.take(3),
    RuntimeV2SyncPhase.projects => _runtimeV2SyncTypes.take(1),
    RuntimeV2SyncPhase.skills => _runtimeV2SyncTypes.skip(1).take(2),
    RuntimeV2SyncPhase.dependents => _runtimeV2SyncTypes.skip(3),
  };

  /// Pushes one phase. [onDeferred] opts into stopping on refresh failure
  /// and receives acknowledged progress for the interrupted phase.
  /// [beforeBatch] runs before each group of rows; false ends the phase.
  Future<RuntimeV2SyncOutcome> pushPhase(
    RuntimeV2SyncPhase phase, {
    void Function(int)? onDeferred,
    Future<bool> Function()? beforeBatch,
  }) async {
    _owner();
    if (_phaseTypes(phase).contains('agent_skill')) {
      await _normalizeSkillIdentities();
    }
    var result = phase == RuntimeV2SyncPhase.dependents
        ? await _cleanupRetiredMemoryBytes()
        : const RuntimeV2SyncOutcome();
    final heldParents = <String>{};
    final reportCount = onDeferred == null
        ? null
        : (int count) => onDeferred(result.changedCount + count);
    for (final type in _phaseTypes(phase)) {
      result = result.combine(
        await _pushType(type, heldParents, reportCount, beforeBatch),
      );
    }
    return result;
  }

  /// Compatibility adapter for direct users; coordinators share the captured
  /// horizon with legacy parents, messages and attachment-dependent rows.
  Future<int> pull() async {
    final horizon = await capturePullHorizon();
    final parents = await pullPhase(RuntimeV2SyncPhase.parents, horizon);
    final children = await pullPhase(RuntimeV2SyncPhase.dependents, horizon);
    return parents.changedCount + children.changedCount;
  }

  Future<BigInt> capturePullHorizon() async {
    _owner();
    final raw = await _remoteRead(
      _supabase.rpc('get_sync_change_horizon'),
      'runtime_v2',
    );
    final row = raw is List && raw.isNotEmpty
        ? raw.first
        : raw is Map
        ? raw
        : null;
    if (row is! Map || row['protocol_version'] != 2) {
      throw const FormatException('Sync change horizon unavailable');
    }
    final horizon = BigInt.tryParse('${row['committed_head']}');
    if (horizon == null || horizon.isNegative) {
      throw const FormatException('Invalid sync change horizon');
    }
    return horizon;
  }

  Future<RuntimeV2SyncOutcome> pullPhase(
    RuntimeV2SyncPhase phase,
    BigInt horizon,
  ) async {
    _owner();
    if (phase == RuntimeV2SyncPhase.parents) {
      await _normalizeSkillIdentities();
    }
    var result = phase == RuntimeV2SyncPhase.dependents
        ? await _cleanupRetiredMemoryBytes()
        : const RuntimeV2SyncOutcome();
    for (final type in _phaseTypes(phase)) {
      try {
        result = result.combine(await _pullType(type, horizon));
      } on SyncOwnershipException {
        rethrow;
      } on BoundedRemoteTimeout {
        rethrow;
      } catch (error) {
        // A table transport/apply failure holds only that type's cursor.
        // Independent later types remain useful and the coordinator retains
        // this durable retry obligation in its final degraded result.
        AppLogger.instance.event(
          LogEvents.syncPullDegraded,
          fields: {
            'entityType': LogValue.token(type),
            'reason': LogValue.token('runtime_type_failed'),
          },
          error: error,
        );
        result = result.combine(
          RuntimeV2SyncOutcome(
            failedCount: 1,
            quarantined: [
              SyncQuarantinedRow(
                entityType: type,
                syncRef: LogRef.uuid(null).token,
                step: 'runtime_read',
                summary: 'runtime_type_failed',
              ),
            ],
          ),
        );
      }
    }
    return result;
  }
}
