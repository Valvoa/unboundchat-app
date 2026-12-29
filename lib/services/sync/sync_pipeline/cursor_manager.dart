// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart' show immutable;

import '../../../core/database/database.dart';
import '../../../core/utils/log_ref.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../sync_log.dart';

/// Typed local state for one entity's incremental pull cursor.
///
/// [version] is `null` when no usable cursor has been persisted, `1` for the
/// legacy [legacyUpdatedAt] timestamp cursor, and `2` for the [changeSeq]
/// cursor. Exactly one version-specific value is populated for versions 1 and
/// 2. Version 2 sequences are non-negative and are persisted as decimal JSON
/// strings so they retain PostgreSQL `BIGINT` precision on every platform.
@immutable
class SyncCursor {
  const SyncCursor.none()
    : version = null,
      legacyUpdatedAt = null,
      changeSeq = null;

  const SyncCursor.legacy(DateTime updatedAt)
    : version = 1,
      legacyUpdatedAt = updatedAt,
      changeSeq = null;

  SyncCursor.v2(BigInt sequence)
    : version = 2,
      legacyUpdatedAt = null,
      changeSeq = sequence {
    if (sequence.isNegative) {
      throw ArgumentError.value(sequence, 'sequence', 'must be non-negative');
    }
  }

  final int? version;
  final DateTime? legacyUpdatedAt;
  final BigInt? changeSeq;

  bool get isNone => version == null;
  bool get isLegacy => version == 1;
  bool get isV2 => version == 2;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SyncCursor &&
          version == other.version &&
          legacyUpdatedAt == other.legacyUpdatedAt &&
          changeSeq == other.changeSeq;

  @override
  int get hashCode => Object.hash(version, legacyUpdatedAt, changeSeq);

  @override
  String toString() =>
      'SyncCursor(version: $version, '
      'legacyUpdatedAt: $legacyUpdatedAt, changeSeq: $changeSeq)';
}

/// Owns the `sync_state` cursor table that drives incremental pulls.
///
/// Each row in `sync_state` records the highest server `updated_at` timestamp
/// we have successfully ingested for one entity type (`folder`,
/// `conversation`, `message`, `tool_data`, `cost_event`). The pull pipeline
/// applies a small overlap window before querying Supabase, so redelivery is
/// expected and deduplicated by sync identity/revision.
///
/// The cursor stores the exact server timestamp. Older code added one second
/// to compensate for local DateTime precision, but that can skip server rows
/// written shortly after the previous batch.
class CursorManager {
  /// Reserved sync-state row holding user read marks awaiting upload.
  static const readStatusRetryKey = 'read_status_retry';

  static final RegExp _decimalSequencePattern = RegExp(r'^[0-9]+$');

  final AppDatabase _db;

  CursorManager(this._db);

  /// Read the typed cursor for [entityType].
  ///
  /// A valid `{"v":2,"seq":"<non-negative decimal>"}` payload takes
  /// precedence over [SyncStateData.lastSyncAt]. An absent or invalid v2
  /// payload falls back to the legacy timestamp when one exists, otherwise
  /// this returns [SyncCursor.none]. Invalid persisted payloads are logged and
  /// never escape into the pull pipeline as decoding exceptions.
  Future<SyncCursor> getCursor(String entityType) async {
    try {
      final state = await (_db.select(
        _db.syncState,
      )..where((t) => t.entityType.equals(entityType))).getSingleOrNull();

      return _decodeCursor(entityType, state);
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.syncCursorReadFailed,
        fields: {
          'entityType': LogValue.token(entityType),
          'cursorKind': LogValue.token('typed'),
        },
        error: SyncLog.unwrapCause(e),
        localErrorDetail: true,
      );
      return const SyncCursor.none();
    }
  }

  /// Read the last successfully ingested server `updated_at` for [entityType].
  /// Returns `null` when no row exists (first pull, or after [clearAll]).
  Future<DateTime?> getLastSync(String entityType) async {
    try {
      final state = await (_db.select(
        _db.syncState,
      )..where((t) => t.entityType.equals(entityType))).getSingleOrNull();

      if (state == null) {
        AppLogger.instance.event(
          LogEvents.syncCursorReadTrace,
          fields: {
            'entityType': LogValue.token(entityType),
            'cursorKind': LogValue.token('timestamp'),
            'exists': LogValue.flag(false),
          },
        );
      } else {
        AppLogger.instance.event(
          LogEvents.syncCursorReadTrace,
          fields: {
            'entityType': LogValue.token(entityType),
            'cursorKind': LogValue.token('timestamp'),
            'exists': LogValue.flag(true),
            'hasTimestamp': LogValue.flag(state.lastSyncAt != null),
            'rowRef': LogValue.ref(LogRef.rowId(state.id)),
            if (state.lastSyncAt != null)
              'timestampMs': LogValue.number(
                state.lastSyncAt!.millisecondsSinceEpoch,
              ),
          },
        );
      }

      return state?.lastSyncAt;
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.syncCursorReadFailed,
        fields: {
          'entityType': LogValue.token(entityType),
          'cursorKind': LogValue.token('timestamp'),
        },
        error: SyncLog.unwrapCause(e),
        localErrorDetail: true,
      );
      return null;
    }
  }

  /// Advance the cursor to the exact server timestamp. Silently skips when the
  /// candidate is not strictly greater than the stored cursor.
  Future<void> setLastSync(String entityType, DateTime serverTimestamp) async {
    final nextTimestamp = serverTimestamp.toUtc();

    final existingState = await (_db.select(
      _db.syncState,
    )..where((t) => t.entityType.equals(entityType))).getSingleOrNull();

    if (existingState != null &&
        existingState.lastSyncAt != null &&
        !nextTimestamp.isAfter(existingState.lastSyncAt!)) {
      AppLogger.instance.event(
        LogEvents.syncCursorAdvanceTrace,
        fields: {
          'entityType': LogValue.token(entityType),
          'cursorKind': LogValue.token('timestamp'),
          'reason': LogValue.token('not_newer'),
          'nextTimestampMs': LogValue.number(
            nextTimestamp.millisecondsSinceEpoch,
          ),
          'currentTimestampMs': LogValue.number(
            existingState.lastSyncAt!.millisecondsSinceEpoch,
          ),
        },
      );
      return;
    }

    AppLogger.instance.event(
      LogEvents.syncCursorAdvanceTrace,
      fields: {
        'entityType': LogValue.token(entityType),
        'cursorKind': LogValue.token('timestamp'),
        'reason': LogValue.token('advance'),
        'nextTimestampMs': LogValue.number(
          nextTimestamp.millisecondsSinceEpoch,
        ),
      },
    );

    if (existingState != null) {
      await (_db.update(_db.syncState)
            ..where((t) => t.id.equals(existingState.id)))
          .write(SyncStateCompanion(lastSyncAt: Value(nextTimestamp)));
    } else {
      await _db
          .into(_db.syncState)
          .insert(
            SyncStateCompanion.insert(
              entityType: entityType,
              lastSyncAt: Value(nextTimestamp),
            ),
          );
    }
  }

  /// Atomically advance [entityType] to the v2 [seq] cursor.
  ///
  /// A lower sequence is treated as corruption or account-reset state: it is
  /// logged as an error and rejected without throwing. An equal sequence is an
  /// idempotent redelivery and is a complete no-op, including no
  /// [maxUpdatedAt] update. When the sequence advances, [maxUpdatedAt] is
  /// retained only when it is strictly newer than the stored legacy timestamp,
  /// and both fields are written in the same row operation.
  Future<void> setChangeSeqCursor(
    String entityType,
    BigInt seq, {
    DateTime? maxUpdatedAt,
  }) async {
    if (seq.isNegative) {
      AppLogger.instance.event(
        LogEvents.syncCursorAdvanceBlocked,
        fields: {
          'entityType': LogValue.token(entityType),
          'cursorKind': LogValue.token('change_sequence'),
          'reason': LogValue.token('negative'),
        },
      );
      return;
    }

    await _db.transaction(() async {
      final existingState = await (_db.select(
        _db.syncState,
      )..where((t) => t.entityType.equals(entityType))).getSingleOrNull();
      final currentCursor = _decodeCursor(entityType, existingState);

      if (currentCursor.isV2) {
        final comparison = seq.compareTo(currentCursor.changeSeq!);
        if (comparison < 0) {
          AppLogger.instance.event(
            LogEvents.syncCursorAdvanceBlocked,
            fields: {
              'entityType': LogValue.token(entityType),
              'cursorKind': LogValue.token('change_sequence'),
              'reason': LogValue.token('regression'),
              'nextSequence': LogValue.token(seq.toString()),
              'currentSequence': LogValue.token(
                currentCursor.changeSeq!.toString(),
              ),
            },
          );
          return;
        }
        if (comparison == 0) {
          AppLogger.instance.event(
            LogEvents.syncCursorAdvanceTrace,
            fields: {
              'entityType': LogValue.token(entityType),
              'cursorKind': LogValue.token('change_sequence'),
              'reason': LogValue.token('idempotent'),
              'nextSequence': LogValue.token(seq.toString()),
            },
          );
          return;
        }
      }

      final encodedCursor = jsonEncode({'v': 2, 'seq': seq.toString()});
      final candidateUpdatedAt = maxUpdatedAt?.toUtc();
      final shouldUpdateLastSyncAt =
          candidateUpdatedAt != null &&
          (existingState?.lastSyncAt == null ||
              candidateUpdatedAt.isAfter(existingState!.lastSyncAt!));
      final lastSyncAt = shouldUpdateLastSyncAt
          ? Value<DateTime?>(candidateUpdatedAt)
          : const Value<DateTime?>.absent();

      if (existingState != null) {
        await (_db.update(
          _db.syncState,
        )..where((t) => t.id.equals(existingState.id))).write(
          SyncStateCompanion(
            lastSyncAt: lastSyncAt,
            lastSyncCursor: Value(encodedCursor),
          ),
        );
      } else {
        await _db
            .into(_db.syncState)
            .insert(
              SyncStateCompanion.insert(
                entityType: entityType,
                lastSyncAt: lastSyncAt,
                lastSyncCursor: Value(encodedCursor),
              ),
            );
      }
    });
  }

  /// Whether [entityType] currently decodes to a v1 timestamp cursor.
  Future<bool> isLegacy(String entityType) async {
    return (await getCursor(entityType)).isLegacy;
  }

  /// Whether [entityType] lacks a valid v2 cursor and requires v2 bootstrap.
  ///
  /// This is `true` for both legacy timestamp state and no usable cursor state
  /// (including absent or malformed cursor JSON), matching the rollout rule
  /// that every absent/non-v2 `last_sync_cursor` enters reconciliation. It is
  /// `false` only for a valid v2 sequence cursor.
  Future<bool> needsV2Bootstrap(String entityType) async {
    return !(await getCursor(entityType)).isV2;
  }

  SyncCursor _decodeCursor(String entityType, SyncStateData? state) {
    final encodedCursor = state?.lastSyncCursor;
    if (encodedCursor != null) {
      var reason = 'invalid';
      try {
        final decoded = jsonDecode(encodedCursor);
        if (decoded is! Map<String, dynamic>) {
          reason = 'invalid_shape';
          throw const FormatException('cursor JSON must be an object');
        }
        if (decoded['v'] != 2) {
          reason = 'invalid_version';
          throw const FormatException('cursor version must be 2');
        }

        final encodedSeq = decoded['seq'];
        if (encodedSeq is! String) {
          reason = 'invalid_sequence';
          throw const FormatException('cursor sequence must be a string');
        }

        final seq = BigInt.tryParse(encodedSeq);
        if (!_decimalSequencePattern.hasMatch(encodedSeq) ||
            seq == null ||
            seq.isNegative) {
          reason = 'invalid_sequence';
          throw const FormatException(
            'cursor sequence must be a non-negative decimal',
          );
        }
        return SyncCursor.v2(seq);
      } catch (e) {
        AppLogger.instance.event(
          LogEvents.syncCursorReadDegraded,
          fields: {
            'entityType': LogValue.token(entityType),
            'cursorKind': LogValue.token('persisted'),
            'reason': LogValue.token(reason),
          },
          error: SyncLog.unwrapCause(e),
          localErrorDetail: true,
        );
      }
    }

    final legacyUpdatedAt = state?.lastSyncAt;
    if (legacyUpdatedAt != null) {
      return SyncCursor.legacy(legacyUpdatedAt);
    }
    return const SyncCursor.none();
  }

  /// Wipe every v1 and v2 cursor row, preserving pending user read marks.
  ///
  /// Used by `forceResync()` to trigger a full re-pull. Both cursor fields live
  /// in the same `sync_state` row, so deleting the rows clears both formats.
  Future<void> clearAll() async {
    await (_db.delete(
      _db.syncState,
    )..where((row) => row.entityType.equals(readStatusRetryKey).not())).go();
  }

  /// Wipe every v1 and v2 cursor for the named entity types.
  ///
  /// Both cursor fields live in the same `sync_state` row, so deleting only
  /// the matching rows scopes recovery without forcing unrelated entities to
  /// perform a full re-pull.
  Future<void> clearFor(Iterable<String> entityTypes) async {
    final types = entityTypes.toSet();
    if (types.isEmpty) return;
    await (_db.delete(
      _db.syncState,
    )..where((row) => row.entityType.isIn(types))).go();
  }
}
