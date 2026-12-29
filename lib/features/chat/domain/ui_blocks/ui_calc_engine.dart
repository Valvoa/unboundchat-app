// SPDX-License-Identifier: MIT
import 'types/calc/calc.dart';

/// Returns numeric output text in declaration order; units stay on the model.
/// Missing inputs use defaults. Values are clamped without snapping to steps.
/// A NaN input or invalid arithmetic produces the visible em dash fallback.
List<String> evaluateUiCalc(UiCalcBlock block, Map<String, num> values) {
  final inputs = <String, double>{};
  for (final input in block.inputs) {
    final value = (values[input.id] ?? input.defaultValue).toDouble();
    inputs[input.id] = value.isNaN
        ? double.nan
        : value.clamp(input.min, input.max).toDouble();
  }
  return List.unmodifiable(
    block.outputs.map((output) {
      final value = output.compiledFormula.evaluate(inputs);
      if (!value.isFinite) return '—';
      // Avoid a negative zero for values rounded down to zero at this precision.
      final text = value.toStringAsFixed(output.decimals);
      return text.startsWith('-') && double.tryParse(text) == 0
          ? text.substring(1)
          : text;
    }),
  );
}
