// SPDX-License-Identifier: MIT
import '../../ui_block_base.dart';
import '../../ui_block_definition.dart';
import '../../ui_block_validation.dart' as v;
import '../../ui_plain_text.dart';
import 'table_limits.dart';

export 'table_limits.dart';

/// Logical table column alignment.
enum UiColumnAlign { start, end }

/// A rectangular, locally sortable table.
final class UiTableBlock extends UiBlock {
  UiTableBlock({
    super.title,
    required List<UiTableColumn> columns,
    required List<List<Object?>> rows,
  }) : columns = List.unmodifiable(columns),
       rows = List<List<Object?>>.unmodifiable(
         rows.map((row) => List<Object?>.unmodifiable(row)),
       );
  final List<UiTableColumn> columns;
  final List<List<Object?>> rows;
}

/// A table heading and its logical alignment.
final class UiTableColumn {
  const UiTableColumn({required this.label, this.align = UiColumnAlign.start});
  final String label;
  final UiColumnAlign align;
}

/// Validates the table payload and its type-specific limits.
UiTableBlock parseUiTable(Map<String, dynamic> map) {
  final title = v.optionalText(map, 'title');
  final columns = v
      .objects(map, 'columns', 1, UiTableLimits.maxColumns)
      .map(
        (item) => UiTableColumn(
          label: v.text(item, 'label'),
          align: item.containsKey('align')
              ? v.enumValue(item, 'align', UiColumnAlign.values)
              : UiColumnAlign.start,
        ),
      )
      .toList();
  final rows = v.list(map, 'rows', 1, UiTableLimits.maxRows).map((row) {
    if (row is! List) throw UiBlockInvalidReason.wrongType;
    if (row.length != columns.length) throw UiBlockInvalidReason.outOfRange;
    return row.map<Object?>((cell) {
      if (cell == null) return null;
      if (cell is String) {
        return v.trim(cell, UiTableLimits.maxCellRunes);
      }
      if (cell is num) {
        v.number(cell);
        return cell;
      }
      throw UiBlockInvalidReason.wrongType;
    }).toList();
  }).toList();
  return UiTableBlock(title: title, columns: columns, rows: rows);
}

/// Copy/search text uses saved labels and defaults, never local edits.
List<String> plainUiTable(UiTableBlock block, UiPlainTextOptions options) {
  final lines = <String>[];
  final markdown = options.markdown;
  final columns = block.columns;
  final rows = block.rows;
  String row(Iterable<Object?> cells) {
    final values = cells
        .map((cell) {
          final text = uiPlainNumber(cell);
          return markdown
              ? text
                    .replaceAll('\\', '\\\\')
                    .replaceAll('|', r'\|')
                    .replaceAll('\n', '<br>')
              : text;
        })
        .join(' | ');
    return markdown ? '| $values |' : values;
  }

  lines.add(row(columns.map((column) => column.label)));
  if (markdown) {
    lines.add(
      row(
        columns.map(
          (column) => column.align == UiColumnAlign.end ? '---:' : '---',
        ),
      ),
    );
  }
  lines.addAll(rows.map(row));
  return lines;
}

const uiBlockDefinition = UiBlockDefinition<UiTableBlock>(
  type: 'table',
  parse: parseUiTable,
  plainText: plainUiTable,
);
