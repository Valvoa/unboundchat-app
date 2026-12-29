// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_formula.dart';

void main() {
  test('chart values and labels are defensive immutable copies', () {
    final values = [1.0];
    final series = UiChartSeries(name: 'A', values: values);
    final labels = ['a'];
    final seriesList = [series];
    final block = UiChartBlock(
      kind: UiChartKind.bar,
      labels: labels,
      series: seriesList,
    );
    values[0] = 9;
    labels[0] = 'b';
    seriesList.clear();
    expect(block.labels, ['a']);
    expect(block.series.single.values, [1.0]);
    expect(() => block.labels.add('c'), throwsUnsupportedError);
    expect(() => block.series.clear(), throwsUnsupportedError);
    expect(() => series.values[0] = 2, throwsUnsupportedError);
  });
  test('tables deeply copy both row levels', () {
    final rows = <List<Object?>>[
      [1, 'a'],
    ];
    final columns = [
      const UiTableColumn(label: 'A'),
      const UiTableColumn(label: 'B'),
    ];
    final block = UiTableBlock(columns: columns, rows: rows);
    rows[0][0] = 9;
    rows.clear();
    columns.clear();
    expect(block.rows, [
      [1, 'a'],
    ]);
    expect(block.columns, hasLength(2));
    expect(() => block.rows.clear(), throwsUnsupportedError);
    expect(() => block.rows[0][0] = 2, throwsUnsupportedError);
    expect(() => block.columns.clear(), throwsUnsupportedError);
  });
  test('all other collection models freeze their contents', () {
    final texts = ['a', 'b'];
    final item = UiCompareItem(
      name: 'A',
      highlights: texts,
      pros: texts,
      cons: texts,
    );
    final compare = UiCompareBlock(items: [item]);
    final steps = UiStepsBlock(items: const [UiStepItem(title: 'A')]);
    final stats = UiStatsBlock(
      items: const [UiStatItem(label: 'A', value: '1')],
    );
    final choices = UiChoicesBlock(options: const [UiChoiceOption(label: 'A')]);
    final field = UiFormField(
      id: 'x',
      label: 'X',
      kind: UiFormFieldKind.select,
      options: texts,
    );
    final form = UiFormBlock(fields: [field]);
    final calc = UiCalcBlock(
      inputs: const [
        UiCalcInput(id: 'x', label: 'X', min: 0, max: 1, defaultValue: 0),
      ],
      outputs: [
        UiCalcOutput(
          label: 'Y',
          formula: 'x',
          compiledFormula: compileUiFormula('x', inputIds: {'x'}).expression!,
        ),
      ],
    );
    texts.clear();
    expect(item.highlights, ['a', 'b']);
    expect(field.options, ['a', 'b']);
    for (final list in <List<Object?>>[
      item.highlights,
      item.pros,
      item.cons,
      compare.items,
      steps.items,
      stats.items,
      choices.options,
      field.options,
      form.fields,
      calc.inputs,
      calc.outputs,
    ]) {
      expect(list.clear, throwsUnsupportedError);
    }
  });
  test('invalid blocks retain their reason, source and optional title', () {
    const block = UiBlockInvalid(
      reason: UiBlockInvalidReason.malformedJson,
      source: '{bad',
      title: 'Title',
    );
    expect(block.source, '{bad');
    expect(block.reason, UiBlockInvalidReason.malformedJson);
    expect(block.title, 'Title');
  });
}
