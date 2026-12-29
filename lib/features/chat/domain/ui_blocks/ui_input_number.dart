// SPDX-License-Identifier: MIT
/// Parses a finite number typed into an answer-block input.
///
/// A single comma or dot is a decimal mark in every locale, except a comma
/// before exactly three digits, which could be a thousands separator. Leading decimal
/// marks and scientific notation are supported. Whitespace, including NBSP and
/// narrow NBSP, is trimmed at the edges. Group separators are rejected rather
/// than guessed, so the same edit never changes magnitude with the locale.
double? parseUiInputNumber(String source) {
  final text = source.trim();
  if (!RegExp(
    r'^[+-]?(?:[0-9]+(?:[.,][0-9]+)?|[.,][0-9]+)(?:[eE][+-]?[0-9]+)?$',
  ).hasMatch(text)) {
    return null;
  }
  // "1,500" is fifteen hundred in English and one and a half in Russian. A
  // comma before exactly three digits is ambiguous, so ask for a retype.
  if (RegExp(r'^[+-]?[0-9]+,[0-9]{3}$').hasMatch(text)) return null;
  final number = double.tryParse(text.replaceAll(',', '.'));
  return number != null && number.isFinite ? number : null;
}
