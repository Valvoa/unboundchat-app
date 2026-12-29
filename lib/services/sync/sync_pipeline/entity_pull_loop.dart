// SPDX-License-Identifier: MIT
import 'dart:ui';

import 'package:supabase_flutter/supabase_flutter.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../bounded_postgrest.dart';
import '../sync_identity_guard.dart';
import '../sync_encryption_service.dart';
import '../sync_log.dart';
import '../sync_remote_pager.dart';
import '../sync_service.dart' show SyncResult, SyncQuarantinedRow;
import 'pull_pipeline_context.dart';

/// Per-row state survives failures so quarantine names the exact failing stage.
final class EntityPullRow {
  EntityPullRow(this.remote, {required this.quarantinedBeforeRow});

  final Map<String, dynamic> remote;
  String step = 'read';
  String? readSyncId;
  DateTime? readServerUpdatedAt;
  String get syncId => readSyncId!;
  DateTime get serverUpdatedAt => readServerUpdatedAt!;
  bool isDeleted = false;
  int revision = 1;
  Map<String, dynamic> data = {};
  int conflicts = 0;
  String? conversationSyncId;
  String? projectSyncId;

  /// Completed rows count toward the entity log cap, independently of deferral.
  final int quarantinedBeforeRow;
  final quarantined = <SyncQuarantinedRow>[];
}

/// An applied row contributes progress; a safely skipped row only moves time.
final class EntityPullOutcome {
  const EntityPullOutcome({
    required this.applied,
    this.created = false,
    this.parentId,
    this.advanceWatermark = true,
  });

  final bool applied;
  final bool created;
  final int? parentId;
  final bool advanceWatermark;
}

/// Entity policy behind the shared query, quarantine and cursor lifecycle.
///
/// Local lookup stays inside [apply] so an entity can keep lookup, identity
/// adoption, payload matching, conflict copies, parent rules and writes in one
/// transaction. Implementations own insert/update policy; the loop never moves
/// a read outside that transaction or invents an update for an immutable row.
abstract class EntityPullSpec<TLocal> {
  EntityPullSpec(this.context);

  final PullContext context;
  String get entityType;
  String get table;
  bool get encrypted => false;
  bool get completeTraceBeforeCursor => false;
  bool get abortOnRowTimeout => false;

  Future<TLocal?> findLocal(String syncId);
  void readMetadata(EntityPullRow row) {}
  Future<void> decrypt(EntityPullRow row) async {}
  Future<EntityPullOutcome> apply(EntityPullRow row, String? runId);
  void afterProgress(
    EntityPullRow row,
    EntityPullOutcome outcome,
    String? runId,
  ) {}
  void traceQuery(
    DateTime? since,
    DateTime? querySince,
    PullWindow? v2Window,
    String? runId,
  );
  void traceComplete(int pulled, int totalRemote, int conflicts, String? runId);

  SyncResult failed(Object e, String? runId) {
    return SyncResult.failure(e.toString(), cause: e);
  }
}

/// Runs bounded entity pages without owning an entity's local apply policy.
final class EntityPullLoop {
  EntityPullLoop(this._context);

  final PullContext _context;

  Future<SyncResult> run<TLocal>(
    EntityPullSpec<TLocal> spec,
    DateTime? since, {
    PullWindow? v2Window,
    Set<String>? syncIds,
    bool persistCursor = true,
    VoidCallback? onItemCompleted,
    String? runId,
  }) async {
    int pulled = 0;
    int conflicts = 0;
    int totalRemote = 0;
    DateTime? maxServerUpdatedAt;
    final quarantined = <SyncQuarantinedRow>[];
    try {
      final querySince = v2Window == null
          ? _context.querySinceWithOverlap(since)
          : null;
      spec.traceQuery(since, querySince, v2Window, runId);
      await for (final records in SyncRemotePager.pages(
        buildQuery: () =>
            _buildQuery(spec.table, querySince, v2Window, syncIds),
        keyset: v2Window == null
            ? const SyncRemoteKeyset.timestamp()
            : SyncRemoteKeyset.sequence(upperBound: v2Window.upperInclusive),
        boundPage: _context.boundPullPage(spec.entityType, 'pull_page'),
      )) {
        totalRemote += records.length;
        for (final remote in records) {
          _context.requireOwner();
          final row = EntityPullRow(
            remote,
            quarantinedBeforeRow: quarantined.length,
          );
          try {
            row.readSyncId = remote['sync_id'] as String;
            spec.readMetadata(row);
            row.readServerUpdatedAt = _context.remoteUpdatedAt(remote);
            if (spec.encrypted) {
              row.step = 'decrypt';
              await spec.decrypt(row);
            }
            final outcome = await spec.apply(row, runId);
            if (outcome.applied) {
              pulled++;
              onItemCompleted?.call();
            }
            spec.afterProgress(row, outcome, runId);
            if (!outcome.advanceWatermark) continue;
            maxServerUpdatedAt = _context.maxTimestamp(
              maxServerUpdatedAt,
              row.serverUpdatedAt,
            );
          } catch (e) {
            if (e is SyncOwnershipException ||
                (spec.abortOnRowTimeout && e is BoundedRemoteTimeout)) {
              rethrow;
            }
            if (spec.encrypted && _context.isDecryptError(e)) {
              return await _decryptFailure(
                spec.entityType,
                e,
                maxServerUpdatedAt,
                quarantined,
                v2Window,
                runId,
              );
            }
            _context.quarantineRow(
              quarantine: quarantined,
              entityType: spec.entityType,
              syncId: row.readSyncId,
              step: row.step,
              error: e,
              serverUpdatedAt: row.readServerUpdatedAt,
              runId: runId,
            );
          } finally {
            // Preserve conflicts counted before a later write or callback fails.
            conflicts += row.conflicts;
            quarantined.addAll(row.quarantined);
          }
        }
      }
      if (spec.completeTraceBeforeCursor) {
        spec.traceComplete(pulled, totalRemote, conflicts, runId);
      }
      if (persistCursor) {
        await _context.completeEntityWindow(
          spec.entityType,
          _context.entityWatermark(maxServerUpdatedAt, quarantined),
          v2Window,
          hasQuarantinedRows: quarantined.isNotEmpty,
        );
      }
      if (!spec.completeTraceBeforeCursor) {
        spec.traceComplete(pulled, totalRemote, conflicts, runId);
      }
      return quarantined.isEmpty
          ? SyncResult.success(pulledCount: pulled, conflictCount: conflicts)
          : SyncResult.partial(
              quarantined: quarantined,
              pulledCount: pulled,
              conflictCount: conflicts,
            );
      // log-hygiene: ignore boundedRemote emitted the one line for this outcome
    } on BoundedRemoteTimeout catch (e) {
      return SyncResult.failure(SyncLog.errorSummary(e), cause: e);
    } catch (e) {
      if (e is SyncOwnershipException) rethrow;
      if (spec.encrypted && e is SyncEncryptionException) rethrow;
      return spec.failed(e, runId);
    }
  }

  PostgrestFilterBuilder<PostgrestList> _buildQuery(
    String table,
    DateTime? querySince,
    PullWindow? v2Window,
    Set<String>? syncIds,
  ) {
    var query = _context.supabase
        .from(table)
        .select()
        .eq('user_id', _context.requireOwner());
    if (v2Window != null && v2Window.lowerExclusive > BigInt.zero) {
      query = query.gt('change_seq', v2Window.lowerExclusive.toString());
    } else if (querySince != null) {
      query = query.gt('updated_at', querySince.toIso8601String());
    }
    if (syncIds != null) {
      query = query.inFilter('sync_id', syncIds.toList());
    }
    return query;
  }

  Future<SyncResult> _decryptFailure(
    String entityType,
    Object error,
    DateTime? maxServerUpdatedAt,
    List<SyncQuarantinedRow> quarantined,
    PullWindow? v2Window,
    String? runId,
  ) async {
    AppLogger.instance.event(
      LogEvents.syncRowDecryptionDegraded,
      fields: {
        'runRef': LogValue.ref(SyncLog.runRef(runId)),
        'entityType': LogValue.token(entityType),
      },
      error: error,
      localErrorDetail: true,
    );
    if (v2Window == null) {
      await _context.advanceCursorIfSafe(
        entityType,
        _context.entityWatermark(maxServerUpdatedAt, quarantined),
      );
    }
    return SyncResult.failure(
      'Failed to decrypt sync data. Please check your passphrase.',
      cause: error,
    );
  }
}
