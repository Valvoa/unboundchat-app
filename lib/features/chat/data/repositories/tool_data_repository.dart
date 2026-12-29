// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../../../core/database/database.dart';
import '../../../../core/database/database_provider.dart';
import '../../../../core/database/tables.dart';
import '../../../../core/utils/log_ref.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/sync/sync_queue_manager.dart';
import '../../../../services/sync/sync_providers.dart';

/// Repository for managing ToolData records (persistent memory)
class ToolDataRepository {
  final AppDatabase _db;
  final SyncQueueManager? _syncQueueManager;
  static final _logger = AppLogger.instance;
  static const _uuid = Uuid();

  ToolDataRepository(this._db, [this._syncQueueManager]);

  /// Create a new tool data record
  Future<ToolDataData> createRecord({
    required int conversationId,
    required String category,
    required Map<String, dynamic> data,
    List<String>? tags,
  }) async {
    final syncId = _uuid.v4();
    _logger.event(
      LogEvents.chatToolDataTrace,
      fields: {
        'phase': LogValue.token('create_start'),
        'conversationId': LogValue.ref(LogRef.rowId(conversationId)),
        'categoryBytes': LogValue.count(utf8.encode(category).length),
        'dataKeyCount': LogValue.count(data.length),
        'dataBytes': LogValue.count(_jsonByteSize(data)),
        'tagCount': LogValue.count(tags?.length ?? 0),
        'syncId': LogValue.ref(LogRef.uuid(syncId)),
      },
    );
    final record = await _db.transaction(() async {
      final id = await _db
          .into(_db.toolData)
          .insert(
            ToolDataCompanion.insert(
              conversationId: conversationId,
              category: category,
              data: jsonEncode(data),
              tags: Value(tags != null ? jsonEncode(tags) : null),
              syncId: Value(syncId),
              localRevision: const Value(1),
              pendingSync: const Value(true),
            ),
          );
      if (_syncQueueManager != null) {
        await _syncQueueManager.enqueueToolData(
          toolDataId: id,
          syncId: syncId,
          operation: SyncOperation.create,
        );
      }
      return (_db.select(
        _db.toolData,
      )..where((t) => t.id.equals(id))).getSingle();
    });
    _logger.event(
      LogEvents.chatToolDataOk,
      fields: {
        'phase': LogValue.token('create'),
        'recordId': LogValue.ref(LogRef.rowId(record.id)),
        'syncId': LogValue.ref(LogRef.uuid(syncId)),
      },
    );
    if (record.syncId == null) {
      _logger.event(
        LogEvents.chatToolDataDegraded,
        fields: {
          'phase': LogValue.token('create_sync_id_missing'),
          'recordId': LogValue.ref(LogRef.rowId(record.id)),
        },
      );
      return record.copyWith(syncId: Value(syncId));
    }
    return record;
  }

  /// Find a recent duplicate record (same conversation + category + data
  /// within [seconds] seconds). Returns the existing record if found.
  /// Uses deep equality to handle JSON key ordering differences.
  Future<ToolDataData?> findRecentDuplicate({
    required int conversationId,
    required String category,
    required Map<String, dynamic> data,
    int seconds = 60,
  }) async {
    final cutoff = DateTime.now().subtract(Duration(seconds: seconds));

    final candidates =
        await (_db.select(_db.toolData)
              ..where((t) => t.conversationId.equals(conversationId))
              ..where((t) => t.category.equals(category))
              ..where((t) => t.isDeleted.equals(false))
              ..where((t) => t.createdAt.isBiggerOrEqualValue(cutoff))
              ..orderBy([(t) => OrderingTerm.desc(t.createdAt)])
              ..limit(10))
            .get();

    for (final record in candidates) {
      final existingData = jsonDecode(record.data) as Map<String, dynamic>;
      if (_deepEquals(existingData, data)) {
        _logger.event(
          LogEvents.chatToolDataTrace,
          fields: {
            'phase': LogValue.token('deduplicate'),
            'syncId': LogValue.ref(LogRef.uuid(record.syncId)),
          },
        );
        return record;
      }
    }
    return null;
  }

  /// Recursive deep equality for JSON-compatible objects.
  /// Handles Maps (key-order-independent), Lists (order-dependent),
  /// and primitives (String, num, bool, null).
  static bool _deepEquals(dynamic a, dynamic b) {
    if (a is Map && b is Map) {
      if (a.length != b.length) return false;
      for (final key in a.keys) {
        if (!b.containsKey(key) || !_deepEquals(a[key], b[key])) {
          return false;
        }
      }
      return true;
    }
    if (a is List && b is List) {
      if (a.length != b.length) return false;
      for (int i = 0; i < a.length; i++) {
        if (!_deepEquals(a[i], b[i])) return false;
      }
      return true;
    }
    return a == b;
  }

  /// Query records by conversation, optionally filtering by category/tags
  Future<List<ToolDataData>> queryRecords(
    int conversationId, {
    String? category,
    List<String>? tags,
    int limit = 20,
  }) async {
    var query = _db.select(_db.toolData)
      ..where((t) => t.conversationId.equals(conversationId))
      ..where((t) => t.isDeleted.equals(false))
      ..orderBy([(t) => OrderingTerm.desc(t.createdAt)])
      ..limit(limit);

    if (category != null) {
      query = query..where((t) => t.category.equals(category));
    }

    final results = await query.get();

    // Filter by tags in Dart (SQLite JSON support is limited)
    if (tags != null && tags.isNotEmpty) {
      final filtered = results.where((record) {
        if (record.tags == null) return false;
        final recordTags = (jsonDecode(record.tags!) as List).cast<String>();
        return tags.any((tag) => recordTags.contains(tag));
      }).toList();
      _logger.event(
        LogEvents.chatToolDataTrace,
        fields: {
          'phase': LogValue.token('query'),
          'conversationId': LogValue.ref(LogRef.rowId(conversationId)),
          'categoryPresent': LogValue.flag(category != null),
          'tagCount': LogValue.count(tags.length),
          'resultCount': LogValue.count(filtered.length),
          'preFilterCount': LogValue.count(results.length),
        },
      );
      return filtered;
    }

    _logger.event(
      LogEvents.chatToolDataTrace,
      fields: {
        'phase': LogValue.token('query'),
        'conversationId': LogValue.ref(LogRef.rowId(conversationId)),
        'categoryPresent': LogValue.flag(category != null),
        'resultCount': LogValue.count(results.length),
      },
    );
    return results;
  }

  /// Update a record's data
  Future<bool> updateRecord(int id, Map<String, dynamic> data) async {
    _logger.event(
      LogEvents.chatToolDataTrace,
      fields: {
        'phase': LogValue.token('update_start'),
        'recordId': LogValue.ref(LogRef.rowId(id)),
      },
    );
    final updated = await _db.transaction(() async {
      final record = await (_db.select(
        _db.toolData,
      )..where((t) => t.id.equals(id))).getSingleOrNull();
      if (record == null || record.isDeleted) return false;
      final count =
          await (_db.update(_db.toolData)
                ..where((t) => t.id.equals(id))
                ..where((t) => t.isDeleted.equals(false))
                ..where((t) => t.localRevision.equals(record.localRevision)))
              .write(
                ToolDataCompanion(
                  data: Value(jsonEncode(data)),
                  updatedAt: Value(DateTime.now()),
                  pendingSync: const Value(true),
                  localRevision: Value(record.localRevision + 1),
                ),
              );
      if (count != 1) {
        throw StateError('Tool data $id changed during update');
      }
      if (_syncQueueManager != null) {
        await _syncQueueManager.enqueueToolData(
          toolDataId: id,
          syncId: record.syncId,
          operation: SyncOperation.update,
        );
      }
      return true;
    });
    _logger.event(
      LogEvents.chatToolDataTrace,
      fields: {
        'phase': LogValue.token('update_complete'),
        'recordId': LogValue.ref(LogRef.rowId(id)),
        'updated': LogValue.flag(updated),
      },
    );
    return updated;
  }

  /// Fetch a single record by its syncId (UUID).
  /// Returns null if the record does not exist or is soft-deleted.
  Future<ToolDataData?> getRecordBySyncId(String syncId) {
    return (_db.select(_db.toolData)
          ..where((t) => t.syncId.equals(syncId))
          ..where((t) => t.isDeleted.equals(false)))
        .getSingleOrNull();
  }

  /// Update a record by its syncId (UUID) — cross-device compatible
  Future<bool> updateRecordBySyncId(
    String syncId,
    Map<String, dynamic> data,
  ) async {
    _logger.event(
      LogEvents.chatToolDataTrace,
      fields: {
        'phase': LogValue.token('update_by_sync_id'),
        'syncId': LogValue.ref(LogRef.uuid(syncId)),
      },
    );
    return _db.transaction(() async {
      final record =
          await (_db.select(_db.toolData)
                ..where((t) => t.syncId.equals(syncId))
                ..where((t) => t.isDeleted.equals(false)))
              .getSingleOrNull();
      if (record == null) return false;
      final count =
          await (_db.update(_db.toolData)
                ..where((t) => t.id.equals(record.id))
                ..where((t) => t.isDeleted.equals(false))
                ..where((t) => t.localRevision.equals(record.localRevision)))
              .write(
                ToolDataCompanion(
                  data: Value(jsonEncode(data)),
                  updatedAt: Value(DateTime.now()),
                  pendingSync: const Value(true),
                  localRevision: Value(record.localRevision + 1),
                ),
              );
      if (count != 1) {
        throw StateError('Tool data $syncId changed during update');
      }
      if (_syncQueueManager != null) {
        await _syncQueueManager.enqueueToolData(
          toolDataId: record.id,
          syncId: record.syncId,
          operation: SyncOperation.update,
        );
      }
      return true;
    });
  }

  /// Delete by sync ID, retaining a tombstone only for server-known rows.
  Future<bool> deleteRecordBySyncId(String syncId) async {
    _logger.event(
      LogEvents.chatToolDataTrace,
      fields: {
        'phase': LogValue.token('delete_by_sync_id'),
        'syncId': LogValue.ref(LogRef.uuid(syncId)),
      },
    );
    return _db.transaction(() async {
      final record = await (_db.select(
        _db.toolData,
      )..where((t) => t.syncId.equals(syncId))).getSingleOrNull();
      if (record == null) return false;
      final deletePlan = _syncQueueManager == null
          ? (hardDelete: false, syncId: record.syncId)
          : await _syncQueueManager.prepareDeleteForEntity(
              entityType: 'tool_data',
              entityId: record.id,
              localSyncId: record.syncId,
            );
      if (deletePlan.hardDelete) {
        return await (_db.delete(
              _db.toolData,
            )..where((t) => t.id.equals(record.id))).go() ==
            1;
      }
      final count =
          await (_db.update(_db.toolData)
                ..where((t) => t.id.equals(record.id))
                ..where((t) => t.localRevision.equals(record.localRevision)))
              .write(
                ToolDataCompanion(
                  syncId: Value(deletePlan.syncId),
                  isDeleted: const Value(true),
                  pendingSync: const Value(true),
                  localRevision: Value(record.localRevision + 1),
                ),
              );
      if (count != 1) {
        throw StateError('Tool data $syncId changed during deletion');
      }
      if (_syncQueueManager != null) {
        await _syncQueueManager.enqueueToolData(
          toolDataId: record.id,
          syncId: deletePlan.syncId,
          operation: SyncOperation.delete,
        );
      }
      return true;
    });
  }

  /// Soft-delete a record
  Future<bool> deleteRecord(int id) async {
    _logger.event(
      LogEvents.chatToolDataTrace,
      fields: {
        'phase': LogValue.token('delete_start'),
        'recordId': LogValue.ref(LogRef.rowId(id)),
      },
    );
    final deleted = await _db.transaction(() async {
      final current = await (_db.select(
        _db.toolData,
      )..where((t) => t.id.equals(id))).getSingleOrNull();
      if (current == null) return false;
      final deletePlan = _syncQueueManager == null
          ? (
              hardDelete: current.syncId == null || current.syncId!.isEmpty,
              syncId: current.syncId,
            )
          : await _syncQueueManager.prepareDeleteForEntity(
              entityType: 'tool_data',
              entityId: id,
              localSyncId: current.syncId,
            );
      if (deletePlan.hardDelete) {
        return await (_db.delete(
              _db.toolData,
            )..where((t) => t.id.equals(id))).go() ==
            1;
      }
      final count =
          await (_db.update(_db.toolData)
                ..where((t) => t.id.equals(id))
                ..where((t) => t.localRevision.equals(current.localRevision)))
              .write(
                ToolDataCompanion(
                  syncId: Value(deletePlan.syncId),
                  isDeleted: const Value(true),
                  pendingSync: const Value(true),
                  localRevision: Value(current.localRevision + 1),
                ),
              );
      if (count != 1) {
        throw StateError('Tool data $id changed during deletion');
      }
      if (_syncQueueManager != null) {
        await _syncQueueManager.enqueueToolData(
          toolDataId: id,
          syncId: deletePlan.syncId,
          operation: SyncOperation.delete,
        );
      }
      return true;
    });
    _logger.event(
      LogEvents.chatToolDataTrace,
      fields: {
        'phase': LogValue.token('delete_complete'),
        'recordId': LogValue.ref(LogRef.rowId(id)),
        'deleted': LogValue.flag(deleted),
      },
    );
    return deleted;
  }

  /// Aggregate a numeric field across records in a category
  Future<Map<String, dynamic>> aggregate({
    required int conversationId,
    required String category,
    required String field,
    required String operation,
    Map<String, dynamic>? filters,
  }) async {
    final records = await queryRecords(
      conversationId,
      category: category,
      limit: 1000,
    );

    // Extract numeric values for the specified field
    final values = <double>[];
    for (final record in records) {
      final data = jsonDecode(record.data) as Map<String, dynamic>;

      // Apply filters if provided
      if (filters != null) {
        bool matches = true;
        for (final entry in filters.entries) {
          if (data[entry.key] != entry.value) {
            matches = false;
            break;
          }
        }
        if (!matches) continue;
      }

      final value = data[field];
      if (value is num) {
        values.add(value.toDouble());
      }
    }

    _logger.event(
      LogEvents.chatToolDataTrace,
      fields: {
        'phase': LogValue.token('aggregate'),
        'fieldPresent': LogValue.flag(field.isNotEmpty),
        'filterCount': LogValue.count(filters?.length ?? 0),
        'recordCount': LogValue.count(records.length),
      },
    );

    if (values.isEmpty) {
      return {'result': 0, 'operation': operation, 'field': field, 'count': 0};
    }

    double result;
    switch (operation) {
      case 'sum':
        result = values.fold(0.0, (a, b) => a + b);
      case 'avg':
        result = values.fold(0.0, (a, b) => a + b) / values.length;
      case 'count':
        result = values.length.toDouble();
      case 'min':
        result = values.reduce((a, b) => a < b ? a : b);
      case 'max':
        result = values.reduce((a, b) => a > b ? a : b);
      default:
        result = 0;
    }

    return {
      'result': result,
      'operation': operation,
      'field': field,
      'count': values.length,
    };
  }

  /// Delete all tool data for a conversation (soft delete)
  Future<void> deleteAllForConversation(int conversationId) {
    _logger.event(
      LogEvents.chatToolDataTrace,
      fields: {
        'phase': LogValue.token('bulk_delete'),
        'conversationId': LogValue.ref(LogRef.rowId(conversationId)),
      },
    );
    return _db.transaction(() async {
      final records =
          await (_db.select(_db.toolData)
                ..where((t) => t.conversationId.equals(conversationId))
                ..where((t) => t.isDeleted.equals(false)))
              .get();
      for (final record in records) {
        final updated =
            await (_db.update(_db.toolData)
                  ..where((t) => t.id.equals(record.id))
                  ..where((t) => t.localRevision.equals(record.localRevision)))
                .write(
                  ToolDataCompanion(
                    isDeleted: const Value(true),
                    pendingSync: const Value(true),
                    localRevision: Value(record.localRevision + 1),
                  ),
                );
        if (updated != 1) {
          throw StateError(
            'Tool data ${record.id} changed during bulk deletion',
          );
        }
        if (_syncQueueManager != null) {
          await _syncQueueManager.enqueueToolData(
            toolDataId: record.id,
            syncId: record.syncId,
            operation: SyncOperation.delete,
          );
        }
      }
    });
  }

  static int _jsonByteSize(Object? value) {
    try {
      return utf8.encode(jsonEncode(value)).length;
    } catch (_) {
      return 0;
    }
  }
}

final toolDataRepositoryProvider = Provider<ToolDataRepository>((ref) {
  final db = ref.watch(databaseProvider);
  final syncQueueManager = ref.watch(syncQueueManagerProvider);
  return ToolDataRepository(db, syncQueueManager);
});
