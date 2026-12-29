// SPDX-License-Identifier: MIT
import '../../ui_block_state_validation.dart';
import '../../ui_block_base.dart';
import '../../ui_block_definition.dart';
import '../../ui_block_validation.dart' as v;
import '../../ui_plain_text.dart';

/// Supported local form controls.
enum UiFormFieldKind { text, number, select, slider, toggle }

/// A form whose completed values become one visible reply.
final class UiFormBlock extends UiBlock {
  UiFormBlock({super.title, required List<UiFormField> fields, this.submit})
    : fields = List.unmodifiable(fields);
  final List<UiFormField> fields;
  final String? submit;
}

/// A validated field; defaults are absent or match the control kind.
final class UiFormField {
  UiFormField({
    required this.id,
    required this.label,
    required this.kind,
    List<String> options = const [],
    this.min,
    this.max,
    this.step,
    this.defaultValue,
    this.unit,
    this.isRequired = false,
  }) : options = List.unmodifiable(options);
  final String id;
  final String label;
  final UiFormFieldKind kind;
  final List<String> options;
  final double? min;
  final double? max;
  final double? step;
  final Object? defaultValue;
  final String? unit;
  final bool isRequired;
}

/// Validates the form payload and its type-specific limits.
UiFormBlock parseUiForm(Map<String, dynamic> map) {
  final title = v.optionalText(map, 'title');
  final ids = <String>{};
  final fields = v
      .objects(map, 'fields', 1, 8)
      .map((item) => _field(item, ids))
      .toList();
  return UiFormBlock(
    title: title,
    fields: fields,
    submit: v.optionalText(map, 'submit'),
  );
}

UiFormField _field(Map<String, dynamic> item, Set<String> ids) {
  final id = v.id(item, ids);
  final kind = v.enumValue(item, 'kind', UiFormFieldKind.values);
  final options = item.containsKey('options') || kind == UiFormFieldKind.select
      ? v.strings(item, 'options', 2, 12)
      : <String>[];
  final min = v.optionalNumber(item, 'min');
  final max = v.optionalNumber(item, 'max');
  if (kind == UiFormFieldKind.slider && (min == null || max == null)) {
    throw UiBlockInvalidReason.missingField;
  }
  if (min != null &&
      max != null &&
      (min > max || (kind == UiFormFieldKind.slider && min == max))) {
    throw UiBlockInvalidReason.outOfRange;
  }
  Object? value;
  if (item.containsKey('default')) {
    value = item['default'];
    switch (kind) {
      case UiFormFieldKind.text:
      case UiFormFieldKind.select:
        if (value is! String) throw UiBlockInvalidReason.wrongType;
        value = v.trim(value, 200);
        if (kind == UiFormFieldKind.select && !options.contains(value)) {
          throw UiBlockInvalidReason.outOfRange;
        }
      case UiFormFieldKind.number:
      case UiFormFieldKind.slider:
        final number = v.number(value);
        v.inRange(number, min, max);
        value = number;
      case UiFormFieldKind.toggle:
        if (value is! bool) throw UiBlockInvalidReason.wrongType;
    }
  }
  return UiFormField(
    id: id,
    label: v.text(item, 'label'),
    kind: kind,
    options: options,
    min: min,
    max: max,
    step: v.step(item),
    defaultValue: value,
    unit: v.unit(item),
    isRequired: v.boolean(item, 'required'),
  );
}

/// Copy/search text uses saved labels and defaults, never local edits.
List<String> plainUiForm(UiFormBlock block, UiPlainTextOptions options) {
  final lines = <String>[];
  final fields = block.fields;
  for (final field in fields) {
    final options = field.options.isEmpty
        ? ''
        : ', ${field.options.join(', ')}';
    final value = field.defaultValue == null
        ? ''
        : ': ${uiPlainNumber(field.defaultValue)}${uiPlainUnit(field.unit)}';
    lines.add('- ${field.label} (${field.kind.name}$options)$value');
  }
  return lines;
}

const uiBlockDefinition = UiBlockDefinition<UiFormBlock>(
  type: 'form',
  parse: parseUiForm,
  plainText: plainUiForm,
  validateState: restoreUiForm,
);

/// Discards saved values that do not belong to the current controls.
Map<String, dynamic> restoreUiForm(UiFormBlock block, Map saved) {
  final fields = saved['fields'];
  if (fields is! Map) return {};
  final valid = <String, dynamic>{};
  for (final field in block.fields) {
    if (!fields.containsKey(field.id)) continue;
    final value = fields[field.id];
    final accepted = switch (field.kind) {
      UiFormFieldKind.text => value is String,
      // Raw number edits can be incomplete; parsed values must be bounded.
      UiFormFieldKind.number =>
        uiStateRawNumber(value, field.min, field.max) ||
            uiStateNumber(value, field.min, field.max),
      UiFormFieldKind.select =>
        value == null || (value is String && field.options.contains(value)),
      UiFormFieldKind.toggle => value is bool,
      UiFormFieldKind.slider => uiStateNumber(value, field.min, field.max),
    };
    if (accepted) valid[field.id] = value;
  }
  return {'fields': valid};
}
