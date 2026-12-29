// SPDX-License-Identifier: MIT
import '../../ui_block_base.dart';
import '../../ui_block_definition.dart';
import '../../ui_block_validation.dart' as v;
import '../../ui_plain_text.dart';

/// Supported chart presentations.
enum UiChartKind { bar, line, area, pie }

/// A chart with equally sized category and value lists.
final class UiChartBlock extends UiBlock {
  UiChartBlock({
    super.title,
    required this.kind,
    required List<String> labels,
    required List<UiChartSeries> series,
    this.unit,
    this.stacked = false,
  }) : labels = List.unmodifiable(labels),
       series = List.unmodifiable(series);
  final UiChartKind kind;
  final List<String> labels;
  final List<UiChartSeries> series;
  final String? unit;
  final bool stacked;
}

/// One named numeric series.
final class UiChartSeries {
  UiChartSeries({required this.name, required List<double> values})
    : values = List.unmodifiable(values);
  final String name;
  final List<double> values;
}

/// Validates the chart payload and its type-specific limits.
UiChartBlock parseUiChart(Map<String, dynamic> map) {
  final title = v.optionalText(map, 'title');
  final kind = v.enumValue(map, 'kind', UiChartKind.values);
  final labels = v.strings(map, 'labels', 1, kind == UiChartKind.pie ? 8 : 50);
  final series = v
      .objects(map, 'series', 1, kind == UiChartKind.pie ? 1 : 4)
      .map((item) {
        final values = v.list(item, 'values', 1, 50).map(v.number).toList();
        if (values.length != labels.length) {
          throw UiBlockInvalidReason.outOfRange;
        }
        if (kind == UiChartKind.pie &&
            (values.any((v) => v < 0) || !values.any((v) => v > 0))) {
          throw UiBlockInvalidReason.outOfRange;
        }
        return UiChartSeries(name: v.text(item, 'name'), values: values);
      })
      .toList();
  final stacked = v.boolean(map, 'stacked');
  if (stacked && kind != UiChartKind.bar && kind != UiChartKind.area) {
    throw UiBlockInvalidReason.outOfRange;
  }
  return UiChartBlock(
    title: title,
    kind: kind,
    labels: labels,
    series: series,
    unit: v.unit(map),
    stacked: stacked,
  );
}

/// Copy/search text uses saved labels and defaults, never local edits.
List<String> plainUiChart(UiChartBlock block, UiPlainTextOptions options) {
  final lines = <String>[];
  final labels = block.labels;
  final series = block.series;
  final unit = block.unit;
  if (series.length > 1) {
    lines.add(series.map((item) => item.name).join(' · '));
  }
  for (var i = 0; i < labels.length; i++) {
    lines.add(
      '${labels[i]}: ${series.map((item) => '${uiPlainNumber(item.values[i])}${uiPlainUnit(unit)}').join(' · ')}',
    );
  }
  return lines;
}

const uiBlockDefinition = UiBlockDefinition<UiChartBlock>(
  type: 'chart',
  parse: parseUiChart,
  plainText: plainUiChart,
);
