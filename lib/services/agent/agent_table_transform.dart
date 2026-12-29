// SPDX-License-Identifier: MIT
import 'dart:convert';

const agentTableDefaultMaxRows = 5000;
const agentTableDefaultMaxColumns = 80;
const agentTableDefaultMaxCellChars = 2000;

/// Returns bounded CSV rows together with whether parsing truncated the input.
class AgentCsvParseResult {
  const AgentCsvParseResult(this.rows, this.truncated);

  final List<List<String>> rows;
  final bool truncated;
}

/// Holds normalized table columns and rows while retaining their raw forms.
class AgentTableData {
  const AgentTableData({
    required this.columns,
    required this.rawHeaders,
    required this.rawRows,
    required this.rows,
    required this.truncated,
  });

  static const empty = AgentTableData(
    columns: [],
    rawHeaders: [],
    rawRows: [],
    rows: [],
    truncated: false,
  );

  final List<String> columns;
  final List<String> rawHeaders;
  final List<List<String>> rawRows;
  final List<Map<String, String>> rows;
  final bool truncated;

  int get rowCount => rows.length;
  int get columnCount => columns.length;

  List<Map<String, String>> preview(int limit, {List<String>? selectColumns}) {
    final columnsToReturn = selectColumns ?? columns;
    return rows
        .take(limit)
        .map((row) {
          return {
            for (final column in columnsToReturn) column: row[column] ?? '',
          };
        })
        .toList(growable: false);
  }

  List<List<String>> toDelimitedRows({bool includeHeader = true}) {
    return [
      if (includeHeader) columns,
      for (final row in rows) [for (final column in columns) row[column] ?? ''],
    ];
  }
}

/// Specifies a column predicate for an agent table query or transform.
class AgentTableFilter {
  const AgentTableFilter({required this.column, required this.op, this.value});

  final String column;
  final String op;
  final String? value;
}

/// Specifies the column and direction used to order agent table rows.
class AgentTableSort {
  const AgentTableSort({required this.column, this.descending = false});

  final String column;
  final bool descending;
}

/// Specifies a named aggregation over an optional table column.
class AgentTableAggregation {
  const AgentTableAggregation({required this.op, this.column, this.asName});

  final String op;
  final String? column;
  final String? asName;
}

/// Returns parsed table filters or a validation error.
class AgentTableFilterParseResult {
  const AgentTableFilterParseResult(this.filters, {this.error});

  final List<AgentTableFilter> filters;
  final String? error;
}

/// Returns a parsed table sort or a validation error.
class AgentTableSortParseResult {
  const AgentTableSortParseResult({this.sort, this.error});

  final AgentTableSort? sort;
  final String? error;
}

/// Returns parsed table aggregations or a validation error.
class AgentTableAggregationParseResult {
  const AgentTableAggregationParseResult(this.aggregations, {this.error});

  final List<AgentTableAggregation> aggregations;
  final String? error;
}

/// Returns validated selected columns or a validation error.
class AgentTableSelectColumnsParseResult {
  const AgentTableSelectColumnsParseResult(this.columns, {this.error});

  final List<String>? columns;
  final String? error;
}

/// Defines bounded filtering, sorting, selection, and aggregation for a table query.
class AgentTableQueryRequest {
  const AgentTableQueryRequest({
    this.filters = const [],
    this.sort,
    this.selectColumns,
    this.groupBy,
    this.aggregations = const [],
    this.limit = 25,
  });

  final List<AgentTableFilter> filters;
  final AgentTableSort? sort;
  final List<String>? selectColumns;
  final String? groupBy;
  final List<AgentTableAggregation> aggregations;
  final int limit;
}

/// Contains bounded table-query records, groups, counts, and truncation state.
class AgentTableQueryResult {
  const AgentTableQueryResult({
    required this.rowCount,
    required this.matchedRowCount,
    required this.records,
    required this.groups,
    required this.returnedRecordCount,
    required this.returnedGroupCount,
    required this.truncated,
    this.groupBy,
  });

  final int rowCount;
  final int matchedRowCount;
  final List<Map<String, String>> records;
  final List<Map<String, dynamic>> groups;
  final int returnedRecordCount;
  final int returnedGroupCount;
  final bool truncated;
  final String? groupBy;
}

enum AgentTableTransformKind {
  filter,
  sort,
  selectColumns,
  groupBy,
  dedupe,
  trimWhitespace,
  normalizeHeaders,
  fillMissing,
  dropMissing,
}

/// Describes one immutable operation in an agent table transformation pipeline.
class AgentTableTransformOperation {
  const AgentTableTransformOperation({
    required this.kind,
    this.filters = const [],
    this.sort,
    this.columns,
    this.groupBy,
    this.aggregations = const [],
    this.fillValue,
  });

  final AgentTableTransformKind kind;
  final List<AgentTableFilter> filters;
  final AgentTableSort? sort;
  final List<String>? columns;
  final String? groupBy;
  final List<AgentTableAggregation> aggregations;
  final String? fillValue;
}

/// Defines an ordered table transformation pipeline and preview bound.
class AgentTableTransformRequest {
  const AgentTableTransformRequest({
    required this.operations,
    this.previewLimit = 10,
  });

  final List<AgentTableTransformOperation> operations;
  final int previewLimit;
}

/// Returns a validated table transform request or a parsing error.
class AgentTableTransformParseResult {
  const AgentTableTransformParseResult({this.request, this.error});

  final AgentTableTransformRequest? request;
  final String? error;
}

/// Contains the derived table, bounded preview, and transformation summary.
class AgentTableTransformResult {
  const AgentTableTransformResult({
    required this.table,
    required this.preview,
    required this.summary,
  });

  final AgentTableData table;
  final List<Map<String, String>> preview;
  final Map<String, dynamic> summary;
}

AgentCsvParseResult parseAgentCsvRowsBounded(
  String input, {
  required int maxRows,
  required int maxColumns,
  required int maxCellChars,
}) {
  final rows = <List<String>>[];
  var row = <String>[];
  final cell = StringBuffer();
  var inQuotes = false;
  var truncated = false;

  void append(String char) {
    if (cell.length < maxCellChars) {
      cell.write(char);
    } else {
      truncated = true;
    }
  }

  void addCell() {
    if (row.length < maxColumns) {
      row.add(cell.toString());
    } else {
      truncated = true;
    }
  }

  for (var i = 0; i < input.length; i++) {
    final char = input[i];
    if (char == '"') {
      if (inQuotes && i + 1 < input.length && input[i + 1] == '"') {
        append('"');
        i++;
      } else {
        inQuotes = !inQuotes;
      }
      continue;
    }
    if (!inQuotes && char == ',') {
      addCell();
      cell.clear();
      continue;
    }
    if (!inQuotes && (char == '\n' || char == '\r')) {
      if (char == '\r' && i + 1 < input.length && input[i + 1] == '\n') {
        i++;
      }
      addCell();
      if (row.any((value) => value.isNotEmpty)) {
        rows.add(row);
        if (rows.length >= maxRows) {
          truncated = truncated || i + 1 < input.length;
          break;
        }
      }
      row = <String>[];
      cell.clear();
      continue;
    }
    append(char);
  }

  if (rows.length < maxRows) {
    addCell();
  }
  if (rows.length < maxRows && row.any((value) => value.isNotEmpty)) {
    rows.add(row);
  }

  return AgentCsvParseResult(rows, truncated);
}

AgentTableData parseAgentCsvTable(
  String text, {
  int maxRows = agentTableDefaultMaxRows,
  int maxColumns = agentTableDefaultMaxColumns,
  int maxCellChars = agentTableDefaultMaxCellChars,
}) {
  final parsed = parseAgentCsvRowsBounded(
    text,
    maxRows: maxRows + 1,
    maxColumns: maxColumns,
    maxCellChars: maxCellChars,
  );
  return agentTableFromDelimitedRows(
    parsed.rows,
    truncated: parsed.truncated,
    maxColumns: maxColumns,
  );
}

AgentTableData agentTableFromDelimitedRows(
  List<List<String>> rows, {
  required bool truncated,
  int maxColumns = agentTableDefaultMaxColumns,
}) {
  if (rows.isEmpty) {
    return agentTableFromRows(
      columns: const [],
      rawHeaders: const [],
      rawRows: const [],
      truncated: truncated,
    );
  }
  final rawHeaders = rows.first;
  final columns = normalizeAgentTableColumns(
    rawHeaders,
    maxColumns: maxColumns,
  );
  final rawRows = rows.skip(1).toList(growable: false);
  return agentTableFromRows(
    columns: columns,
    rawHeaders: rawHeaders,
    rawRows: rawRows,
    truncated: truncated,
  );
}

AgentTableData agentTableFromRows({
  required List<String> columns,
  required List<String> rawHeaders,
  required List<List<String>> rawRows,
  required bool truncated,
}) {
  final mapped = rawRows
      .map((row) {
        return {
          for (var i = 0; i < columns.length; i++)
            columns[i]: i < row.length ? row[i] : '',
        };
      })
      .toList(growable: false);
  return AgentTableData(
    columns: List<String>.unmodifiable(columns),
    rawHeaders: List<String>.unmodifiable(rawHeaders),
    rawRows: List<List<String>>.unmodifiable(
      rawRows
          .map((row) => List<String>.unmodifiable(row))
          .toList(growable: false),
    ),
    rows: List<Map<String, String>>.unmodifiable(mapped),
    truncated: truncated,
  );
}

List<String> normalizeAgentTableColumns(
  List<String> header, {
  int maxColumns = agentTableDefaultMaxColumns,
}) {
  final seen = <String>{};
  final columns = <String>[];
  for (var i = 0; i < header.length && i < maxColumns; i++) {
    var name = header[i].trim();
    if (name.isEmpty) name = 'column_${i + 1}';
    if (name.length > 80) name = name.substring(0, 80);
    columns.add(_allocateColumnName(name, seen));
  }
  return columns;
}

List<String> agentTableHeaderWithRowWidth(
  List<String> rawHeaders,
  List<List<String>> rows, {
  int maxColumns = agentTableDefaultMaxColumns,
}) {
  var width = rawHeaders.length;
  for (final row in rows) {
    if (row.length > width) width = row.length;
  }
  if (width > maxColumns) width = maxColumns;
  return [
    for (var i = 0; i < width; i++) i < rawHeaders.length ? rawHeaders[i] : '',
  ];
}

Map<String, dynamic> agentNumericSummary(
  List<String> columns,
  List<List<String>> rows,
) {
  final summary = <String, dynamic>{};
  for (var col = 0; col < columns.length; col++) {
    final values = <double>[];
    for (final row in rows) {
      if (col >= row.length) continue;
      final parsed = parseAgentTableNumber(row[col]);
      if (parsed != null) values.add(parsed);
    }
    if (values.isEmpty) continue;
    values.sort();
    final sum = values.fold<double>(0, (total, value) => total + value);
    final mid = values.length ~/ 2;
    final median = values.length.isOdd
        ? values[mid]
        : (values[mid - 1] + values[mid]) / 2;
    summary[columns[col]] = {
      'count': values.length,
      'min': values.first,
      'max': values.last,
      'mean': sum / values.length,
      'median': median,
    };
  }
  return summary;
}

AgentTableFilterParseResult parseAgentTableFilters(
  Object? raw,
  List<String> columns,
) {
  if (raw == null) return const AgentTableFilterParseResult([]);
  if (raw is! List) {
    return const AgentTableFilterParseResult(
      [],
      error: 'filters must be a list.',
    );
  }
  if (raw.length > 20) {
    return const AgentTableFilterParseResult([], error: 'Too many filters.');
  }
  const allowedOps = {
    'eq',
    'neq',
    'contains',
    'gt',
    'gte',
    'lt',
    'lte',
    'is_empty',
    'not_empty',
  };
  final filters = <AgentTableFilter>[];
  for (final item in raw) {
    if (item is! Map) {
      return const AgentTableFilterParseResult([], error: 'Invalid filter.');
    }
    final column = item['column']?.toString().trim();
    final op = item['op']?.toString().trim();
    if (column == null || column.isEmpty || !columns.contains(column)) {
      return const AgentTableFilterParseResult(
        [],
        error: 'Unknown filter column.',
      );
    }
    if (op == null || !allowedOps.contains(op)) {
      return const AgentTableFilterParseResult(
        [],
        error: 'Unsupported filter operator.',
      );
    }
    final value = item['value']?.toString();
    if ((op != 'is_empty' && op != 'not_empty') &&
        (value == null || value.length > 1000)) {
      return const AgentTableFilterParseResult(
        [],
        error: 'Invalid filter value.',
      );
    }
    filters.add(AgentTableFilter(column: column, op: op, value: value));
  }
  return AgentTableFilterParseResult(filters);
}

AgentTableSortParseResult parseAgentTableSort(
  Object? raw,
  List<String> columns,
) {
  if (raw == null) return const AgentTableSortParseResult();
  if (raw is! Map) {
    return const AgentTableSortParseResult(error: 'sort must be an object.');
  }
  final column = raw['column']?.toString().trim();
  if (column == null || column.isEmpty) {
    return const AgentTableSortParseResult();
  }
  if (!columns.contains(column)) {
    return const AgentTableSortParseResult(error: 'Unknown sort column.');
  }
  final direction = raw['direction']?.toString().toLowerCase().trim() ?? 'asc';
  if (direction != 'asc' && direction != 'desc') {
    return const AgentTableSortParseResult(error: 'Invalid sort direction.');
  }
  return AgentTableSortParseResult(
    sort: AgentTableSort(column: column, descending: direction == 'desc'),
  );
}

AgentTableAggregationParseResult parseAgentTableAggregations(
  Object? raw,
  List<String> columns, {
  String? groupBy,
}) {
  raw ??= const [
    {'op': 'count', 'as': 'count'},
  ];
  if (raw is! List) {
    return const AgentTableAggregationParseResult(
      [],
      error: 'aggregations must be a list.',
    );
  }
  if (raw.length > 10) {
    return const AgentTableAggregationParseResult(
      [],
      error: 'Too many aggregations.',
    );
  }
  const allowedOps = {'count', 'sum', 'avg', 'min', 'max'};
  final aggregations = <AgentTableAggregation>[];
  for (final item in raw) {
    if (item is! Map) {
      return const AgentTableAggregationParseResult(
        [],
        error: 'Invalid aggregation.',
      );
    }
    final op = item['op']?.toString().trim();
    if (op == null || !allowedOps.contains(op)) {
      return const AgentTableAggregationParseResult(
        [],
        error: 'Unsupported aggregation operation.',
      );
    }
    final column = item['column']?.toString().trim();
    if (op != 'count' &&
        (column == null || column.isEmpty || !columns.contains(column))) {
      return const AgentTableAggregationParseResult(
        [],
        error: 'Unknown aggregation column.',
      );
    }
    final asName = item['as']?.toString().trim();
    aggregations.add(
      AgentTableAggregation(
        op: op,
        column: column,
        asName: asName == null || asName.isEmpty || asName.length > 80
            ? null
            : asName,
      ),
    );
  }
  if (!_validAggregationNames(aggregations, groupBy)) {
    return const AgentTableAggregationParseResult(
      [],
      error: 'Aggregation output names must be unique and not reserved.',
    );
  }
  return AgentTableAggregationParseResult(aggregations);
}

bool _validAggregationNames(
  List<AgentTableAggregation> aggregations,
  String? groupBy,
) {
  final names = {'group', 'row_count', ?groupBy};
  final effective = aggregations.isEmpty
      ? const [AgentTableAggregation(op: 'count', asName: 'count')]
      : aggregations;
  return effective.every(
    (aggregation) => names.add(agentTableAggregationName(aggregation)),
  );
}

AgentTableSelectColumnsParseResult parseAgentTableSelectColumns(
  Object? raw,
  List<String> columns,
) {
  if (raw == null) return const AgentTableSelectColumnsParseResult(null);
  if (raw is! List) {
    return const AgentTableSelectColumnsParseResult(
      null,
      error: 'select_columns must be a list.',
    );
  }
  if (raw.length > agentTableDefaultMaxColumns) {
    return const AgentTableSelectColumnsParseResult(
      null,
      error: 'Too many selected columns.',
    );
  }
  final selected = <String>[];
  final seen = <String>{};
  for (final item in raw) {
    final column = item?.toString().trim();
    if (column == null || column.isEmpty || !columns.contains(column)) {
      return const AgentTableSelectColumnsParseResult(
        null,
        error: 'Unknown selected column.',
      );
    }
    if (seen.add(column)) selected.add(column);
  }
  return AgentTableSelectColumnsParseResult(selected.isEmpty ? null : selected);
}

AgentTableQueryResult queryAgentTable(
  AgentTableData table,
  AgentTableQueryRequest request,
) {
  var rows = table.rows
      .where((row) => agentTableRowMatches(row, request.filters))
      .toList();
  final sort = request.sort;
  if (sort != null) {
    rows.sort(
      (a, b) =>
          compareAgentTableCells(a[sort.column] ?? '', b[sort.column] ?? ''),
    );
    if (sort.descending) rows = rows.reversed.toList(growable: false);
  }

  final groupBy = request.groupBy;
  if (groupBy != null && groupBy.isNotEmpty) {
    final groups = groupAgentTableRows(
      rows,
      groupBy,
      request.aggregations.isEmpty
          ? const [AgentTableAggregation(op: 'count', asName: 'count')]
          : request.aggregations,
      limit: request.limit,
    );
    return AgentTableQueryResult(
      rowCount: table.rows.length,
      matchedRowCount: rows.length,
      records: const [],
      groups: groups,
      returnedRecordCount: 0,
      returnedGroupCount: groups.length,
      truncated:
          table.truncated ||
          groups.length < agentTableGroupCount(rows, groupBy),
      groupBy: groupBy,
    );
  }

  final selected = request.selectColumns ?? table.columns;
  final records = rows
      .take(request.limit)
      .map((row) {
        return {for (final column in selected) column: row[column] ?? ''};
      })
      .toList(growable: false);
  return AgentTableQueryResult(
    rowCount: table.rows.length,
    matchedRowCount: rows.length,
    records: records,
    groups: const [],
    returnedRecordCount: records.length,
    returnedGroupCount: 0,
    truncated: table.truncated || rows.length > records.length,
  );
}

AgentTableTransformParseResult parseAgentTableTransformRequest(
  Map<String, dynamic> arguments,
  List<String> columns, {
  int previewLimit = 10,
}) {
  final rawOperations = arguments['operations'];
  final operations = <AgentTableTransformOperation>[];
  if (rawOperations != null) {
    if (rawOperations is! List) {
      return const AgentTableTransformParseResult(
        error: 'operations must be a list.',
      );
    }
    if (rawOperations.length > 20) {
      return const AgentTableTransformParseResult(
        error: 'Too many transform operations.',
      );
    }
    var currentColumns = List<String>.of(columns);
    for (final item in rawOperations) {
      if (item is! Map) {
        return const AgentTableTransformParseResult(
          error: 'Invalid transform operation.',
        );
      }
      final parsed = _parseTransformOperation(item, currentColumns);
      if (parsed.error != null) {
        return AgentTableTransformParseResult(error: parsed.error);
      }
      final operation = parsed.operation!;
      operations.add(operation);
      currentColumns = _estimatedColumnsAfterOperation(
        currentColumns,
        operation,
      );
    }
  } else {
    final parsed = _parseConvenienceTransformOperations(arguments, columns);
    if (parsed.error != null) {
      return AgentTableTransformParseResult(error: parsed.error);
    }
    operations.addAll(parsed.operations);
  }

  return AgentTableTransformParseResult(
    request: AgentTableTransformRequest(
      operations: operations,
      previewLimit: previewLimit,
    ),
  );
}

AgentTableTransformResult transformAgentTable(
  AgentTableData table,
  AgentTableTransformRequest request,
) {
  var current = table;
  final summaries = <Map<String, dynamic>>[];
  for (final operation in request.operations) {
    final beforeRows = current.rowCount;
    final beforeColumns = current.columnCount;
    switch (operation.kind) {
      case AgentTableTransformKind.filter:
        final rows = current.rows
            .where((row) => agentTableRowMatches(row, operation.filters))
            .toList(growable: false);
        current = _tableFromMappedRows(
          current.columns,
          rows,
          current.truncated,
        );
        summaries.add({
          'operation': 'filter',
          'input_row_count': beforeRows,
          'output_row_count': current.rowCount,
          'removed_row_count': beforeRows - current.rowCount,
        });
      case AgentTableTransformKind.sort:
        final sort = operation.sort!;
        final rows = List<Map<String, String>>.of(current.rows)
          ..sort(
            (a, b) => compareAgentTableCells(
              a[sort.column] ?? '',
              b[sort.column] ?? '',
            ),
          );
        final ordered = sort.descending
            ? rows.reversed.toList(growable: false)
            : rows;
        current = _tableFromMappedRows(
          current.columns,
          ordered,
          current.truncated,
        );
        summaries.add({
          'operation': 'sort',
          'column_count': beforeColumns,
          'row_count': current.rowCount,
          'descending': sort.descending,
        });
      case AgentTableTransformKind.selectColumns:
        final selected = operation.columns ?? current.columns;
        current = _selectTableColumns(current, selected);
        summaries.add({
          'operation': 'select_columns',
          'input_column_count': beforeColumns,
          'output_column_count': current.columnCount,
        });
      case AgentTableTransformKind.groupBy:
        current = _groupedTable(
          current.rows,
          operation.groupBy!,
          operation.aggregations.isEmpty
              ? const [AgentTableAggregation(op: 'count', asName: 'count')]
              : operation.aggregations,
          current.truncated,
        );
        summaries.add({
          'operation': 'group_by',
          'input_row_count': beforeRows,
          'output_row_count': current.rowCount,
          'output_column_count': current.columnCount,
        });
      case AgentTableTransformKind.dedupe:
        final result = _dedupeRows(
          current.rows,
          operation.columns ?? current.columns,
        );
        current = _tableFromMappedRows(
          current.columns,
          result.rows,
          current.truncated,
        );
        summaries.add({
          'operation': 'dedupe',
          'input_row_count': beforeRows,
          'output_row_count': current.rowCount,
          'deduped_row_count': result.removedCount,
        });
      case AgentTableTransformKind.trimWhitespace:
        final result = _trimWhitespace(current);
        current = result.table;
        summaries.add({
          'operation': 'trim_whitespace',
          'row_count': current.rowCount,
          'trimmed_cell_count': result.trimmedCellCount,
        });
      case AgentTableTransformKind.normalizeHeaders:
        final result = _normalizeHeaderNames(current);
        current = result.table;
        summaries.add({
          'operation': 'normalize_headers',
          'input_column_count': beforeColumns,
          'output_column_count': current.columnCount,
          'renamed_column_count': result.renamedColumnCount,
        });
      case AgentTableTransformKind.fillMissing:
        final result = _fillMissing(
          current,
          operation.columns ?? current.columns,
          operation.fillValue ?? '',
        );
        current = result.table;
        summaries.add({
          'operation': 'fill_missing',
          'row_count': current.rowCount,
          'filled_cell_count': result.filledCellCount,
        });
      case AgentTableTransformKind.dropMissing:
        final result = _dropMissing(
          current,
          operation.columns ?? current.columns,
        );
        current = result.table;
        summaries.add({
          'operation': 'drop_missing',
          'input_row_count': beforeRows,
          'output_row_count': current.rowCount,
          'dropped_row_count': result.droppedRowCount,
        });
    }
  }

  return AgentTableTransformResult(
    table: current,
    preview: current.preview(request.previewLimit),
    summary: {
      'plan_only': false,
      'source_row_count': table.rowCount,
      'source_column_count': table.columnCount,
      'output_row_count': current.rowCount,
      'output_column_count': current.columnCount,
      'operation_count': request.operations.length,
      'operations': summaries,
      'truncated': table.truncated || current.truncated,
    },
  );
}

List<Map<String, dynamic>> groupAgentTableRows(
  List<Map<String, String>> rows,
  String groupBy,
  List<AgentTableAggregation> aggregations, {
  required int limit,
}) {
  if (!_validAggregationNames(aggregations, groupBy)) {
    throw ArgumentError(
      'Aggregation output names must be unique and not reserved.',
    );
  }
  final groups = <String, List<Map<String, String>>>{};
  for (final row in rows) {
    final key = row[groupBy] ?? '';
    groups.putIfAbsent(key, () => <Map<String, String>>[]).add(row);
  }
  final keys = groups.keys.toList()..sort();
  return keys
      .take(limit)
      .map((key) {
        final groupRows = groups[key]!;
        return {
          'group': key,
          'row_count': groupRows.length,
          for (final aggregation in aggregations)
            agentTableAggregationName(aggregation): aggregateAgentTableRows(
              groupRows,
              aggregation,
            ),
        };
      })
      .toList(growable: false);
}

int agentTableGroupCount(List<Map<String, String>> rows, String groupBy) {
  return rows.map((row) => row[groupBy] ?? '').toSet().length;
}

String agentTableAggregationName(AgentTableAggregation aggregation) {
  if (aggregation.asName != null) return aggregation.asName!;
  if (aggregation.op == 'count') return 'count';
  return '${aggregation.op}_${aggregation.column}';
}

Object aggregateAgentTableRows(
  List<Map<String, String>> rows,
  AgentTableAggregation aggregation,
) {
  if (aggregation.op == 'count') return rows.length;
  final values =
      rows
          .map((row) => parseAgentTableNumber(row[aggregation.column] ?? ''))
          .nonNulls
          .toList()
        ..sort();
  if (values.isEmpty) return 0;
  return switch (aggregation.op) {
    'sum' => values.fold<double>(0, (total, value) => total + value),
    'avg' =>
      values.fold<double>(0, (total, value) => total + value) / values.length,
    'min' => values.first,
    'max' => values.last,
    _ => rows.length,
  };
}

String agentTableRowsToCsv(List<List<String>> rows) {
  return rows.map(_csvRow).join('\n');
}

bool agentTableRowMatches(
  Map<String, String> row,
  List<AgentTableFilter> filters,
) {
  for (final filter in filters) {
    final value = row[filter.column] ?? '';
    final expected = filter.value ?? '';
    final matches = switch (filter.op) {
      'eq' => value == expected,
      'neq' => value != expected,
      'contains' => value.toLowerCase().contains(expected.toLowerCase()),
      'gt' => _numericCompare(value, expected, (a, b) => a > b),
      'gte' => _numericCompare(value, expected, (a, b) => a >= b),
      'lt' => _numericCompare(value, expected, (a, b) => a < b),
      'lte' => _numericCompare(value, expected, (a, b) => a <= b),
      'is_empty' => value.trim().isEmpty,
      'not_empty' => value.trim().isNotEmpty,
      _ => false,
    };
    if (!matches) return false;
  }
  return true;
}

int compareAgentTableCells(String a, String b) {
  final leftEmpty = a.trim().isEmpty;
  final rightEmpty = b.trim().isEmpty;
  if (leftEmpty || rightEmpty) {
    return leftEmpty == rightEmpty ? 0 : (leftEmpty ? -1 : 1);
  }
  final left = parseAgentTableNumber(a);
  final right = parseAgentTableNumber(b);
  if (left != null && right != null) return left.compareTo(right);
  // Numeric and text categories keep every mixed comparison transitive.
  if (left != null) return -1;
  if (right != null) return 1;
  return a.toLowerCase().compareTo(b.toLowerCase());
}

double? parseAgentTableNumber(String value) {
  final normalized = value.replaceAll(',', '').trim();
  if (normalized.isEmpty) return null;
  final parsed = double.tryParse(normalized);
  if (parsed == null || !parsed.isFinite) return null;
  return parsed;
}

String _allocateColumnName(String name, Set<String> emitted) {
  var candidate = name;
  var suffix = 2;
  while (!emitted.add(candidate)) {
    candidate = '${name}_${suffix++}';
  }
  return candidate;
}

bool _numericCompare(
  String value,
  String expected,
  bool Function(double a, double b) compare,
) {
  final left = parseAgentTableNumber(value);
  final right = parseAgentTableNumber(expected);
  if (left == null || right == null) return false;
  return compare(left, right);
}

String _csvRow(List<String> row) {
  return row.map(_csvCell).join(',');
}

String _csvCell(String value) {
  final needsQuote =
      value.contains(',') ||
      value.contains('"') ||
      value.contains('\n') ||
      value.contains('\r');
  if (!needsQuote) return value;
  return '"${value.replaceAll('"', '""')}"';
}

_TransformOperationParseResult _parseTransformOperation(
  Map<dynamic, dynamic> raw,
  List<String> columns,
) {
  final op = raw['op']?.toString().trim();
  switch (op) {
    case 'filter':
      final filters = parseAgentTableFilters(raw['filters'], columns);
      if (filters.error != null) {
        return _TransformOperationParseResult(error: filters.error);
      }
      if (filters.filters.isEmpty) {
        return const _TransformOperationParseResult(
          error: 'filter operation requires filters.',
        );
      }
      return _TransformOperationParseResult(
        operation: AgentTableTransformOperation(
          kind: AgentTableTransformKind.filter,
          filters: filters.filters,
        ),
      );
    case 'sort':
      final sort = parseAgentTableSort(raw['sort'] ?? raw, columns);
      if (sort.error != null) {
        return _TransformOperationParseResult(error: sort.error);
      }
      if (sort.sort == null) {
        return const _TransformOperationParseResult(
          error: 'sort operation requires a column.',
        );
      }
      return _TransformOperationParseResult(
        operation: AgentTableTransformOperation(
          kind: AgentTableTransformKind.sort,
          sort: sort.sort,
        ),
      );
    case 'select_columns':
      final selected = parseAgentTableSelectColumns(
        raw['columns'] ?? raw['select_columns'],
        columns,
      );
      if (selected.error != null) {
        return _TransformOperationParseResult(error: selected.error);
      }
      if (selected.columns == null || selected.columns!.isEmpty) {
        return const _TransformOperationParseResult(
          error: 'select_columns operation requires columns.',
        );
      }
      return _TransformOperationParseResult(
        operation: AgentTableTransformOperation(
          kind: AgentTableTransformKind.selectColumns,
          columns: selected.columns,
        ),
      );
    case 'group_by':
      final groupBy = raw['column']?.toString().trim();
      if (groupBy == null || groupBy.isEmpty || !columns.contains(groupBy)) {
        return const _TransformOperationParseResult(
          error: 'Unknown group_by column.',
        );
      }
      final aggregations = parseAgentTableAggregations(
        raw['aggregations'],
        columns,
        groupBy: groupBy,
      );
      if (aggregations.error != null) {
        return _TransformOperationParseResult(error: aggregations.error);
      }
      return _TransformOperationParseResult(
        operation: AgentTableTransformOperation(
          kind: AgentTableTransformKind.groupBy,
          groupBy: groupBy,
          aggregations: aggregations.aggregations,
        ),
      );
    case 'dedupe':
      final selected = raw.containsKey('columns')
          ? parseAgentTableSelectColumns(raw['columns'], columns)
          : const AgentTableSelectColumnsParseResult(null);
      if (selected.error != null) {
        return _TransformOperationParseResult(error: selected.error);
      }
      return _TransformOperationParseResult(
        operation: AgentTableTransformOperation(
          kind: AgentTableTransformKind.dedupe,
          columns: selected.columns,
        ),
      );
    case 'trim_whitespace':
      return const _TransformOperationParseResult(
        operation: AgentTableTransformOperation(
          kind: AgentTableTransformKind.trimWhitespace,
        ),
      );
    case 'normalize_headers':
      return const _TransformOperationParseResult(
        operation: AgentTableTransformOperation(
          kind: AgentTableTransformKind.normalizeHeaders,
        ),
      );
    case 'fill_missing':
      final value = raw['value']?.toString();
      if (value == null || value.length > 1000) {
        return const _TransformOperationParseResult(
          error: 'fill_missing operation requires a bounded value.',
        );
      }
      final selected = raw.containsKey('columns')
          ? parseAgentTableSelectColumns(raw['columns'], columns)
          : raw.containsKey('column')
          ? parseAgentTableSelectColumns([raw['column']], columns)
          : const AgentTableSelectColumnsParseResult(null);
      if (selected.error != null) {
        return _TransformOperationParseResult(error: selected.error);
      }
      return _TransformOperationParseResult(
        operation: AgentTableTransformOperation(
          kind: AgentTableTransformKind.fillMissing,
          columns: selected.columns,
          fillValue: value,
        ),
      );
    case 'drop_missing':
      final selected = raw.containsKey('columns')
          ? parseAgentTableSelectColumns(raw['columns'], columns)
          : raw.containsKey('column')
          ? parseAgentTableSelectColumns([raw['column']], columns)
          : const AgentTableSelectColumnsParseResult(null);
      if (selected.error != null) {
        return _TransformOperationParseResult(error: selected.error);
      }
      return _TransformOperationParseResult(
        operation: AgentTableTransformOperation(
          kind: AgentTableTransformKind.dropMissing,
          columns: selected.columns,
        ),
      );
    default:
      return const _TransformOperationParseResult(
        error: 'Unsupported transform operation.',
      );
  }
}

_ConvenienceTransformParseResult _parseConvenienceTransformOperations(
  Map<String, dynamic> arguments,
  List<String> columns,
) {
  var currentColumns = List<String>.of(columns);
  final operations = <AgentTableTransformOperation>[];

  _ConvenienceTransformParseResult? add(
    AgentTableTransformOperation operation,
  ) {
    operations.add(operation);
    currentColumns = _estimatedColumnsAfterOperation(currentColumns, operation);
    return null;
  }

  if (arguments['trim_whitespace'] == true) {
    add(
      const AgentTableTransformOperation(
        kind: AgentTableTransformKind.trimWhitespace,
      ),
    );
  }
  if (arguments['normalize_headers'] == true) {
    add(
      const AgentTableTransformOperation(
        kind: AgentTableTransformKind.normalizeHeaders,
      ),
    );
    currentColumns = _normalizedHeaderList(currentColumns);
  }
  if (arguments.containsKey('fill_missing')) {
    final raw = arguments['fill_missing'];
    final map = raw is Map ? raw : {'value': raw};
    final parsed = _parseTransformOperation({
      'op': 'fill_missing',
      ...map,
    }, currentColumns);
    if (parsed.error != null) {
      return _ConvenienceTransformParseResult(error: parsed.error);
    }
    add(parsed.operation!);
  }
  if (arguments.containsKey('drop_missing')) {
    final raw = arguments['drop_missing'];
    final map = raw is Map ? raw : const <String, dynamic>{};
    final parsed = _parseTransformOperation({
      'op': 'drop_missing',
      ...map,
    }, currentColumns);
    if (parsed.error != null) {
      return _ConvenienceTransformParseResult(error: parsed.error);
    }
    add(parsed.operation!);
  }
  if (arguments.containsKey('filters')) {
    final filters = parseAgentTableFilters(
      arguments['filters'],
      currentColumns,
    );
    if (filters.error != null) {
      return _ConvenienceTransformParseResult(error: filters.error);
    }
    if (filters.filters.isNotEmpty) {
      add(
        AgentTableTransformOperation(
          kind: AgentTableTransformKind.filter,
          filters: filters.filters,
        ),
      );
    }
  }
  if (arguments.containsKey('sort')) {
    final sort = parseAgentTableSort(arguments['sort'], currentColumns);
    if (sort.error != null) {
      return _ConvenienceTransformParseResult(error: sort.error);
    }
    if (sort.sort != null) {
      add(
        AgentTableTransformOperation(
          kind: AgentTableTransformKind.sort,
          sort: sort.sort,
        ),
      );
    }
  }
  if (arguments.containsKey('select_columns')) {
    final selected = parseAgentTableSelectColumns(
      arguments['select_columns'],
      currentColumns,
    );
    if (selected.error != null) {
      return _ConvenienceTransformParseResult(error: selected.error);
    }
    if (selected.columns != null) {
      add(
        AgentTableTransformOperation(
          kind: AgentTableTransformKind.selectColumns,
          columns: selected.columns,
        ),
      );
    }
  }
  if (arguments.containsKey('dedupe')) {
    final raw = arguments['dedupe'];
    if (raw != false) {
      final map = raw is Map ? raw : const <String, dynamic>{};
      final parsed = _parseTransformOperation({
        'op': 'dedupe',
        ...map,
      }, currentColumns);
      if (parsed.error != null) {
        return _ConvenienceTransformParseResult(error: parsed.error);
      }
      add(parsed.operation!);
    }
  }
  final groupBy = arguments['group_by']?.toString().trim();
  if (groupBy != null && groupBy.isNotEmpty) {
    if (!currentColumns.contains(groupBy)) {
      return const _ConvenienceTransformParseResult(
        error: 'Unknown group_by column.',
      );
    }
    final aggregations = parseAgentTableAggregations(
      arguments['aggregations'],
      currentColumns,
      groupBy: groupBy,
    );
    if (aggregations.error != null) {
      return _ConvenienceTransformParseResult(error: aggregations.error);
    }
    add(
      AgentTableTransformOperation(
        kind: AgentTableTransformKind.groupBy,
        groupBy: groupBy,
        aggregations: aggregations.aggregations,
      ),
    );
  }

  return _ConvenienceTransformParseResult(operations: operations);
}

List<String> _estimatedColumnsAfterOperation(
  List<String> columns,
  AgentTableTransformOperation operation,
) {
  return switch (operation.kind) {
    AgentTableTransformKind.selectColumns => operation.columns ?? columns,
    AgentTableTransformKind.normalizeHeaders => _normalizedHeaderList(columns),
    AgentTableTransformKind.groupBy => [
      operation.groupBy!,
      for (final aggregation
          in operation.aggregations.isEmpty
              ? const [AgentTableAggregation(op: 'count', asName: 'count')]
              : operation.aggregations)
        agentTableAggregationName(aggregation),
    ],
    _ => columns,
  };
}

AgentTableData _tableFromMappedRows(
  List<String> columns,
  List<Map<String, String>> rows,
  bool truncated,
) {
  return agentTableFromRows(
    columns: columns,
    rawHeaders: columns,
    rawRows: [
      for (final row in rows) [for (final column in columns) row[column] ?? ''],
    ],
    truncated: truncated,
  );
}

AgentTableData _selectTableColumns(AgentTableData table, List<String> columns) {
  return agentTableFromRows(
    columns: columns,
    rawHeaders: columns,
    rawRows: [
      for (final row in table.rows)
        [for (final column in columns) row[column] ?? ''],
    ],
    truncated: table.truncated,
  );
}

AgentTableData _groupedTable(
  List<Map<String, String>> rows,
  String groupBy,
  List<AgentTableAggregation> aggregations,
  bool truncated,
) {
  final outputColumns = [
    groupBy,
    for (final aggregation in aggregations)
      agentTableAggregationName(aggregation),
  ];
  final groups = groupAgentTableRows(
    rows,
    groupBy,
    aggregations,
    limit: agentTableDefaultMaxRows,
  );
  return agentTableFromRows(
    columns: outputColumns,
    rawHeaders: outputColumns,
    rawRows: [
      for (final group in groups)
        [
          group['group']?.toString() ?? '',
          for (final column in outputColumns.skip(1))
            group[column]?.toString() ?? '',
        ],
    ],
    truncated: truncated || groups.length < agentTableGroupCount(rows, groupBy),
  );
}

_DedupeResult _dedupeRows(
  List<Map<String, String>> rows,
  List<String> columns,
) {
  final seen = <String>{};
  final output = <Map<String, String>>[];
  var removed = 0;
  for (final row in rows) {
    final key = jsonEncode([for (final column in columns) row[column] ?? '']);
    if (seen.add(key)) {
      output.add(row);
    } else {
      removed += 1;
    }
  }
  return _DedupeResult(output, removed);
}

_TrimResult _trimWhitespace(AgentTableData table) {
  var trimmed = 0;
  final rows = <List<String>>[];
  for (final row in table.rows) {
    final output = <String>[];
    for (final column in table.columns) {
      final value = row[column] ?? '';
      final next = value.trim();
      if (next != value) trimmed += 1;
      output.add(next);
    }
    rows.add(output);
  }
  return _TrimResult(
    agentTableFromRows(
      columns: table.columns,
      rawHeaders: table.columns,
      rawRows: rows,
      truncated: table.truncated,
    ),
    trimmed,
  );
}

_NormalizeHeaderResult _normalizeHeaderNames(AgentTableData table) {
  final normalized = _normalizedHeaderList(table.columns);
  var renamed = 0;
  for (var i = 0; i < table.columns.length; i++) {
    if (table.columns[i] != normalized[i]) renamed += 1;
  }
  return _NormalizeHeaderResult(
    agentTableFromRows(
      columns: normalized,
      rawHeaders: normalized,
      rawRows: [
        for (final row in table.rows)
          [for (final column in table.columns) row[column] ?? ''],
      ],
      truncated: table.truncated,
    ),
    renamed,
  );
}

List<String> _normalizedHeaderList(List<String> columns) {
  final seen = <String>{};
  final output = <String>[];
  for (var i = 0; i < columns.length; i++) {
    var name = columns[i]
        .trim()
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9]+'), '_')
        .replaceAll(RegExp(r'_+'), '_')
        .replaceAll(RegExp(r'^_|_$'), '');
    if (name.isEmpty) name = 'column_${i + 1}';
    if (name.length > 80) name = name.substring(0, 80);
    output.add(_allocateColumnName(name, seen));
  }
  return output;
}

_FillMissingResult _fillMissing(
  AgentTableData table,
  List<String> columns,
  String fillValue,
) {
  var filled = 0;
  final selected = columns.toSet();
  final rows = <List<String>>[];
  for (final row in table.rows) {
    rows.add([
      for (final column in table.columns)
        () {
          final value = row[column] ?? '';
          if (selected.contains(column) && value.trim().isEmpty) {
            filled += 1;
            return fillValue;
          }
          return value;
        }(),
    ]);
  }
  return _FillMissingResult(
    agentTableFromRows(
      columns: table.columns,
      rawHeaders: table.columns,
      rawRows: rows,
      truncated: table.truncated,
    ),
    filled,
  );
}

_DropMissingResult _dropMissing(AgentTableData table, List<String> columns) {
  final selected = columns.toSet();
  final rows = <Map<String, String>>[];
  var dropped = 0;
  for (final row in table.rows) {
    final hasMissing = table.columns
        .where(selected.contains)
        .any((column) => (row[column] ?? '').trim().isEmpty);
    if (hasMissing) {
      dropped += 1;
    } else {
      rows.add(row);
    }
  }
  return _DropMissingResult(
    _tableFromMappedRows(table.columns, rows, table.truncated),
    dropped,
  );
}

class _TransformOperationParseResult {
  const _TransformOperationParseResult({this.operation, this.error});

  final AgentTableTransformOperation? operation;
  final String? error;
}

class _ConvenienceTransformParseResult {
  const _ConvenienceTransformParseResult({
    this.operations = const [],
    this.error,
  });

  final List<AgentTableTransformOperation> operations;
  final String? error;
}

class _DedupeResult {
  const _DedupeResult(this.rows, this.removedCount);

  final List<Map<String, String>> rows;
  final int removedCount;
}

class _TrimResult {
  const _TrimResult(this.table, this.trimmedCellCount);

  final AgentTableData table;
  final int trimmedCellCount;
}

class _NormalizeHeaderResult {
  const _NormalizeHeaderResult(this.table, this.renamedColumnCount);

  final AgentTableData table;
  final int renamedColumnCount;
}

class _FillMissingResult {
  const _FillMissingResult(this.table, this.filledCellCount);

  final AgentTableData table;
  final int filledCellCount;
}

class _DropMissingResult {
  const _DropMissingResult(this.table, this.droppedRowCount);

  final AgentTableData table;
  final int droppedRowCount;
}
