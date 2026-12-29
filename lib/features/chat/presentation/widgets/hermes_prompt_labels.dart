// SPDX-License-Identifier: MIT
import '../../../hermes/hermes_prompt.dart';

/// The decoration stock appends to the option it recommends.
///
/// Stock owns the string (`tools/clarify_tool.py::RECOMMENDED_LABEL`) and
/// matches it back case-insensitively as a trailing suffix only
/// (`strip_recommended`, `clarify_tool.py:98-109`), so the card may hide it
/// from the label it *draws* while still sending the label verbatim.
const String _hermesPromptRecommendedSuffix = '(Recommended)';

/// Whether stock decorated [label] as its recommendation.
bool hermesPromptLabelIsRecommended(String label) => label
    .trim()
    .toLowerCase()
    .endsWith(_hermesPromptRecommendedSuffix.toLowerCase());

/// [label] without stock's trailing `(Recommended)` decoration.
///
/// Mirrors stock's `strip_recommended` exactly — trailing suffix only, matched
/// case-insensitively, result trimmed — so what the card shows and what stock
/// compares against can never drift apart.
String hermesPromptLabelWithoutRecommended(String label) {
  final trimmed = label.trim();
  if (!hermesPromptLabelIsRecommended(trimmed)) return trimmed;
  return trimmed
      .substring(0, trimmed.length - _hermesPromptRecommendedSuffix.length)
      .trim();
}

/// The one option an own answer names when no box is ticked, else `null`.
///
/// A bare "2" means option 2 on every route. Stock's
/// typed-text coercion already reads it that way on the relay route, while the
/// native route would deliver the literal text; answering with the option
/// itself makes both routes agree. Only a single token counts — a 1-based
/// position within range, else one option label compared the way stock does
/// (trimmed, case-insensitive, decoration stripped). A position wins over an
/// all-digit label, as in stock. Anything with a comma stays the user's own
/// text.
HermesPromptOption? hermesPromptOptionNamedByOwnAnswer(
  List<HermesPromptOption> selectable,
  String ownText,
) {
  final own = ownText.trim();
  if (own.isEmpty || own.contains(',')) return null;
  if (RegExp(r'^[0-9]+$').hasMatch(own)) {
    final position = int.tryParse(own);
    if (position != null && position >= 1 && position <= selectable.length) {
      return selectable[position - 1];
    }
  }
  final label = hermesPromptLabelWithoutRecommended(own).toLowerCase();
  for (final option in selectable) {
    if (hermesPromptLabelWithoutRecommended(option.label).toLowerCase() ==
        label) {
      return option;
    }
  }
  return null;
}
