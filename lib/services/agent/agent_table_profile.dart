// SPDX-License-Identifier: MIT
import 'dart:convert';

Map<String, dynamic> buildAgentTableProfile({
  required List<String> columns,
  required List<List<String>> rawRows,
  required List<String> rawHeaders,
  required bool truncated,
  int maxPreviewRows = 10,
  String? sheetName,
}) {
  final missingCounts = _missingCounts(columns, rawRows);
  final inferredTypes = _inferredTypes(columns, rawRows, missingCounts);
  final numericSummary = _numericSummary(columns, rawRows);
  final duplicateRows = _duplicateRows(columns, rawRows);
  final dateCandidates = _dateCandidates(columns, rawRows);
  final headerIssues = _headerIssues(columns: columns, rawHeaders: rawHeaders);
  final cleaningPlan = _cleaningPlan(
    sheetName: sheetName,
    missingCounts: missingCounts,
    inferredTypes: inferredTypes,
    numericSummary: numericSummary,
    duplicateRows: duplicateRows,
    dateCandidates: dateCandidates,
    headerIssues: headerIssues,
  );

  return {
    'plan_only': true,
    'cleaning_plan': cleaningPlan,
    'row_count': rawRows.length,
    'column_count': columns.length,
    'columns': columns,
    'missing_counts': missingCounts,
    'inferred_types': inferredTypes,
    'duplicate_rows': duplicateRows,
    'numeric_summary': numericSummary,
    'date_candidates': dateCandidates,
    'header_issues': headerIssues,
    'preview': _previewRows(columns, rawRows, maxPreviewRows),
    'truncated': truncated,
  };
}

Map<String, int> _missingCounts(List<String> columns, List<List<String>> rows) {
  final counts = {for (final column in columns) column: 0};
  for (final row in rows) {
    for (var i = 0; i < columns.length; i++) {
      final value = i < row.length ? row[i].trim() : '';
      if (value.isEmpty) counts[columns[i]] = counts[columns[i]]! + 1;
    }
  }
  return counts;
}

Map<String, dynamic> _inferredTypes(
  List<String> columns,
  List<List<String>> rows,
  Map<String, int> missingCounts,
) {
  final inferred = <String, dynamic>{};
  for (var columnIndex = 0; columnIndex < columns.length; columnIndex++) {
    var nonEmptyCount = 0;
    var numberCount = 0;
    var booleanCount = 0;
    var dateCount = 0;
    var textCount = 0;

    for (final row in rows) {
      final value = columnIndex < row.length ? row[columnIndex].trim() : '';
      if (value.isEmpty) continue;
      nonEmptyCount += 1;
      final isNumber = _parseNumber(value) != null;
      final isBoolean = _parseBoolean(value);
      final dateFormat = _dateFormat(value);
      if (isNumber) numberCount += 1;
      if (isBoolean) booleanCount += 1;
      if (dateFormat != null) dateCount += 1;
      if (!isNumber && !isBoolean && dateFormat == null) {
        textCount += 1;
      }
    }

    final typeCounts = <String, int>{
      'number': numberCount,
      'date': dateCount,
      'boolean': booleanCount,
      'text': textCount,
    };
    final type = _dominantType(
      nonEmptyCount: nonEmptyCount,
      typeCounts: typeCounts,
    );
    final dominantCount = type == 'empty'
        ? rows.length
        : typeCounts.values.fold<int>(
            0,
            (current, value) => value > current ? value : current,
          );
    inferred[columns[columnIndex]] = {
      'type': type,
      'confidence': nonEmptyCount == 0 ? 1.0 : dominantCount / nonEmptyCount,
      'non_empty_count': nonEmptyCount,
      'missing_count': missingCounts[columns[columnIndex]] ?? 0,
      'number_count': numberCount,
      'date_count': dateCount,
      'boolean_count': booleanCount,
      'text_count': textCount,
    };
  }
  return inferred;
}

String _dominantType({
  required int nonEmptyCount,
  required Map<String, int> typeCounts,
}) {
  if (nonEmptyCount == 0) return 'empty';
  final ordered = typeCounts.entries.toList()
    ..sort((left, right) => right.value.compareTo(left.value));
  final dominant = ordered.first;
  if (dominant.value == 0) return 'mixed';
  return dominant.value / nonEmptyCount >= 0.8 ? dominant.key : 'mixed';
}

Map<String, dynamic> _numericSummary(
  List<String> columns,
  List<List<String>> rows,
) {
  final summary = <String, dynamic>{};
  for (var col = 0; col < columns.length; col++) {
    final values = <double>[];
    var nonEmptyCount = 0;
    for (final row in rows) {
      final value = col < row.length ? row[col].trim() : '';
      if (value.isEmpty) continue;
      nonEmptyCount += 1;
      final parsed = _parseNumber(value);
      if (parsed != null) values.add(parsed);
    }
    if (values.isEmpty) continue;
    values.sort();
    final sum = values.fold<double>(0, (total, value) => total + value);
    final median = _median(values);
    final quartiles = _quartiles(values);
    final outlierCount = values
        .where(
          (value) =>
              value < quartiles.lowerFence || value > quartiles.upperFence,
        )
        .length;
    summary[columns[col]] = {
      'count': values.length,
      'non_numeric_count': nonEmptyCount - values.length,
      'min': values.first,
      'max': values.last,
      'mean': sum / values.length,
      'median': median,
      'q1': quartiles.q1,
      'q3': quartiles.q3,
      'iqr': quartiles.iqr,
      'lower_fence': quartiles.lowerFence,
      'upper_fence': quartiles.upperFence,
      'outlier_count': outlierCount,
    };
  }
  return summary;
}

Map<String, dynamic> _duplicateRows(
  List<String> columns,
  List<List<String>> rows,
) {
  final groups = <String, List<int>>{};
  for (var rowIndex = 0; rowIndex < rows.length; rowIndex++) {
    final row = rows[rowIndex];
    final key = jsonEncode([
      for (var columnIndex = 0; columnIndex < columns.length; columnIndex++)
        columnIndex < row.length ? row[columnIndex].trim() : '',
    ]);
    groups.putIfAbsent(key, () => <int>[]).add(rowIndex + 2);
  }
  final duplicateGroups =
      groups.values
          .where((rowNumbers) => rowNumbers.length > 1)
          .toList(growable: false)
        ..sort((left, right) => left.first.compareTo(right.first));
  final boundedGroups = duplicateGroups
      .take(20)
      .map((rowNumbers) {
        return {
          'row_count': rowNumbers.length,
          'row_numbers': rowNumbers.take(20).toList(growable: false),
          'row_numbers_truncated': rowNumbers.length > 20,
        };
      })
      .toList(growable: false);
  return {
    'duplicate_row_count': duplicateGroups.fold<int>(
      0,
      (total, rowNumbers) => total + rowNumbers.length - 1,
    ),
    'duplicate_group_count': duplicateGroups.length,
    'groups': boundedGroups,
    'groups_truncated': duplicateGroups.length > boundedGroups.length,
  };
}

Map<String, dynamic> _dateCandidates(
  List<String> columns,
  List<List<String>> rows,
) {
  final candidates = <String, dynamic>{};
  for (var columnIndex = 0; columnIndex < columns.length; columnIndex++) {
    var nonEmptyCount = 0;
    final formats = <String, int>{};
    for (final row in rows) {
      final value = columnIndex < row.length ? row[columnIndex].trim() : '';
      if (value.isEmpty) continue;
      nonEmptyCount += 1;
      final format = _dateFormat(value);
      if (format != null) {
        formats[format] = (formats[format] ?? 0) + 1;
      }
    }
    final parseableCount = formats.values.fold<int>(
      0,
      (total, count) => total + count,
    );
    if (parseableCount == 0) continue;
    candidates[columns[columnIndex]] = {
      'parseable_count': parseableCount,
      'non_empty_count': nonEmptyCount,
      'confidence': nonEmptyCount == 0 ? 0.0 : parseableCount / nonEmptyCount,
      'formats': formats.keys.toList(growable: false)..sort(),
    };
  }
  return candidates;
}

List<Map<String, dynamic>> _headerIssues({
  required List<String> columns,
  required List<String> rawHeaders,
}) {
  final issues = <Map<String, dynamic>>[];
  final canonicalGroups = <String, List<int>>{};
  for (var i = 0; i < columns.length; i++) {
    final raw = i < rawHeaders.length ? rawHeaders[i] : '';
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      issues.add({
        'type': 'empty_header',
        'column_index': i + 1,
        'column': columns[i],
      });
    } else {
      canonicalGroups.putIfAbsent(trimmed.toLowerCase(), () => <int>[]).add(i);
    }
    if (raw != trimmed && trimmed.isNotEmpty) {
      issues.add({
        'type': 'header_whitespace',
        'column_index': i + 1,
        'column': columns[i],
      });
    }
    if (trimmed.length > 80) {
      issues.add({
        'type': 'header_truncated',
        'column_index': i + 1,
        'column': columns[i],
      });
    }
  }
  for (final group in canonicalGroups.values) {
    if (group.length < 2) continue;
    issues.add({
      'type': 'duplicate_header',
      'column_indices': group.map((index) => index + 1).toList(),
      'columns': group.map((index) => columns[index]).toList(),
    });
  }
  return issues;
}

List<Map<String, String>> _previewRows(
  List<String> columns,
  List<List<String>> rows,
  int maxPreviewRows,
) {
  return rows
      .take(maxPreviewRows)
      .map((row) {
        return {
          for (var i = 0; i < columns.length; i++)
            columns[i]: i < row.length ? row[i] : '',
        };
      })
      .toList(growable: false);
}

List<Map<String, dynamic>> _cleaningPlan({
  required String? sheetName,
  required Map<String, int> missingCounts,
  required Map<String, dynamic> inferredTypes,
  required Map<String, dynamic> numericSummary,
  required Map<String, dynamic> duplicateRows,
  required Map<String, dynamic> dateCandidates,
  required List<Map<String, dynamic>> headerIssues,
}) {
  final plan = <Map<String, dynamic>>[];

  void add(
    String operation, {
    String? column,
    int? affectedCount,
    required String reason,
  }) {
    if (plan.length >= 50) return;
    plan.add({
      'plan_only': true,
      'operation': operation,
      'status': 'proposed',
      'sheet_name': ?sheetName,
      'column': ?column,
      'affected_count': ?affectedCount,
      'reason': reason,
    });
  }

  if (headerIssues.isNotEmpty) {
    add(
      'review_header_names',
      affectedCount: headerIssues.length,
      reason:
          'Header names include blanks, duplicates, casing variants, or whitespace.',
    );
  }
  for (final entry in missingCounts.entries) {
    if (entry.value <= 0) continue;
    add(
      'handle_missing_values',
      column: entry.key,
      affectedCount: entry.value,
      reason: 'Column has missing cells.',
    );
  }
  final duplicateRowCount = duplicateRows['duplicate_row_count'] is int
      ? duplicateRows['duplicate_row_count'] as int
      : 0;
  if (duplicateRowCount > 0) {
    add(
      'review_duplicate_rows',
      affectedCount: duplicateRowCount,
      reason: 'Duplicate row groups were detected by row number only.',
    );
  }
  for (final entry in inferredTypes.entries) {
    final detail = entry.value;
    if (detail is! Map) continue;
    final type = detail['type'];
    if (type == 'mixed') {
      add(
        'standardize_column_type',
        column: entry.key,
        affectedCount: detail['non_empty_count'] as int?,
        reason: 'Column contains mixed inferred value types.',
      );
    }
  }
  for (final entry in dateCandidates.entries) {
    final detail = entry.value;
    if (detail is! Map) continue;
    final parseableCount = detail['parseable_count'];
    if (parseableCount is! int || parseableCount <= 0) continue;
    add(
      'parse_dates',
      column: entry.key,
      affectedCount: parseableCount,
      reason: 'Column has values that can be parsed as dates.',
    );
  }
  for (final entry in numericSummary.entries) {
    final detail = entry.value;
    if (detail is! Map) continue;
    final outlierCount = detail['outlier_count'];
    if (outlierCount is! int || outlierCount <= 0) continue;
    add(
      'review_numeric_outliers',
      column: entry.key,
      affectedCount: outlierCount,
      reason: 'Column has numeric values outside the IQR fences.',
    );
  }
  return plan;
}

double? _parseNumber(String value) {
  final normalized = value.replaceAll(',', '').trim();
  if (normalized.isEmpty) return null;
  final parsed = double.tryParse(normalized);
  if (parsed == null || !parsed.isFinite) return null;
  return parsed;
}

bool _parseBoolean(String value) {
  final normalized = value.toLowerCase().trim();
  return normalized == 'true' ||
      normalized == 'false' ||
      normalized == 'yes' ||
      normalized == 'no';
}

String? _dateFormat(String value) {
  if (_parseNumber(value) != null) return null;
  final normalized = value.trim();
  if (normalized.isEmpty) return null;
  if (RegExp(r'^\d{4}-\d{2}-\d{2}(?:[T\s].*)?$').hasMatch(normalized) &&
      DateTime.tryParse(normalized) != null) {
    return 'iso8601';
  }
  final ymd = RegExp(
    r'^(\d{4})[/-](\d{1,2})[/-](\d{1,2})$',
  ).firstMatch(normalized);
  if (ymd != null &&
      _validDateParts(
        int.parse(ymd.group(1)!),
        int.parse(ymd.group(2)!),
        int.parse(ymd.group(3)!),
      )) {
    return 'yyyy-mm-dd';
  }
  final slash = RegExp(
    r'^(\d{1,2})/(\d{1,2})/(\d{2,4})$',
  ).firstMatch(normalized);
  if (slash == null) return null;
  final first = int.parse(slash.group(1)!);
  final second = int.parse(slash.group(2)!);
  final year = _normalizeYear(int.parse(slash.group(3)!));
  if (!_validDateParts(year, first, second) &&
      !_validDateParts(year, second, first)) {
    return null;
  }
  if (first > 12) return 'dd/mm/yyyy';
  if (second > 12) return 'mm/dd/yyyy';
  return 'ambiguous_slash_date';
}

bool _validDateParts(int year, int month, int day) {
  if (month < 1 || month > 12 || day < 1 || day > 31) return false;
  final date = DateTime(year, month, day);
  return date.year == year && date.month == month && date.day == day;
}

int _normalizeYear(int year) {
  if (year >= 100) return year;
  return year >= 70 ? 1900 + year : 2000 + year;
}

double _median(List<double> sorted) {
  if (sorted.isEmpty) return 0;
  final mid = sorted.length ~/ 2;
  return sorted.length.isOdd
      ? sorted[mid]
      : (sorted[mid - 1] + sorted[mid]) / 2;
}

_Quartiles _quartiles(List<double> sorted) {
  if (sorted.length < 4) {
    final q1 = sorted.first;
    final q3 = sorted.last;
    return _Quartiles(q1: q1, q3: q3);
  }
  final mid = sorted.length ~/ 2;
  final lower = sorted.sublist(0, mid);
  final upper = sorted.sublist(sorted.length.isOdd ? mid + 1 : mid);
  return _Quartiles(q1: _median(lower), q3: _median(upper));
}

class _Quartiles {
  const _Quartiles({required this.q1, required this.q3});

  final double q1;
  final double q3;

  double get iqr => q3 - q1;
  double get lowerFence => q1 - (1.5 * iqr);
  double get upperFence => q3 + (1.5 * iqr);
}
