// SPDX-License-Identifier: MIT
/// The generator in services/e2e/protocol/trusted_add_code.dart uses
/// ABCDEFGHJKLMNPQRSTUVWXYZ23456789. I, O, 0 and 1 are all excluded, while
/// L is valid: O→0 and I/L→1 cannot yield valid, unambiguous symbols here.
/// Do not guess replacements or discard invalid symbols or excess characters.
const addCodeAlphabet = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';

final _separators = RegExp(r'[\s._-]');
final _complete = RegExp('^[$addCodeAlphabet]{16}\$');
final _embedded = RegExp(
  r'(?<![A-Za-z0-9])(?=([A-Za-z0-9]{4}(?:[\s._-]+'
  r'[A-Za-z0-9]{4}){3}|[A-Za-z0-9]{16})(?![A-Za-z0-9]))',
);

/// Canonical display for typing and clipboard input, including one code in
/// surrounding prose. Multiple candidate codes remain invalid, never guessed.
String normalizeAddCodeInput(String input) {
  var value = input.trim().toUpperCase();
  final compact = value.replaceAll(_separators, '');
  if (!RegExp(r'^[A-Z0-9]*$').hasMatch(compact) || compact.length > 16) {
    final candidates = _embedded
        .allMatches(value)
        .where(
          (candidate) => _complete.hasMatch(
            candidate.group(1)!.replaceAll(_separators, ''),
          ),
        )
        .toList();
    if (candidates.length == 1) {
      final candidate = candidates.single;
      final code = candidate.group(1)!;
      final outside = value.replaceRange(
        candidate.start,
        candidate.start + code.length,
        '',
      );
      // Extra code groups/symbols are excess input, not surrounding prose.
      final onlyCodeFragments = outside
          .split(_separators)
          .where((s) => s.isNotEmpty)
          .every(
            (s) =>
                s.length <= 4 && RegExp('^[$addCodeAlphabet]+\$').hasMatch(s),
          );
      if (!onlyCodeFragments) value = code;
    }
  }
  value = value.replaceAll(_separators, '');
  return [
    for (var i = 0; i < value.length; i += 4)
      value.substring(i, (i + 4).clamp(0, value.length)),
  ].join('-');
}

bool isCompleteAddCode(String input) =>
    _complete.hasMatch(normalizeAddCodeInput(input).replaceAll('-', ''));

const _qrPrefix = 'ubc-add:1:';

String encodeAddCodePayload(String code) {
  final canonical = normalizeAddCodeInput(code);
  if (!isCompleteAddCode(canonical)) {
    throw const FormatException('invalid_device_code');
  }
  return '$_qrPrefix$canonical';
}

/// QR admission is intentionally stricter than clipboard extraction. No URI,
/// prose, future version, extra field, or unrelated barcode may submit a code.
String? decodeAddCodePayload(String payload) {
  if (!payload.startsWith(_qrPrefix)) return null;
  final body = payload.substring(_qrPrefix.length);
  if (!RegExp(r'^[A-Za-z0-9\s._-]+$').hasMatch(body)) return null;
  // Never extract a substring from a QR body containing excess symbols.
  if (!_complete.hasMatch(body.replaceAll(_separators, '').toUpperCase())) {
    return null;
  }
  final code = normalizeAddCodeInput(body);
  return isCompleteAddCode(code) ? code : null;
}
