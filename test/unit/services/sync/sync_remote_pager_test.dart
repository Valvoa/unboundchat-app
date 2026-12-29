// SPDX-License-Identifier: MIT
// Mocktail's Mock is immutable, while these private fluent builders accumulate
// one query's filters before execution.
// ignore_for_file: must_be_immutable

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/services/sync/sync_remote_pager.dart';
import 'package:unboundchat/core/errors/exceptions.dart';

import '../../../helpers/fake_sync_server.dart';

void main() {
  group('SyncRemotePager cursor v2', () {
    test('pulls more than two 500-row pages through the v2 keyset', () async {
      final server = FakeSyncServer.entitled(
        now: () => DateTime.utc(2026, 7, 24),
      );
      final client = server.newClient(userId: 'pager-v2-bulk');
      await client.push(
        type: SyncEntityType.conversation,
        batch: List.generate(1105, (index) => _encryptedRow('row-$index')),
      );
      final horizon = await client.getSyncChangeHorizon();
      final upperBound = BigInt.from(horizon['committed_head'] as int);
      final source = _V2QuerySource(
        client: client,
        type: SyncEntityType.conversation,
        lowerExclusive: 0,
      );

      final rows = await SyncRemotePager.fetchAll(
        buildQuery: source.buildQuery,
        keyset: SyncRemoteKeyset.sequence(upperBound: upperBound),
      );

      expect(rows, hasLength(1105));
      expect(
        rows.map((row) => BigInt.parse(row['change_seq'] as String)),
        orderedEquals(List.generate(1105, (index) => BigInt.from(index + 1))),
      );
      expect(source.requests, hasLength(4));
      expect(
        source.requests.map((request) => request.afterChangeSeq),
        orderedEquals([null, 500, 1000, 1105]),
      );
      expect(
        source.requests.every(
          (request) =>
              request.lowerExclusive == 0 &&
              request.upperInclusive == 1105 &&
              request.limit == SyncRemotePager.pageSize,
        ),
        isTrue,
      );
    });

    test('continues equal change_seq rows by ascending sync_id', () async {
      final server = FakeSyncServer.entitled(
        now: () => DateTime.utc(2026, 7, 24),
      );
      const userId = 'pager-v2-ties';
      final client = server.newClient(userId: userId);
      await client.push(
        type: SyncEntityType.conversation,
        batch: [
          _encryptedRow('a'),
          _encryptedRow('b'),
          _encryptedRow('c'),
          _encryptedRow('d'),
          _encryptedRow('e'),
        ],
      );
      for (final syncId in ['b', 'c', 'd']) {
        server.forceRowChangeSeq(
          userId: userId,
          type: SyncEntityType.conversation,
          syncId: syncId,
          changeSeq: 2,
        );
      }
      final source = _V2QuerySource(
        client: client,
        type: SyncEntityType.conversation,
        lowerExclusive: 0,
      );

      final rows = await SyncRemotePager.fetchAll(
        buildQuery: source.buildQuery,
        keyset: SyncRemoteKeyset.sequence(upperBound: BigInt.from(5)),
        pageSize: 3,
      );

      expect(
        rows.map((row) => (row['change_seq'], row['sync_id'])),
        orderedEquals([
          ('1', 'a'),
          ('2', 'b'),
          ('2', 'c'),
          ('2', 'd'),
          ('5', 'e'),
        ]),
      );
      expect(source.requests, hasLength(3));
      expect(source.requests[1].afterChangeSeq, 2);
      expect(source.requests[1].afterSyncId, 'c');
    });

    test('applies the inclusive upper bound to every page', () async {
      final server = FakeSyncServer.entitled(
        now: () => DateTime.utc(2026, 7, 24),
      );
      final client = server.newClient(userId: 'pager-v2-upper-bound');
      await client.push(
        type: SyncEntityType.folder,
        batch: List.generate(12, (index) => _encryptedRow('folder-$index')),
      );
      final source = _V2QuerySource(
        client: client,
        type: SyncEntityType.folder,
        lowerExclusive: 2,
      );

      final rows = await SyncRemotePager.fetchAll(
        buildQuery: source.buildQuery,
        keyset: SyncRemoteKeyset.sequence(upperBound: BigInt.from(8)),
        pageSize: 3,
      );

      expect(
        rows.map((row) => row['change_seq']),
        orderedEquals(['3', '4', '5', '6', '7', '8']),
      );
      expect(
        source.requests.every(
          (request) =>
              request.lowerExclusive == 2 && request.upperInclusive == 8,
        ),
        isTrue,
      );
      expect(
        server.rowCount(userId: client.userId, type: SyncEntityType.folder),
        12,
      );
    });

    test('stops after an empty v2 page', () async {
      final server = FakeSyncServer.entitled();
      final client = server.newClient(userId: 'pager-v2-empty');
      final source = _V2QuerySource(
        client: client,
        type: SyncEntityType.costEvent,
        lowerExclusive: 0,
      );

      final pages = await SyncRemotePager.pages(
        buildQuery: source.buildQuery,
        keyset: SyncRemoteKeyset.sequence(upperBound: BigInt.zero),
      ).toList();

      expect(pages, isEmpty);
      expect(source.requests, hasLength(1));
      expect(source.requests.single.afterChangeSeq, isNull);
      expect(source.requests.single.afterSyncId, isNull);
    });

    test('compares decimal-string sequences as BigInt values', () async {
      final rows = [
        {'change_seq': '2147483648', 'sync_id': 'a'},
        {'change_seq': '100000000000000000000', 'sync_id': 'b'},
      ];
      var requestCount = 0;

      final result = await SyncRemotePager.fetchAll(
        buildQuery: () => _StaticPageBuilder(
          requestCount++ == 0 ? rows : const <Map<String, dynamic>>[],
        ),
        keyset: const SyncRemoteKeyset.sequence(),
      );

      expect(result, rows);
    });

    test('rejects a repeated v2 keyset pair', () async {
      final rows = [
        {'change_seq': '7', 'sync_id': 'same'},
        {'change_seq': 7, 'sync_id': 'same'},
      ];

      expect(
        () => SyncRemotePager.fetchAll(
          buildQuery: () => _StaticPageBuilder(rows),
          keyset: const SyncRemoteKeyset.sequence(),
        ),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            'Sync page did not advance its (change_seq, sync_id) keyset',
          ),
        ),
      );
    });
  });

  group('SyncRemotePager v1 compatibility', () {
    test(
      'keeps timestamp paging, tie-breaks, and empty-page termination',
      () async {
        const timestamp = '2026-07-24T10:00:00.000Z';
        final input = List.generate(
          1005,
          (index) => {
            'updated_at': timestamp,
            'sync_id': 'row-${index.toString().padLeft(4, '0')}',
          },
        );
        final source = _V1QuerySource(input);

        final rows = await SyncRemotePager.fetchAll(
          buildQuery: source.buildQuery,
        );

        expect(rows, orderedEquals(input));
        expect(source.requestCount, 4);
        expect(
          source.continuations,
          orderedEquals([
            null,
            (timestamp, 'row-0499'),
            (timestamp, 'row-0999'),
            (timestamp, 'row-1004'),
          ]),
        );
      },
    );

    test('keeps the malformed-key error text unchanged', () async {
      expect(
        () => SyncRemotePager.fetchAll(
          buildQuery: () => _StaticPageBuilder([
            {'updated_at': '2026-07-24T10:00:00Z', 'sync_id': ''},
          ]),
        ),
        _throwsStateError(
          'Sync page row is missing a valid updated_at/sync_id keyset',
        ),
      );
    });

    test('keeps the invalid-timestamp error text unchanged', () async {
      expect(
        () => SyncRemotePager.fetchAll(
          buildQuery: () => _StaticPageBuilder([
            {'updated_at': 'not-a-timestamp', 'sync_id': 'a'},
          ]),
        ),
        _throwsStateError('Invalid sync row updated_at: not-a-timestamp'),
      );
    });

    test('keeps the backward-key error text unchanged', () async {
      expect(
        () => SyncRemotePager.fetchAll(
          buildQuery: () => _StaticPageBuilder([
            {'updated_at': '2026-07-24T10:00:01Z', 'sync_id': 'b'},
            {'updated_at': '2026-07-24T10:00:00Z', 'sync_id': 'c'},
          ]),
        ),
        _throwsStateError(
          'Sync page did not advance its (updated_at, sync_id) keyset',
        ),
      );
    });

    test('keeps the repeated-key error text unchanged', () async {
      expect(
        () => SyncRemotePager.fetchAll(
          buildQuery: () => _StaticPageBuilder([
            {'updated_at': '2026-07-24T10:00:00Z', 'sync_id': 'same'},
            {'updated_at': '2026-07-24T10:00:00Z', 'sync_id': 'same'},
          ]),
        ),
        _throwsStateError(
          'Sync page did not advance its (updated_at, sync_id) keyset',
        ),
      );
    });
  });
}

EncryptedRow _encryptedRow(String syncId) => EncryptedRow(
  syncId: syncId,
  encryptedContent: 'ciphertext-$syncId',
  nonce: 'nonce-$syncId',
);

Matcher _throwsStateError(String message) => throwsA(
  isA<StateError>()
      .having((error) => error.message, 'message', message)
      .having(
        (error) =>
            error is LoggableError ? (error as LoggableError).errorCode : null,
        'source code',
        message.startsWith('Sync page did not advance')
            ? 'sync_page_not_advancing'
            : message.startsWith('Invalid sync row')
            ? 'sync_page_key_invalid'
            : 'sync_page_key_missing',
      ),
);

typedef _V2Request = ({
  int lowerExclusive,
  int upperInclusive,
  int? afterChangeSeq,
  String? afterSyncId,
  int limit,
});

final class _V2QuerySource {
  _V2QuerySource({
    required this.client,
    required this.type,
    required this.lowerExclusive,
  });

  final FakeSyncServerClient client;
  final SyncEntityType type;
  final int lowerExclusive;
  final List<_V2Request> requests = [];

  PostgrestFilterBuilder<PostgrestList> buildQuery() {
    return _V2SelectBuilder(
      client: client,
      type: type,
      requests: requests,
    ).gt('change_seq', lowerExclusive.toString());
  }
}

abstract class _TestSelectBuilder extends Mock
    implements PostgrestFilterBuilder<PostgrestList> {
  final List<({String column, bool ascending})> orders = [];
  int? limitCount;

  Future<PostgrestList> execute();

  @override
  PostgrestTransformBuilder<PostgrestList> order(
    String column, {
    bool ascending = false,
    bool nullsFirst = false,
    String? referencedTable,
  }) {
    orders.add((column: column, ascending: ascending));
    return this;
  }

  @override
  PostgrestTransformBuilder<PostgrestList> limit(
    int count, {
    String? referencedTable,
  }) {
    limitCount = count;
    return this;
  }

  @override
  Future<R> then<R>(
    FutureOr<R> Function(PostgrestList value) onValue, {
    Function? onError,
  }) => execute().then(onValue, onError: onError);

  @override
  Future<PostgrestList> catchError(
    Function onError, {
    bool Function(Object error)? test,
  }) => execute().catchError(onError, test: test);

  @override
  Future<PostgrestList> whenComplete(FutureOr<void> Function() action) =>
      execute().whenComplete(action);

  @override
  Future<PostgrestList> timeout(
    Duration timeLimit, {
    FutureOr<PostgrestList> Function()? onTimeout,
  }) => execute().timeout(timeLimit, onTimeout: onTimeout);

  @override
  Stream<PostgrestList> asStream() => execute().asStream();
}

final class _V2SelectBuilder extends _TestSelectBuilder {
  _V2SelectBuilder({
    required this.client,
    required this.type,
    required this.requests,
  });

  final FakeSyncServerClient client;
  final SyncEntityType type;
  final List<_V2Request> requests;
  final List<({String column, Object value})> _gtFilters = [];
  final List<({String column, Object value})> _lteFilters = [];
  final List<String> _orFilters = [];

  @override
  PostgrestFilterBuilder<PostgrestList> gt(String column, Object value) {
    _gtFilters.add((column: column, value: value));
    return this;
  }

  @override
  PostgrestFilterBuilder<PostgrestList> lte(String column, Object value) {
    _lteFilters.add((column: column, value: value));
    return this;
  }

  @override
  PostgrestFilterBuilder<PostgrestList> or(
    String filters, {
    String? referencedTable,
  }) {
    if (referencedTable != null) {
      throw UnsupportedError('referenced-table filters are not supported');
    }
    _orFilters.add(filters);
    return this;
  }

  @override
  Future<PostgrestList> execute() async {
    expect(
      orders,
      orderedEquals([
        (column: 'change_seq', ascending: true),
        (column: 'sync_id', ascending: true),
      ]),
    );
    final lowerExclusive = int.parse(
      _singleFilter(_gtFilters, 'change_seq').toString(),
    );
    final upperInclusive = int.parse(
      _singleFilter(_lteFilters, 'change_seq').toString(),
    );
    int? afterChangeSeq;
    String? afterSyncId;
    if (_orFilters.isNotEmpty) {
      final match = RegExp(
        r'^change_seq\.gt\."([^"]+)",and\(change_seq\.eq\."([^"]+)",sync_id\.gt\."([^"]+)"\)$',
      ).firstMatch(_orFilters.single);
      if (match == null || match.group(1) != match.group(2)) {
        throw StateError('Unsupported v2 continuation: ${_orFilters.single}');
      }
      afterChangeSeq = int.parse(match.group(1)!);
      afterSyncId = match.group(3)!;
    }
    final pageLimit = limitCount!;
    requests.add((
      lowerExclusive: lowerExclusive,
      upperInclusive: upperInclusive,
      afterChangeSeq: afterChangeSeq,
      afterSyncId: afterSyncId,
      limit: pageLimit,
    ));
    final result = await client.pullV2(
      type: type,
      lowerExclusive: lowerExclusive,
      upperInclusive: upperInclusive,
      afterChangeSeq: afterChangeSeq,
      afterSyncId: afterSyncId,
      limit: pageLimit,
    );
    return result.rows
        .map(
          (row) => <String, dynamic>{
            'change_seq': row.changeSeq.toString(),
            'sync_id': row.syncId,
          },
        )
        .toList();
  }

  Object _singleFilter(
    List<({String column, Object value})> filters,
    String column,
  ) {
    return filters.singleWhere((filter) => filter.column == column).value;
  }
}

final class _V1QuerySource {
  _V1QuerySource(this.rows);

  final List<Map<String, dynamic>> rows;
  final List<(String, String)?> continuations = [];
  int requestCount = 0;

  PostgrestFilterBuilder<PostgrestList> buildQuery() => _V1SelectBuilder(this);
}

final class _V1SelectBuilder extends _TestSelectBuilder {
  _V1SelectBuilder(this.source);

  final _V1QuerySource source;
  final List<String> _orFilters = [];

  @override
  PostgrestFilterBuilder<PostgrestList> or(
    String filters, {
    String? referencedTable,
  }) {
    _orFilters.add(filters);
    return this;
  }

  @override
  Future<PostgrestList> execute() async {
    expect(
      orders,
      orderedEquals([
        (column: 'updated_at', ascending: true),
        (column: 'sync_id', ascending: true),
      ]),
    );
    (String, String)? continuation;
    if (_orFilters.isNotEmpty) {
      final match = RegExp(
        r'^updated_at\.gt\."([^"]+)",and\(updated_at\.eq\."([^"]+)",sync_id\.gt\."([^"]+)"\)$',
      ).firstMatch(_orFilters.single);
      if (match == null || match.group(1) != match.group(2)) {
        throw StateError('Unsupported v1 continuation: ${_orFilters.single}');
      }
      continuation = (match.group(1)!, match.group(3)!);
    }
    source
      ..requestCount += 1
      ..continuations.add(continuation);
    final matching = source.rows.where((row) {
      if (continuation == null) return true;
      final timeComparison = DateTime.parse(
        row['updated_at'] as String,
      ).compareTo(DateTime.parse(continuation.$1));
      return timeComparison > 0 ||
          (timeComparison == 0 &&
              (row['sync_id'] as String).compareTo(continuation.$2) > 0);
    });
    return matching.take(limitCount!).toList();
  }
}

final class _StaticPageBuilder extends _TestSelectBuilder {
  _StaticPageBuilder(this.rows);

  final PostgrestList rows;

  @override
  PostgrestFilterBuilder<PostgrestList> or(
    String filters, {
    String? referencedTable,
  }) => this;

  @override
  Future<PostgrestList> execute() async => rows;
}
