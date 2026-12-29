// SPDX-License-Identifier: MIT
import '../../ui_block_render_args.dart';
import '../../ui_block_shell.dart';
import 'package:flutter/material.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import '../../../../../domain/ui_blocks/types/form/form.dart';
import '../../../../../domain/ui_blocks/ui_form_reply.dart';
import '../../../../../domain/ui_blocks/ui_input_number.dart';
import '../../ui_number_slider.dart';

/// Native form which sends one visible reply and never edits the composer.
class UiForm extends StatefulWidget {
  const UiForm({
    super.key,
    required this.block,
    this.onSend,
    this.initialState = const {},
    this.onChanged,
    this.enabled = true,
  });
  final UiFormBlock block;
  final Map<String, dynamic> initialState;
  final ValueChanged<Map<String, dynamic>?>? onChanged;
  final bool enabled;
  final Future<bool> Function(String text)? onSend;
  @override
  State<UiForm> createState() => _UiFormState();
}

class _UiFormState extends State<UiForm> {
  late final Map<String, Object?> _values = {
    for (final field in widget.block.fields)
      field.id:
          field.defaultValue ??
          switch (field.kind) {
            UiFormFieldKind.slider => field.min,
            UiFormFieldKind.toggle => false,
            _ => null,
          },
    ...?widget.initialState['fields'] as Map<String, dynamic>?,
  };
  bool _sending = false;
  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final enabled = widget.enabled && widget.onSend != null && !_sending;
    return Tooltip(
      message: enabled ? '' : l10n.uiBlockLatestOnly,
      child: FocusTraversalGroup(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final field in widget.block.fields)
              Padding(
                padding: const EdgeInsets.only(bottom: AppSpacing.m),
                child: _field(field, enabled, l10n),
              ),
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: FilledButton(
                style: FilledButton.styleFrom(
                  minimumSize: const Size(
                    AppLayout.hitTarget,
                    AppLayout.hitTarget,
                  ),
                ),
                onPressed: enabled && isUiFormComplete(widget.block, _values)
                    ? () async {
                        setState(() => _sending = true);
                        try {
                          final accepted = await widget.onSend!(
                            composeUiFormReply(
                              widget.block,
                              _values,
                              yesLabel: l10n.yes,
                              noLabel: l10n.no,
                            ),
                          );
                          if (accepted) widget.onChanged?.call(null);
                        } finally {
                          if (mounted) setState(() => _sending = false);
                        }
                      }
                    : null,
                child: Text(
                  widget.block.submit ?? l10n.hermesButtonConfirmSend,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _field(UiFormField field, bool enabled, AppLocalizations l10n) {
    final label = field.isRequired
        ? '${field.label} · ${l10n.uiBlockRequired}'
        : field.label;
    void change(Object? value) => setState(() {
      _values[field.id] = value;
      widget.onChanged?.call({'fields': Map.of(_values)});
    });
    final value = _values[field.id];
    final sliderText = field.kind == UiFormFieldKind.slider
        ? formatUiInputNumber(
            (value as num).toDouble(),
            min: field.min!,
            max: field.max!,
            defaultValue:
                (field.defaultValue as num?)?.toDouble() ?? field.min!,
            step: field.step,
          )
        : null;
    return Semantics(
      label: label,
      child: switch (field.kind) {
        UiFormFieldKind.text || UiFormFieldKind.number => TextFormField(
          key: ValueKey(field.id),
          initialValue: value?.toString(),
          enabled: enabled,
          keyboardType: field.kind == UiFormFieldKind.number
              ? const TextInputType.numberWithOptions(
                  decimal: true,
                  signed: true,
                )
              : TextInputType.text,
          decoration: InputDecoration(
            label: Text(label),
            suffixText: field.unit,
            errorMaxLines: 3,
          ),
          autovalidateMode: AutovalidateMode.onUserInteraction,
          validator: field.kind == UiFormFieldKind.number
              ? (text) {
                  if (text == null || text.trim().isEmpty) return null;
                  final number = parseUiInputNumber(text);
                  return number == null ||
                          !number.isFinite ||
                          (field.min != null && number < field.min!) ||
                          (field.max != null && number > field.max!)
                      ? l10n.uiBlockInvalidNumber
                      : null;
                }
              : null,
          onChanged: change,
        ),
        UiFormFieldKind.select => LayoutBuilder(
          builder: (context, size) {
            if (field.options.length <= 3 &&
                field.options.every((option) => option.length <= 20) &&
                size.maxWidth >= AppLayout.tabletShortestSide) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(label),
                  const SizedBox(height: AppSpacing.s),
                  SegmentedButton<String>(
                    emptySelectionAllowed: true,
                    selected: {if (value is String) value},
                    segments: [
                      for (final option in field.options)
                        ButtonSegment(value: option, label: Text(option)),
                    ],
                    onSelectionChanged: enabled
                        ? (values) => change(values.firstOrNull)
                        : null,
                    style: SegmentedButton.styleFrom(
                      minimumSize: const Size(
                        AppLayout.hitTarget,
                        AppLayout.hitTarget,
                      ),
                    ),
                  ),
                ],
              );
            }
            return DropdownButtonFormField<String>(
              initialValue: value as String?,
              isExpanded: true,
              decoration: InputDecoration(label: Text(label)),
              items: [
                for (final option in field.options)
                  DropdownMenuItem(
                    value: option,
                    child: Tooltip(
                      message: option,
                      child: Text(
                        option,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
              ],
              onChanged: enabled ? change : null,
            );
          },
        ),
        UiFormFieldKind.toggle => SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(label),
          value: value as bool,
          onChanged: enabled ? change : null,
        ),
        UiFormFieldKind.slider => Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '$label: $sliderText${field.unit == null ? '' : ' ${field.unit}'}',
            ),
            UiNumberSlider(
              value: (value as num).toDouble(),
              min: field.min!,
              max: field.max!,
              label: sliderText!,
              onChanged: enabled
                  ? (number) => change(
                      snapUiValue(number, field.min!, field.max!, field.step),
                    )
                  : null,
            ),
          ],
        ),
      },
    );
  }
}

/// Snaps from the declared minimum; clamps the final partial step safely.
double snapUiValue(double value, double min, double max, double? step) {
  final bounded = value.clamp(min, max).toDouble();
  if (step == null) return bounded;
  final steps = (bounded - min) / step;
  // A step below double precision cannot meaningfully change this value.
  if (!steps.isFinite) return bounded;
  final snapped = min + steps.roundToDouble() * step;
  return snapped.isFinite ? snapped.clamp(min, max).toDouble() : bounded;
}

/// Registry entry with the shared answer card header and spacing.
Widget buildUiBlock(UiBlockRenderArgs args) => UiBlockShell(
  title: args.block.title,
  child: UiForm(
    block: args.block as UiFormBlock,
    onSend: args.onSend,
    initialState: args.initialState,
    onChanged: args.onChanged,
    enabled: args.enabled,
  ),
);
