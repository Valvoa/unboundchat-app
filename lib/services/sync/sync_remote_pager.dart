// SPDX-License-Identifier: MIT
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/errors/exceptions.dart';
import 'sync_types.dart' show SyncStateError;

typedef SyncRemoteQueryBuilder =
    PostgrestFilterBuilder<PostgrestList> Function();
typedef SyncRemotePageBounder =
    Future<PostgrestList> Function(Future<PostgrestList> operation);

enum _SyncRemotePrimaryKeyType { timestamp, integerSequence }

/// Describes the ordered keyset used by [SyncRemotePager].
///
/// [SyncRemoteKeyset.timestamp] is the legacy v1 shape and defaults to
/// `(updated_at, sync_id)`. [SyncRemoteKeyset.sequence] is the cursor-v2 shape
/// and defaults to `(change_seq, sync_id)`, comparing sequence values as
/// [BigInt]s rather than timestamps.
final class SyncRemoteKeyset {
  const SyncRemoteKeyset.timestamp({
    this.primaryKeyColumn = 'updated_at',
    this.tieBreakerColumn = 'sync_id',
  }) : _primaryKeyType = _SyncRemotePrimaryKeyType.timestamp,
       upperBound = null;

  /// Creates an integer-sequence keyset with an optional inclusive bound.
  ///
  /// The pager adds `primaryKeyColumn <= upperBound` to every page query. The
  /// caller's [SyncRemoteQueryBuilder] remains responsible for the initial
  /// exclusive lower bound and all ownership/tombstone filters, producing the
  /// cursor-v2 window `L < change_seq <= H`.
  const SyncRemoteKeyset.sequence({
    this.primaryKeyColumn = 'change_seq',
    this.tieBreakerColumn = 'sync_id',
    this.upperBound,
  }) : _primaryKeyType = _SyncRemotePrimaryKeyType.integerSequence;

  final String primaryKeyColumn;
  final String tieBreakerColumn;
  final BigInt? upperBound;
  final _SyncRemotePrimaryKeyType _primaryKeyType;
}

/// Exhausts a sync-table query without relying on PostgREST's row cap.
///
/// With the default [SyncRemoteKeyset.timestamp], this preserves the v1
/// `(updated_at, sync_id)` behavior. Pass [SyncRemoteKeyset.sequence] for v2
/// `(change_seq, sync_id)` paging and, when a committed horizon is captured,
/// provide it as that keyset's `upperBound`.
///
/// Callers supply ownership, tombstone, and initial exclusive-lower-bound
/// filters in `buildQuery`. The pager adds any configured inclusive upper
/// bound, the continuation predicate, deterministic ordering, and a bounded
/// page size.
final class SyncRemotePager {
  SyncRemotePager._();

  static final RegExp _decimalSequencePattern = RegExp(r'^[0-9]+$');
  static const int pageSize = 500;

  static Stream<List<Map<String, dynamic>>> pages({
    required SyncRemoteQueryBuilder buildQuery,
    SyncRemoteKeyset keyset = const SyncRemoteKeyset.timestamp(),
    int pageSize = SyncRemotePager.pageSize,
    SyncRemotePageBounder? boundPage,
  }) async* {
    if (pageSize < 1) {
      throw ArgumentError.value(pageSize, 'pageSize', 'must be positive');
    }

    String? afterPrimaryKey;
    String? afterTieBreaker;

    while (true) {
      var query = buildQuery();
      final upperBound = keyset.upperBound;
      if (upperBound != null) {
        query = query.lte(keyset.primaryKeyColumn, upperBound.toString());
      }
      if (afterPrimaryKey != null && afterTieBreaker != null) {
        query = query.or(
          _continuationFilter(
            primaryKeyColumn: keyset.primaryKeyColumn,
            primaryKey: afterPrimaryKey,
            tieBreakerColumn: keyset.tieBreakerColumn,
            tieBreaker: afterTieBreaker,
          ),
        );
      }

      final pageOperation = query
          .order(keyset.primaryKeyColumn, ascending: true)
          .order(keyset.tieBreakerColumn, ascending: true)
          .limit(pageSize);
      final response = await (boundPage == null
          ? pageOperation
          : boundPage(pageOperation));
      final rows = List<Map<String, dynamic>>.from(response);
      if (rows.isEmpty) return;

      _validatePage(
        rows,
        keyset: keyset,
        afterPrimaryKey: afterPrimaryKey,
        afterTieBreaker: afterTieBreaker,
      );
      yield rows;

      final last = rows.last;
      afterPrimaryKey = _primaryKeyFilterValue(
        last[keyset.primaryKeyColumn]!,
        keyset,
      );
      afterTieBreaker = last[keyset.tieBreakerColumn] as String;
    }
  }

  static Future<List<Map<String, dynamic>>> fetchAll({
    required SyncRemoteQueryBuilder buildQuery,
    SyncRemoteKeyset keyset = const SyncRemoteKeyset.timestamp(),
    int pageSize = SyncRemotePager.pageSize,
    SyncRemotePageBounder? boundPage,
  }) async {
    final rows = <Map<String, dynamic>>[];
    await for (final page in pages(
      buildQuery: buildQuery,
      keyset: keyset,
      pageSize: pageSize,
      boundPage: boundPage,
    )) {
      rows.addAll(page);
    }
    return rows;
  }

  static Future<int> count({
    required SyncRemoteQueryBuilder buildQuery,
    SyncRemoteKeyset keyset = const SyncRemoteKeyset.timestamp(),
    int pageSize = SyncRemotePager.pageSize,
    SyncRemotePageBounder? boundPage,
  }) async {
    var count = 0;
    await for (final page in pages(
      buildQuery: buildQuery,
      keyset: keyset,
      pageSize: pageSize,
      boundPage: boundPage,
    )) {
      count += page.length;
    }
    return count;
  }

  static String _continuationFilter({
    required String primaryKeyColumn,
    required String primaryKey,
    required String tieBreakerColumn,
    required String tieBreaker,
  }) {
    final primary = _quoteFilterValue(primaryKey);
    final tie = _quoteFilterValue(tieBreaker);
    return '$primaryKeyColumn.gt.$primary,'
        'and($primaryKeyColumn.eq.$primary,'
        '$tieBreakerColumn.gt.$tie)';
  }

  static String _quoteFilterValue(String value) {
    final escaped = value.replaceAll(r'\', r'\\').replaceAll('"', r'\"');
    return '"$escaped"';
  }

  static void _validatePage(
    List<Map<String, dynamic>> rows, {
    required SyncRemoteKeyset keyset,
    required String? afterPrimaryKey,
    required String? afterTieBreaker,
  }) {
    Object? previousPrimary = afterPrimaryKey == null
        ? null
        : _parsePrimaryKey(afterPrimaryKey, keyset);
    var previousTieBreaker = afterTieBreaker;

    if (afterPrimaryKey != null && previousPrimary == null) {
      if (keyset._primaryKeyType == _SyncRemotePrimaryKeyType.timestamp) {
        throw SyncStateError(
          AppErrorCode.syncPageKeyInvalid,
          'Invalid sync keyset timestamp: $afterPrimaryKey',
        );
      }
      throw SyncStateError(
        AppErrorCode.syncPageKeyInvalid,
        'Invalid sync keyset ${keyset.primaryKeyColumn}: $afterPrimaryKey',
      );
    }

    for (final row in rows) {
      final primaryKey = row[keyset.primaryKeyColumn];
      final tieBreaker = row[keyset.tieBreakerColumn];
      if (!_hasSupportedPrimaryKeyType(primaryKey, keyset) ||
          tieBreaker is! String ||
          tieBreaker.isEmpty) {
        throw SyncStateError(
          AppErrorCode.syncPageKeyMissing,
          'Sync page row is missing a valid '
          '${keyset.primaryKeyColumn}/${keyset.tieBreakerColumn} keyset',
        );
      }
      final parsedPrimary = _parsePrimaryKey(primaryKey!, keyset);
      if (parsedPrimary == null) {
        throw SyncStateError(
          AppErrorCode.syncPageKeyInvalid,
          'Invalid sync row ${keyset.primaryKeyColumn}: $primaryKey',
        );
      }

      if (previousPrimary != null) {
        final primaryComparison = _comparePrimaryKeys(
          parsedPrimary,
          previousPrimary,
          keyset,
        );
        if (primaryComparison < 0 ||
            (primaryComparison == 0 &&
                tieBreaker.compareTo(previousTieBreaker!) <= 0)) {
          throw SyncStateError(
            AppErrorCode.syncPageNotAdvancing,
            'Sync page did not advance its '
            '(${keyset.primaryKeyColumn}, ${keyset.tieBreakerColumn}) keyset',
          );
        }
      }
      previousPrimary = parsedPrimary;
      previousTieBreaker = tieBreaker;
    }
  }

  static bool _hasSupportedPrimaryKeyType(
    Object? value,
    SyncRemoteKeyset keyset,
  ) {
    return switch (keyset._primaryKeyType) {
      _SyncRemotePrimaryKeyType.timestamp => value is String,
      _SyncRemotePrimaryKeyType.integerSequence =>
        value is int || value is BigInt || value is String,
    };
  }

  static Object? _parsePrimaryKey(Object value, SyncRemoteKeyset keyset) {
    return switch (keyset._primaryKeyType) {
      _SyncRemotePrimaryKeyType.timestamp => DateTime.tryParse(
        value as String,
      )?.toUtc(),
      _SyncRemotePrimaryKeyType.integerSequence => switch (value) {
        BigInt sequence when !sequence.isNegative => sequence,
        int sequence when sequence >= 0 => BigInt.from(sequence),
        String sequence when _decimalSequencePattern.hasMatch(sequence) =>
          BigInt.tryParse(sequence),
        _ => null,
      },
    };
  }

  static int _comparePrimaryKeys(
    Object current,
    Object previous,
    SyncRemoteKeyset keyset,
  ) {
    return switch (keyset._primaryKeyType) {
      _SyncRemotePrimaryKeyType.timestamp => (current as DateTime).compareTo(
        previous as DateTime,
      ),
      _SyncRemotePrimaryKeyType.integerSequence =>
        (current as BigInt).compareTo(previous as BigInt),
    };
  }

  static String _primaryKeyFilterValue(Object value, SyncRemoteKeyset keyset) {
    return switch (keyset._primaryKeyType) {
      _SyncRemotePrimaryKeyType.timestamp => value as String,
      _SyncRemotePrimaryKeyType.integerSequence =>
        (value is BigInt ? value : BigInt.parse(value.toString())).toString(),
    };
  }
}
