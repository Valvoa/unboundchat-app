// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

/// Preserves finite endpoints even when their difference exceeds a double.
class UiNumberSlider extends StatelessWidget {
  const UiNumberSlider({
    super.key,
    required this.value,
    required this.min,
    required this.max,
    required this.label,
    required this.onChanged,
  });
  final double value;
  final double min;
  final double max;
  final String label;
  final ValueChanged<double>? onChanged;

  @override
  Widget build(BuildContext context) {
    final scale = (max - min).isFinite
        ? 1.0
        : (min.abs() > max.abs() ? min.abs() : max.abs());
    return Slider(
      value: value / scale,
      min: min / scale,
      max: max / scale,
      label: label,
      semanticFormatterCallback: (_) => label,
      onChanged: onChanged == null
          ? null
          : (value) => onChanged!((value * scale).clamp(min, max)),
    );
  }
}

/// Preserves the exact input value while keeping whole-number labels compact.
String formatUiInputNumber(
  double value, {
  required double min,
  required double max,
  required double defaultValue,
  double? step,
}) {
  // toString uses the shortest decimal representation that round trips.
  // Fixed decimal limits can misrepresent accepted steps and restored drafts.
  final text = value.toString();
  return text.endsWith('.0') ? text.substring(0, text.length - 2) : text;
}
