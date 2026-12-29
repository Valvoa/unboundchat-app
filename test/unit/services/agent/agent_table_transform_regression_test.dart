// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/agent_table_transform.dart';

void main() {
  test('nnovf header allocation preserves suffixed names and every cell', () {
    final table = parseAgentCsvTable('a,a,a_2,a\n1,2,3,4');
    expect(table.columns.toSet(), hasLength(4));
    expect(table.rows.single.values, ['1', '2', '3', '4']);
    final normalized = transformAgentTable(
      parseAgentCsvTable('A!,A?,a_2\n1,2,3'),
      const AgentTableTransformRequest(
        operations: [
          AgentTableTransformOperation(
            kind: AgentTableTransformKind.normalizeHeaders,
          ),
        ],
      ),
    ).table;
    expect(normalized.columns.toSet(), hasLength(3));
    expect(normalized.rows.single.values, ['1', '2', '3']);
  });

  test('8fqd8 rejects reserved and repeated aggregate output names', () {
    for (final alias in ['group', 'row_count', 'region']) {
      final args = <String, dynamic>{
        'group_by': 'region',
        'aggregations': [
          {'op': 'sum', 'column': 'amount', 'as': alias},
        ],
      };
      expect(
        parseAgentTableTransformRequest(args, ['region', 'amount']).error,
        isNotNull,
        reason: alias,
      );
      expect(
        parseAgentTableTransformRequest(
          {
            'operations': [
              {
                'op': 'group_by',
                'column': 'region',
                'aggregations': args['aggregations'],
              },
            ],
          },
          ['region', 'amount'],
        ).error,
        isNotNull,
        reason: alias,
      );
    }
    expect(
      parseAgentTableAggregations(
        [
          {'op': 'sum', 'column': 'amount', 'as': 'total'},
          {'op': 'count', 'as': 'total'},
        ],
        ['region', 'amount'],
      ).error,
      isNotNull,
    );
    expect(
      parseAgentTableAggregations(
        [
          {'op': 'sum', 'column': 'amount', 'as': 'total'},
        ],
        ['region', 'amount'],
      ).error,
      isNull,
    );
    expect(
      () => queryAgentTable(
        parseAgentCsvTable('region,amount\neast,2'),
        const AgentTableQueryRequest(
          groupBy: 'region',
          aggregations: [
            AgentTableAggregation(op: 'sum', column: 'amount', asName: 'group'),
          ],
        ),
      ),
      throwsArgumentError,
    );
  });

  test('4jvvg queries retain source truncation for records and groups', () {
    for (final table in [
      parseAgentCsvTable('value\n12345', maxCellChars: 3),
      parseAgentCsvTable('value\n1\n2', maxRows: 1),
    ]) {
      expect(table.truncated, isTrue);
      for (final groupBy in <String?>[null, 'value']) {
        final result = queryAgentTable(
          table,
          AgentTableQueryRequest(
            groupBy: groupBy,
            filters: const [
              AgentTableFilter(column: 'value', op: 'eq', value: 'missing'),
            ],
          ),
        );
        expect(result.truncated, isTrue);
        expect(result.matchedRowCount, 0);
      }
    }
  });

  test('pplfi mixed numeric and text ordering is transitive', () {
    const values = ['2', '10', '1x', '', 'A', '-3', '2.0'];
    for (final a in values) {
      for (final b in values) {
        for (final c in values) {
          if (compareAgentTableCells(a, b) <= 0 &&
              compareAgentTableCells(b, c) <= 0) {
            expect(
              compareAgentTableCells(a, c),
              lessThanOrEqualTo(0),
              reason: '$a <= $b <= $c',
            );
          }
        }
      }
    }
    final sorted = queryAgentTable(
      parseAgentCsvTable('v\n10\n1x\n2'),
      const AgentTableQueryRequest(sort: AgentTableSort(column: 'v')),
    );
    expect(sorted.records.map((row) => row['v']), ['2', '10', '1x']);
  });

  test('5j9d1 discarded CSV columns mark truncation', () {
    for (final input in ['a,b,c\n1,2,3', 'a,b\n1,2,', 'a,b,c\n']) {
      final table = parseAgentCsvTable(input, maxColumns: 2);
      expect(table.truncated, isTrue, reason: input);
      expect(table.columnCount, lessThanOrEqualTo(2));
    }
    expect(parseAgentCsvTable('a,b\n1,2', maxColumns: 2).truncated, isFalse);
    expect(parseAgentCsvTable(',discarded', maxColumns: 1).truncated, isTrue);
  });

  test('uhbke decoded escaped quotes obey the cell bound', () {
    final table = parseAgentCsvTable('v\n"${'""' * 5}"', maxCellChars: 2);
    expect(table.rows.single['v'], '""');
    expect(table.truncated, isTrue);
    final exact = parseAgentCsvTable('v\n"${'""' * 2}"', maxCellChars: 2);
    expect(exact.rows.single['v'], '""');
    expect(exact.truncated, isFalse);
  });
}
