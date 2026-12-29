// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/workspace/presentation/widgets/csv_table_view.dart';

void main() {
  test(
    'CSV bounds allocated columns even for hundreds of thousands of fields',
    () {
      final rows = parseDelimited('a${',' * 300000}last\n1,2');
      expect(rows.first.length, lessThanOrEqualTo(64));
      expect(rows.last, ['1', '2']);
    },
  );
  test('CSV ignores quoted delimiters and newlines in discarded columns', () {
    final first = List.filled(64, 'visible').join(',');
    final rows = parseDelimited(
      '$first,"discarded\nline,""quote""",tail\r\n"kept,field","two\nlines"',
    );
    expect(rows.first, List.filled(64, 'visible'));
    expect(rows.last, ['kept,field', 'two\nlines']);
  });
  test(
    'CSV bounds total rectangular display cells including ragged padding',
    () {
      final rows = parseDelimited(
        '${'x\n' * 4500}${List.filled(64, 'wide').join(',')}',
      );
      final columns = rows.fold<int>(
        0,
        (count, row) => row.length > count ? row.length : count,
      );
      expect(rows.length * columns, lessThanOrEqualTo(20000));
    },
  );
  test('CSV bounds retained cells in a dense table', () {
    final rows = parseDelimited('${List.filled(64, 'x').join(',')}\n' * 5000);
    expect(
      rows.fold<int>(0, (count, row) => count + row.length),
      lessThanOrEqualTo(20000),
    );
  });
}
