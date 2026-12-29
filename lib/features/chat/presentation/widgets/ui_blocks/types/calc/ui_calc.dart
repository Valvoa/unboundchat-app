// SPDX-License-Identifier: MIT
import '../../ui_block_render_args.dart';
import '../../ui_block_shell.dart';
import 'package:flutter/material.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/typography.dart';
import '../../../../../domain/ui_blocks/types/calc/calc.dart';
import '../../../../../domain/ui_blocks/ui_calc_engine.dart';
import '../../../../../domain/ui_blocks/ui_input_number.dart';
import '../../ui_form.dart' show snapUiValue;
import '../../ui_number_slider.dart';

/// Local calculator with synchronized, bounded numeric inputs.
class UiCalc extends StatefulWidget {
  const UiCalc({
    super.key,
    required this.block,
    this.initialState = const {},
    this.onChanged,
    this.enabled = true,
  });
  final UiCalcBlock block;
  final Map<String, dynamic> initialState;
  final ValueChanged<Map<String, dynamic>?>? onChanged;
  final bool enabled;
  @override
  State<UiCalc> createState() => _UiCalcState();
}

class _UiCalcState extends State<UiCalc> {
  late final _values = {
    for (final input in widget.block.inputs)
      input.id:
          (widget.initialState['inputs'] as Map?)?[input.id] as double? ??
          input.defaultValue,
  };
  late final _controllers = {
    for (final input in widget.block.inputs)
      input.id: TextEditingController(
        text:
            (widget.initialState['text'] as Map?)?[input.id] as String? ??
            _format(input, _values[input.id]!),
      ),
  };
  void _save() => widget.onChanged?.call({
    'inputs': Map.of(_values),
    'text': {for (final e in _controllers.entries) e.key: e.value.text},
  });

  @override
  void dispose() {
    for (final controller in _controllers.values) {
      controller.dispose();
    }
    super.dispose();
  }

  String _format(UiCalcInput input, double value) => formatUiInputNumber(
    value,
    min: input.min,
    max: input.max,
    defaultValue: input.defaultValue,
    step: input.step,
  );

  void _change(UiCalcInput input, double value, {bool keepText = false}) {
    final next = snapUiValue(
      value.isFinite ? value : _values[input.id]!,
      input.min,
      input.max,
      input.step,
    );
    setState(() {
      _values[input.id] = next;
      // Preserve a valid decimal edit; clamping or snapping must stay visible.
      if (!keepText || next != value) {
        final text = _format(input, next);
        _controllers[input.id]!.value = TextEditingValue(
          text: text,
          selection: TextSelection.collapsed(offset: text.length),
        );
      }
    });
    _save();
  }

  @override
  Widget build(BuildContext context) {
    final outputs = evaluateUiCalc(widget.block, _values);
    return FocusTraversalGroup(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final input in widget.block.inputs) ...[
            Semantics(
              label: input.label,
              child: TextField(
                controller: _controllers[input.id],
                enabled: widget.enabled,
                decoration: InputDecoration(
                  label: Text(input.label),
                  suffixText: input.unit,
                ),
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                  signed: true,
                ),
                onChanged: (text) {
                  final value = parseUiInputNumber(text);
                  if (value != null && value.isFinite) {
                    setState(
                      () => _values[input.id] = value
                          .clamp(input.min, input.max)
                          .toDouble(),
                    );
                  }
                  _save();
                },
                onEditingComplete: () {
                  final value = parseUiInputNumber(
                    _controllers[input.id]!.text,
                  );
                  _change(
                    input,
                    value ?? _values[input.id]!,
                    keepText: value != null,
                  );
                  FocusScope.of(context).nextFocus();
                },
              ),
            ),
            Semantics(
              label: input.label,
              child: UiNumberSlider(
                key: ValueKey('calc-${input.id}'),
                value: _values[input.id]!,
                min: input.min,
                max: input.max,
                label: _format(input, _values[input.id]!),
                onChanged: widget.enabled
                    ? (value) => _change(input, value)
                    : null,
              ),
            ),
          ],
          for (var i = 0; i < outputs.length; i++)
            Padding(
              padding: const EdgeInsets.only(top: AppSpacing.s),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(widget.block.outputs[i].label),
                  Text(
                    '${outputs[i]}${widget.block.outputs[i].unit == null ? '' : ' ${widget.block.outputs[i].unit}'}',
                    style: AppTypography.sectionTitle,
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// Registry entry with the shared answer card header and spacing.
Widget buildUiBlock(UiBlockRenderArgs args) => UiBlockShell(
  title: args.block.title,
  child: UiCalc(
    block: args.block as UiCalcBlock,
    initialState: args.initialState,
    onChanged: args.onChanged,
    enabled: args.enabled,
  ),
);
