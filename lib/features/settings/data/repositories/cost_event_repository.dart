// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/database/cost_event_attribution.dart';
import '../../../../core/database/database.dart';
import '../../../../core/database/database_provider.dart';
import '../../../../core/utils/log_ref.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/sync/sync_providers.dart';
import '../../../../services/sync/sync_queue_manager.dart';

/// Repository for the append-only cost events ledger.
///
/// Cost events are NEVER deleted — they survive message and conversation
/// deletion. This ensures budget tracking and per-conversation cost
/// displays remain accurate regardless of user deletions.
class CostEventRepository {
  final AppDatabase _db;
  final SyncQueueManager? _syncQueueManager;
  final _changeStreamClosers = <void Function()>{};
  bool _disposed = false;

  CostEventRepository(this._db, [this._syncQueueManager]);

  /// Release notification work synchronously with the owning provider.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final close in _changeStreamClosers.toList()) {
      close();
    }
    _changeStreamClosers.clear();
  }

  /// Record a new cost event. Deduplicates by [generationId] to prevent
  /// the same OpenRouter generation from being counted twice.
  ///
  /// Returns the inserted row ID, or -1 if a duplicate was skipped.
  Future<int> recordCostEvent({
    required String apiKeyHash,
    required String modelId,
    required double cost,
    double? searchCost,
    String? conversationSyncId,
    int? conversationLocalId,
    String? messageSyncId,
    int? promptTokens,
    int? completionTokens,
    String? generationId,
    String? syncId,
    DateTime? createdAt,
  }) async {
    final localConversationReference = conversationLocalId == null
        ? null
        : localCostConversationReference(conversationLocalId);
    late final int id;
    try {
      id = await _insertDeduplicated(
        CostEventsCompanion.insert(
          apiKeyHash: apiKeyHash,
          modelId: modelId,
          cost: cost,
          searchCost: Value(searchCost),
          conversationSyncId: Value(
            conversationSyncId ?? localConversationReference,
          ),
          messageSyncId: Value(messageSyncId),
          promptTokens: Value(promptTokens),
          completionTokens: Value(completionTokens),
          generationId: Value(generationId),
          syncId: Value(syncId),
          createdAt: Value((createdAt ?? DateTime.now()).toUtc()),
          pendingSync: const Value(true),
        ),
      );
      if (id == -1) return -1;
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.settingsCostEventInsertFailed,
        fields: {'generation': LogValue.ref(LogRef.opaque(generationId))},
        error: error,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      rethrow;
    }

    AppLogger.instance.event(
      LogEvents.settingsCostEventRecordTrace,
      fields: {
        'costEvent': LogValue.ref(LogRef.rowId(id)),
        'generation': LogValue.ref(LogRef.opaque(generationId)),
        'cost': LogValue.ratio(cost),
      },
    );

    // The row is already a valid local ledger entry at this point. If queueing
    // fails, keep the positive insert result so local message/budget
    // aggregation proceeds; the pendingSync row is picked up by the sync
    // end-of-cycle orphan reconciliation.
    if (_syncQueueManager != null) {
      try {
        final row = await (_db.select(
          _db.costEvents,
        )..where((table) => table.id.equals(id))).getSingleOrNull();
        if (row != null && row.pendingSync) {
          await _syncQueueManager.enqueueCostEvent(
            costEventId: id,
            syncId: syncId,
          );
          await _dropSupersededEcho(id);
        }
      } catch (error) {
        AppLogger.instance.event(
          LogEvents.settingsCostEventEnqueueDegraded,
          fields: {'costEvent': LogValue.ref(LogRef.rowId(id))},
          error: error,
        );
      }
    }

    return id;
  }

  /// Drops a queued echo for a row an import committed while the queue write
  /// was still in flight.
  ///
  /// The import's own supersede sweep cannot delete a queue row that did not
  /// exist when it ran, so the enqueueing side re-checks afterwards. The
  /// enqueue itself must stay OUTSIDE a write transaction: it calls into the
  /// sync queue, and holding SQLite's write lock across that call blocks every
  /// other reader of this account for as long as the queue write takes.
  Future<void> _dropSupersededEcho(int id) => _db.transaction(() async {
    final row = await (_db.select(
      _db.costEvents,
    )..where((table) => table.id.equals(id))).getSingleOrNull();
    if (row == null || row.pendingSync) return;
    await (_db.delete(_db.syncQueue)..where(
          (table) =>
              table.entityType.equals('cost_event') & table.entityId.equals(id),
        ))
        .go();
  });

  /// Get OpenRouter's authoritative, search-inclusive cost in a date range.
  /// Used as fallback for budget checking when OpenRouter API is
  /// unavailable.
  Future<double> getCostInDateRange(
    DateTime start,
    DateTime end, {
    String? apiKeyHash,
  }) async {
    final keyFilter = apiKeyHash;
    final result = await _db
        .customSelect(
          'SELECT COALESCE(SUM(cost), 0.0) as total '
          'FROM cost_events '
          'WHERE created_at >= ? AND created_at < ?'
          '${keyFilter != null ? ' AND api_key_hash = ?' : ''}',
          variables: [
            Variable.withDateTime(start),
            Variable.withDateTime(end),
            if (keyFilter != null) Variable.withString(keyFilter),
          ],
        )
        .getSingle();
    return result.read<double>('total');
  }

  /// Get total cost for a conversation (immutable — unaffected by
  /// message deletion).
  Future<double> getConversationCost(
    String conversationSyncId, {
    int? localConversationId,
  }) async {
    final localReference = localConversationId == null
        ? null
        : localCostConversationReference(localConversationId);
    final result = await _db
        .customSelect(
          'SELECT COALESCE(SUM(cost), 0.0) as total '
          'FROM cost_events '
          'WHERE conversation_sync_id = ?'
          '${localReference == null ? '' : ' OR conversation_sync_id = ?'}',
          variables: [
            Variable.withString(conversationSyncId),
            if (localReference != null) Variable.withString(localReference),
          ],
        )
        .getSingle();
    return result.read<double>('total');
  }

  /// Get total web search cost for a conversation.
  Future<double> getConversationSearchCost(
    String conversationSyncId, {
    int? localConversationId,
  }) async {
    final localReference = localConversationId == null
        ? null
        : localCostConversationReference(localConversationId);
    final result = await _db
        .customSelect(
          'SELECT COALESCE(SUM(search_cost), 0.0) as total '
          'FROM cost_events '
          'WHERE conversation_sync_id = ?'
          '${localReference == null ? '' : ' OR conversation_sync_id = ?'}',
          variables: [
            Variable.withString(conversationSyncId),
            if (localReference != null) Variable.withString(localReference),
          ],
        )
        .getSingle();
    return result.read<double>('total');
  }

  /// Get cost breakdown by model in a date range (for analytics).
  Future<List<ModelCostBreakdown>> getCostByModel(
    DateTime start,
    DateTime end,
  ) async {
    final rows = await _db
        .customSelect(
          'SELECT model_id, '
          'SUM(cost) as total_cost, '
          'SUM(search_cost) as total_search_cost, '
          'SUM(prompt_tokens) as total_prompt_tokens, '
          'SUM(completion_tokens) as total_completion_tokens, '
          'COUNT(*) as event_count '
          'FROM cost_events '
          'WHERE created_at >= ? AND created_at < ? '
          'GROUP BY model_id '
          'ORDER BY total_cost DESC',
          variables: [Variable.withDateTime(start), Variable.withDateTime(end)],
        )
        .get();

    return rows
        .map(
          (row) => ModelCostBreakdown(
            modelId: row.read<String>('model_id'),
            totalCost: row.read<double>('total_cost'),
            totalSearchCost:
                row.readNullable<double>('total_search_cost') ?? 0.0,
            totalPromptTokens:
                row.readNullable<int>('total_prompt_tokens') ?? 0,
            totalCompletionTokens:
                row.readNullable<int>('total_completion_tokens') ?? 0,
            eventCount: row.read<int>('event_count'),
          ),
        )
        .toList();
  }

  /// Get cost events pending sync.
  Future<List<CostEvent>> getPendingSyncEvents({int limit = 50}) async {
    return (_db.select(_db.costEvents)
          ..where((t) => t.pendingSync.equals(true))
          ..orderBy([(t) => OrderingTerm.asc(t.createdAt)])
          ..limit(limit))
        .get();
  }

  /// Mark cost events as synced.
  Future<void> markSynced(List<int> ids) async {
    if (ids.isEmpty) return;
    await (_db.update(_db.costEvents)..where((t) => t.id.isIn(ids))).write(
      const CostEventsCompanion(pendingSync: Value(false)),
    );
  }

  /// Insert a cost event pulled from another device (via sync).
  /// Deduplicates by syncId.
  Future<void> insertSyncedEvent({
    required String syncId,
    required String apiKeyHash,
    required String modelId,
    required double cost,
    required DateTime createdAt,
    double? searchCost,
    String? conversationSyncId,
    String? messageSyncId,
    int? promptTokens,
    int? completionTokens,
    String? generationId,
  }) async {
    await _insertDeduplicated(
      CostEventsCompanion.insert(
        apiKeyHash: apiKeyHash,
        modelId: modelId,
        cost: cost,
        searchCost: Value(searchCost),
        conversationSyncId: Value(conversationSyncId),
        messageSyncId: Value(messageSyncId),
        promptTokens: Value(promptTokens),
        completionTokens: Value(completionTokens),
        generationId: Value(generationId),
        syncId: Value(syncId),
        createdAt: Value(createdAt.toUtc()),
        pendingSync: const Value(false),
      ),
    );
  }

  Future<int> _insertDeduplicated(CostEventsCompanion entry) {
    final cost = entry.cost.value;
    final searchCost = entry.searchCost.value;
    if (!cost.isFinite ||
        cost < 0 ||
        (searchCost != null && (!searchCost.isFinite || searchCost < 0))) {
      throw ArgumentError('Invalid committed cost');
    }
    return _db.transaction(() async {
      // Obtain SQLite's write lock before reading. This also serializes
      // different repository/connection instances, without a schema change.
      await _db.customStatement('UPDATE cost_events SET id = id WHERE 0');
      final generationId = entry.generationId.value;
      final syncId = entry.syncId.value;
      final existing =
          await (_db.select(_db.costEvents)..where(
                (table) =>
                    (generationId == null
                        ? const Constant(false)
                        : table.generationId.equals(generationId)) |
                    (syncId == null
                        ? const Constant(false)
                        : table.syncId.equals(syncId)),
              ))
              .get();
      if (existing.isNotEmpty) {
        if (!entry.pendingSync.value) {
          for (final row in existing) {
            // An imported bill supersedes its still-queued local echo.
            await (_db.delete(_db.syncQueue)..where(
                  (table) =>
                      table.entityType.equals('cost_event') &
                      table.entityId.equals(row.id),
                ))
                .go();
            await (_db.update(
              _db.costEvents,
            )..where((table) => table.id.equals(row.id))).write(
              CostEventsCompanion(
                syncId: Value(row.syncId ?? syncId),
                pendingSync: const Value(false),
              ),
            );
          }
        }
        return -1;
      }
      return _db.into(_db.costEvents).insert(entry);
    });
  }

  /// Coalesces table changes, including sync imports, without reading history.
  /// While a consumer is paused on recovery there is at most one dirty wake.
  /// Consumers that reconcile on startup can skip the initial wake with
  /// [emitInitial]; committed changes are always observed.
  Stream<void> watchCommittedChanges({bool emitInitial = true}) {
    late StreamController<void> controller;
    StreamSubscription<Set<TableUpdate>>? subscription;
    Timer? wake;
    var dirty = false;
    var cancelled = false;
    Future<void> cancel() {
      cancelled = true;
      wake?.cancel();
      wake = null;
      return subscription?.cancel() ?? Future<void>.value();
    }

    void close() {
      unawaited(cancel());
      unawaited(controller.close());
    }

    void schedule() {
      if (cancelled ||
          wake != null ||
          controller.isPaused ||
          controller.isClosed ||
          !dirty) {
        return;
      }
      wake = Timer(Duration.zero, () {
        wake = null;
        if (cancelled || controller.isPaused || controller.isClosed || !dirty) {
          return;
        }
        dirty = false;
        controller.add(null);
      });
    }

    controller = StreamController<void>(
      onListen: () {
        if (_disposed) {
          close();
          return;
        }
        _changeStreamClosers.add(close);
        subscription = _db
            .tableUpdates(TableUpdateQuery.onTable(_db.costEvents))
            .listen(
              (_) {
                dirty = true;
                schedule();
              },
              onError: controller.addError,
              onDone: close,
            );
        if (emitInitial) {
          dirty = true;
          schedule();
        }
      },
      onResume: schedule,
      onCancel: () {
        _changeStreamClosers.remove(close);
        return cancel();
      },
    );
    return controller.stream;
  }

  /// Only pending generation IDs cross the SQLite-to-Dart boundary.
  Future<List<CostEvent>> findGenerations(
    Iterable<String> generationIds,
  ) async {
    final ids = generationIds.toSet().toList(growable: false);
    final events = <CostEvent>[];
    // Stay below SQLite's bind-variable limit even with a large recovery set.
    for (var offset = 0; offset < ids.length; offset += 400) {
      events.addAll(
        await (_db.select(_db.costEvents)..where(
              (table) => table.generationId.isIn(ids.skip(offset).take(400)),
            ))
            .get(),
      );
    }
    return events;
  }

  /// Committed rows observed through Drift, including imports from sync.
  Stream<List<CostEvent>> watchCommittedEvents() => Stream<void>.multi((sink) {
    // Watch the table directly so cancellation releases the listener without
    // retaining Drift's query-cache cleanup timer beyond the budget owner.
    // Subscribe before the initial read to avoid missing a concurrent commit.
    final subscription = _db
        .tableUpdates(TableUpdateQuery.onTable(_db.costEvents))
        .listen(
          (_) => sink.add(null),
          onError: sink.addError,
          onDone: sink.close,
        );
    sink.onCancel = subscription.cancel;
    sink.add(null);
  }).asyncMap((_) => _db.select(_db.costEvents).get());

  /// Recovery can find a committed generation before removing its hold.
  Future<CostEvent?> findGeneration(String generationId) =>
      (_db.select(_db.costEvents)
            ..where((table) => table.generationId.equals(generationId))
            ..limit(1))
          .getSingleOrNull();

  /// Update search cost on an existing event by generationId.
  /// Used when search cost is calculated after the initial cost
  /// event is recorded.
  Future<void> updateSearchCost(String generationId, double searchCost) async {
    await (_db.update(_db.costEvents)
          ..where((t) => t.generationId.equals(generationId)))
        .write(CostEventsCompanion(searchCost: Value(searchCost)));
  }
}

/// Cost breakdown by model for analytics.
class ModelCostBreakdown {
  final String modelId;
  final double totalCost;
  final double totalSearchCost;
  final int totalPromptTokens;
  final int totalCompletionTokens;
  final int eventCount;

  const ModelCostBreakdown({
    required this.modelId,
    required this.totalCost,
    required this.totalSearchCost,
    required this.totalPromptTokens,
    required this.totalCompletionTokens,
    required this.eventCount,
  });
}

/// Riverpod provider for CostEventRepository.
/// Injects SyncQueueManager so cost events are enqueued for sync.
final costEventRepositoryProvider = Provider<CostEventRepository>((ref) {
  final db = ref.watch(databaseProvider);
  final syncQueueManager = ref.watch(syncQueueManagerProvider);
  final repository = CostEventRepository(db, syncQueueManager);
  ref.onDispose(repository.dispose);
  return repository;
});
