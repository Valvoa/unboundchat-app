// SPDX-License-Identifier: MIT
import 'types/form/form.dart';
import 'ui_input_number.dart';

/// Whether all required fields are filled and all supplied values are valid.
/// Missing map entries use the field default; explicit null clears a default.
bool isUiFormComplete(UiFormBlock block, Map<String, Object?> values) {
  for (final field in block.fields) {
    final value = _value(field, values);
    if (_empty(value)) {
      if (field.isRequired) return false;
      continue;
    }
    switch (field.kind) {
      case UiFormFieldKind.text:
        if (value is! String) return false;
      case UiFormFieldKind.select:
        if (value is! String || !field.options.contains(value.trim())) {
          return false;
        }
      case UiFormFieldKind.toggle:
        if (value is! bool) return false;
      case UiFormFieldKind.number:
      case UiFormFieldKind.slider:
        final number = _number(value);
        if (number == null ||
            !number.isFinite ||
            (field.min != null && number < field.min!) ||
            (field.max != null && number > field.max!)) {
          return false;
        }
    }
  }
  return true;
}

/// Builds the single visible user reply. Call after [isUiFormComplete].
/// Toggle words are supplied by the caller's localization layer.
String composeUiFormReply(
  UiFormBlock block,
  Map<String, Object?> values, {
  required String yesLabel,
  required String noLabel,
}) {
  final lines = <String>[];
  if (block.title != null && block.title!.isNotEmpty) lines.add(block.title!);
  for (final field in block.fields) {
    final value = _value(field, values);
    if (_empty(value) && !field.isRequired) continue;
    String text;
    if (value is bool) {
      text = value ? yesLabel : noLabel;
    } else if (field.kind == UiFormFieldKind.number ||
        field.kind == UiFormFieldKind.slider) {
      final number = _number(value);
      text = number == null ? '' : _format(number);
    } else {
      text = value is String ? value.trim() : '';
    }
    final unit = field.unit;
    lines.add(
      '${field.label}: $text${unit == null || unit.isEmpty ? '' : ' $unit'}',
    );
  }
  return lines.join('\n');
}

Object? _value(UiFormField field, Map<String, Object?> values) =>
    values.containsKey(field.id) ? values[field.id] : field.defaultValue;
bool _empty(Object? value) =>
    value == null || (value is String && value.trim().isEmpty);
double? _number(Object? value) => switch (value) {
  num() => value.toDouble(),
  String() => parseUiInputNumber(value),
  _ => null,
};
String _format(double value) {
  if (value == 0) return '0';
  final text = value.toString();
  return text.endsWith('.0') ? text.substring(0, text.length - 2) : text;
}
