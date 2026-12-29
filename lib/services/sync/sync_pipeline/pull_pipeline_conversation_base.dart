// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';

import '../../../core/database/database.dart';

/// Device-local proof of the conversation payload a queued edit was based on.
///
/// The reserved sync-state row keeps only a revision and SHA-256 digest, never
/// chat content. Partition resets clear it with the other sync bookkeeping.
/// Every payload field, including unknown fields, participates except the
/// monotonic read marker. A missing or mismatched base cannot justify a merge.
class ConversationConflictBase {
  ConversationConflictBase(this._db);

  final AppDatabase _db;

  String _key(String syncId) => 'conversation_base:$syncId';

  String _digest(Map<String, dynamic> data) {
    final content = Map<String, dynamic>.of(data)..remove('last_read_at');
    final hash = sha256.convert(utf8.encode(jsonEncode(_sorted(content))));
    return base64Encode(hash.bytes);
  }

  Object? _sorted(Object? value) {
    if (value is Map<String, dynamic>) {
      final keys = value.keys.toList()..sort();
      return {for (final key in keys) key: _sorted(value[key])};
    }
    if (value is List) return value.map(_sorted).toList();
    return value;
  }

  /// Only call after adopting this exact payload or acknowledging its upload.
  Future<void> remember(
    String syncId,
    int revision,
    Map<String, dynamic> data,
  ) async {
    final receipt = '1:$revision:${_digest(data)}';
    await _db
        .into(_db.syncState)
        .insert(
          SyncStateCompanion.insert(
            entityType: _key(syncId),
            lastSyncCursor: Value(receipt),
          ),
          onConflict: DoUpdate(
            (_) => SyncStateCompanion(lastSyncCursor: Value(receipt)),
            target: [_db.syncState.entityType],
          ),
        );
  }

  /// Whether [data] still has the content of the exact queued [baseRevision].
  Future<bool> matches(
    String syncId,
    int? baseRevision,
    Map<String, dynamic> data,
  ) async {
    if (baseRevision == null || baseRevision < 1) return false;
    final state = await (_db.select(
      _db.syncState,
    )..where((row) => row.entityType.equals(_key(syncId)))).getSingleOrNull();
    return state?.lastSyncCursor == '1:$baseRevision:${_digest(data)}';
  }
}
