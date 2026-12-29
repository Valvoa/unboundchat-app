// SPDX-License-Identifier: MIT
import '../../../core/database/database.dart';
import '../../../features/settings/data/repositories/cost_event_repository.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../sync_log.dart';
import '../sync_service.dart' show SyncResult;
import 'entity_pull_loop.dart';
import 'pull_pipeline_context.dart';

/// Immutable ledger policy: existing identities skip validation and insertion.
final class CostEventPullSpec extends EntityPullSpec<CostEvent> {
  CostEventPullSpec(super.context);

  PullContext get _context => context;
  AppDatabase get _db => context.db;

  @override
  String get entityType => 'cost_event';
  @override
  String get table => 'sync_cost_events';

  @override
  void traceQuery(
    DateTime? since,
    DateTime? querySince,
    PullWindow? v2Window,
    String? runId,
  ) {
    AppLogger.instance.event(
      LogEvents.syncEntityPullTrace,
      fields: {
        'runRef': LogValue.ref(SyncLog.runRef(runId)),
        'entityType': LogValue.token('cost_event'),
        'phase': LogValue.token('query'),
        'mode': LogValue.token(
          v2Window != null
              ? 'change_sequence'
              : since != null
              ? 'timestamp'
              : 'all',
        ),
        if (since != null)
          'cursorMs': LogValue.number(since.millisecondsSinceEpoch),
      },
    );
  }

  @override
  void traceComplete(
    int pulled,
    int totalRemote,
    int conflicts,
    String? runId,
  ) {
    AppLogger.instance.event(
      LogEvents.syncEntityPullTrace,
      fields: {
        'runRef': LogValue.ref(SyncLog.runRef(runId)),
        'entityType': LogValue.token('cost_event'),
        'phase': LogValue.token('complete'),
        'pulled': LogValue.count(pulled),
      },
    );
  }

  @override
  Future<CostEvent?> findLocal(String syncId) => (_db.select(
    _db.costEvents,
  )..where((t) => t.syncId.equals(syncId))).getSingleOrNull();

  @override
  Future<EntityPullOutcome> apply(EntityPullRow row, String? runId) async {
    final remote = row.remote;
    final syncId = row.syncId;
    row.step = 'lookup';
    final existing = await findLocal(syncId);
    if (existing != null) return const EntityPullOutcome(applied: false);
    final eventCreatedAt = DateTime.tryParse(
      remote['event_created_at'] as String? ?? '',
    );
    final cost = remote['cost'];
    if (eventCreatedAt == null || cost is! num || !cost.isFinite || cost < 0) {
      throw const FormatException('Invalid imported cost event');
    }

    row.step = 'insert';
    _context.requireOwner();
    await CostEventRepository(_db).insertSyncedEvent(
      apiKeyHash: remote['api_key_hash'] as String? ?? 'unknown',
      modelId: remote['model_id'] as String? ?? 'unknown',
      cost: cost.toDouble(),
      searchCost: (remote['search_cost'] as num?)?.toDouble(),
      conversationSyncId: remote['conversation_sync_id'] as String?,
      messageSyncId: remote['message_sync_id'] as String?,
      promptTokens: remote['prompt_tokens'] as int?,
      completionTokens: remote['completion_tokens'] as int?,
      generationId: remote['generation_id'] as String?,
      syncId: syncId,
      createdAt: eventCreatedAt,
    );
    return const EntityPullOutcome(applied: true);
  }

  @override
  SyncResult failed(Object e, String? runId) {
    AppLogger.instance.event(
      LogEvents.syncEntityPullFailed,
      fields: {
        'runRef': LogValue.ref(SyncLog.runRef(runId)),
        'entityType': LogValue.token('cost_event'),
      },
      error: SyncLog.unwrapCause(e),
      localErrorDetail: true,
    );
    return SyncResult.failure(SyncLog.errorSummary(e), cause: e);
  }
}
