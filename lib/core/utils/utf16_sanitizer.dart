// SPDX-License-Identifier: MIT
/// Repairs strings before handing them to Flutter text layout.
///
/// Some providers can return malformed UTF-16 with unpaired surrogate code
/// units. Dart can hold those strings, but native paragraph layout rejects
/// them. Replacing only invalid surrogate units preserves valid emoji pairs
/// while avoiding text-render crashes.
class Utf16Sanitizer {
  const Utf16Sanitizer._();

  static const int _zeroWidthSpace = 0x200B;

  static String repair(String input) {
    var changed = false;
    final output = StringBuffer();

    for (var i = 0; i < input.length; i++) {
      final unit = input.codeUnitAt(i);

      if (_isHighSurrogate(unit)) {
        if (i + 1 < input.length) {
          final next = input.codeUnitAt(i + 1);
          if (_isLowSurrogate(next)) {
            output
              ..writeCharCode(unit)
              ..writeCharCode(next);
            i++;
            continue;
          }
        }
        output.writeCharCode(0xFFFD);
        changed = true;
        continue;
      }

      if (_isLowSurrogate(unit)) {
        output.writeCharCode(0xFFFD);
        changed = true;
        continue;
      }

      output.writeCharCode(unit);
    }

    return changed ? output.toString() : input;
  }

  /// Prepares untrusted text before handing it to Flutter paragraph layout.
  ///
  /// This is intentionally display-only. It repairs malformed UTF-16, removes
  /// control characters that have no visual representation, normalizes line
  /// endings, and injects soft break opportunities into very long unbroken
  /// runs so platform font fallback and shaping do not have to process one
  /// enormous token.
  static String prepareForTextLayout(String input, {int maxUnbrokenRun = 256}) {
    assert(maxUnbrokenRun > 0);

    final repaired = repair(input);
    final normalized = _normalizeLineEndings(repaired);
    var changed =
        !identical(repaired, input) || !identical(normalized, repaired);

    var runLength = 0;
    var pendingSoftBreak = false;
    final output = StringBuffer();

    for (final rune in normalized.runes) {
      final preparedRune = _displayRune(rune);

      if (_resetsUnbrokenRun(preparedRune)) {
        runLength = 0;
        pendingSoftBreak = false;
        output.writeCharCode(preparedRune);
        if (preparedRune != rune) changed = true;
        continue;
      }

      if (pendingSoftBreak) {
        output.writeCharCode(_zeroWidthSpace);
        runLength = 0;
        pendingSoftBreak = false;
        changed = true;
      }

      output.writeCharCode(preparedRune);
      runLength++;
      if (preparedRune != rune) changed = true;
      if (runLength >= maxUnbrokenRun) {
        pendingSoftBreak = true;
      }
    }

    return changed ? output.toString() : input;
  }

  static String _normalizeLineEndings(String input) {
    if (!input.contains('\r')) return input;
    return input.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
  }

  static int _displayRune(int rune) {
    if (rune == 0x09 || rune == 0x0A) return rune;
    if ((rune >= 0x00 && rune <= 0x1F) || (rune >= 0x7F && rune <= 0x9F)) {
      return 0x20;
    }
    return rune;
  }

  static bool _resetsUnbrokenRun(int rune) {
    if (rune == _zeroWidthSpace) return true;
    if (rune <= 0x20) return true;
    if (rune == 0x85 || rune == 0xA0 || rune == 0x1680) return true;
    if (rune >= 0x2000 && rune <= 0x200A) return true;
    return rune == 0x2028 ||
        rune == 0x2029 ||
        rune == 0x202F ||
        rune == 0x205F ||
        rune == 0x3000;
  }

  static bool _isHighSurrogate(int unit) => unit >= 0xD800 && unit <= 0xDBFF;

  static bool _isLowSurrogate(int unit) => unit >= 0xDC00 && unit <= 0xDFFF;
}
