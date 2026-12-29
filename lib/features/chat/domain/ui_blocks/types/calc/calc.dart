// SPDX-License-Identifier: MIT
import '../../ui_block_state_validation.dart';
import '../../ui_block_base.dart';
import '../../ui_block_definition.dart';
import '../../ui_block_validation.dart' as v;
import '../../ui_plain_text.dart';
import '../../ui_formula.dart';
import '../../ui_calc_engine.dart';

/// A local calculator with precompiled output expressions.
final class UiCalcBlock extends UiBlock {
  UiCalcBlock({
    super.title,
    required List<UiCalcInput> inputs,
    required List<UiCalcOutput> outputs,
  }) : inputs = List.unmodifiable(inputs),
       outputs = List.unmodifiable(outputs);
  final List<UiCalcInput> inputs;
  final List<UiCalcOutput> outputs;
}

/// A bounded numeric input and its initial value.
final class UiCalcInput {
  const UiCalcInput({
    required this.id,
    required this.label,
    required this.min,
    required this.max,
    required this.defaultValue,
    this.step,
    this.unit,
  });
  final String id;
  final String label;
  final double min;
  final double max;
  final double defaultValue;
  final double? step;
  final String? unit;
}

/// An output label, source expression, and compiled expression.
final class UiCalcOutput {
  const UiCalcOutput({
    required this.label,
    required this.formula,
    required this.compiledFormula,
    this.unit,
    this.decimals = 2,
  });
  final String label;
  final String formula;
  final UiFormula compiledFormula;
  final String? unit;
  final int decimals;
}

/// Validates the calc payload and its type-specific limits.
UiCalcBlock parseUiCalc(Map<String, dynamic> map) {
  final title = v.optionalText(map, 'title');
  final ids = <String>{};
  final inputs = v.objects(map, 'inputs', 1, 6).map((item) {
    final id = v.id(item, ids);
    final min = v.number(v.required(item, 'min'));
    final max = v.number(v.required(item, 'max'));
    if (min >= max) throw UiBlockInvalidReason.outOfRange;
    final value = v.number(v.required(item, 'default'));
    v.inRange(value, min, max);
    return UiCalcInput(
      id: id,
      label: v.text(item, 'label'),
      min: min,
      max: max,
      defaultValue: value,
      step: v.step(item),
      unit: v.unit(item),
    );
  }).toList();
  final outputs = v.objects(map, 'outputs', 1, 4).map((item) {
    final rawFormula = v.required(item, 'formula');
    if (rawFormula is! String) throw UiBlockInvalidReason.wrongType;
    if (rawFormula.length > 200) throw UiBlockInvalidReason.outOfRange;
    final formula = rawFormula.trim();
    if (formula.length > 200) throw UiBlockInvalidReason.outOfRange;
    final compiled = compileUiFormula(formula, inputIds: ids);
    if (compiled.expression == null) throw UiBlockInvalidReason.outOfRange;
    final decimals = item.containsKey('decimals') ? item['decimals'] : 2;
    if (decimals is! int) throw UiBlockInvalidReason.wrongType;
    if (decimals < 0 || decimals > 6) throw UiBlockInvalidReason.outOfRange;
    return UiCalcOutput(
      label: v.text(item, 'label'),
      formula: formula,
      compiledFormula: compiled.expression!,
      unit: v.unit(item),
      decimals: decimals,
    );
  }).toList();
  return UiCalcBlock(title: title, inputs: inputs, outputs: outputs);
}

/// Copy/search text uses saved labels and defaults, never local edits.
List<String> plainUiCalc(UiCalcBlock block, UiPlainTextOptions options) {
  final lines = <String>[];
  final inputs = block.inputs;
  final outputs = block.outputs;
  for (final input in inputs) {
    lines.add(
      '${input.label}: ${uiPlainNumber(input.defaultValue)}${uiPlainUnit(input.unit)} (${uiPlainNumber(input.min)}–${uiPlainNumber(input.max)})',
    );
  }
  final values = evaluateUiCalc(block, const {});
  for (var i = 0; i < outputs.length; i++) {
    lines.add(
      '${outputs[i].label}: ${values[i]}${uiPlainUnit(outputs[i].unit)}',
    );
  }
  return lines;
}

const uiBlockDefinition = UiBlockDefinition<UiCalcBlock>(
  type: 'calc',
  parse: parseUiCalc,
  plainText: plainUiCalc,
  validateState: restoreUiCalc,
);

/// Discards saved values that do not belong to the current controls.
Map<String, dynamic> restoreUiCalc(UiCalcBlock block, Map saved) {
  final inputs = saved['inputs'];
  final text = saved['text'];
  return {
    'inputs': {
      if (inputs is Map)
        for (final input in block.inputs)
          if (uiStateNumber(inputs[input.id], input.min, input.max))
            input.id: (inputs[input.id] as num).toDouble(),
    },
    // Keep incomplete edits such as '-' independently of numeric output.
    'text': {
      if (text is Map)
        for (final input in block.inputs)
          if (uiStateRawNumber(text[input.id], input.min, input.max))
            input.id: text[input.id],
    },
  };
}
