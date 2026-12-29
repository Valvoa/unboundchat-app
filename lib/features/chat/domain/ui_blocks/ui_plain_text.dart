// SPDX-License-Identifier: MIT
/// Formatting for human-facing copies of saved answer visuals.
enum UiPlainTextStyle { markdown, plain }

/// Labels are supplied by the localized copy/export caller.
class UiPlainTextOptions {
  const UiPlainTextOptions({
    this.style = UiPlainTextStyle.markdown,
    this.pros = 'Pros',
    this.cons = 'Cons',
  });
  final UiPlainTextStyle style;
  final String pros;
  final String cons;
  bool get markdown => style == UiPlainTextStyle.markdown;
}

String uiPlainNumber(Object? value) =>
    value is double && value == value.truncateToDouble()
    ? value.toStringAsFixed(0)
    : value?.toString() ?? '';
String uiPlainUnit(String? unit) =>
    unit == null || unit.isEmpty ? '' : ' $unit';
