// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:math' as math;

/// Shared limits at the final model boundary, including saved legacy rows.
const modelToolResultChars = 100000;

/// Maximum tool text retained from one turn in a later model request.
const modelTurnToolChars = 200000;

/// Removes encoded bytes while leaving ordinary prose and short identifiers.
/// Raw RPC data stays available to the sandbox; only model text uses this.
String omitModelBinary(
  String text, {
  required String reference,
  bool binary = false,
}) {
  final note =
      '[Binary data omitted; source: $reference. '
      'Process bytes with execute_code/read_file instead of printing them.]';
  if (binary || RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f]').hasMatch(text)) {
    return note;
  }
  var safe = text.replaceAll(
    RegExp(r'data:[a-zA-Z0-9.+/-]+;base64,[a-zA-Z0-9+/=_-]*'),
    note,
  );
  // Long unbroken encoded-looking runs are data, including all-zero base64.
  safe = safe.replaceAll(RegExp(r'[a-zA-Z0-9+/_-]{256,}={0,2}'), note);
  // Small explicit byte fields also never belong in model-facing JSON.
  safe = safe.replaceAllMapped(
    RegExp(r'"(?:content_base64|base64Data|base64_data)"\s*:\s*"[^"\\]*"'),
    (_) => '"binary_omitted":${jsonEncode(note)}',
  );
  return safe;
}

/// Keeps the omission notice inside the ceiling, even at an exhausted budget.
String boundModelToolText(
  String text, {
  required int limit,
  required String reference,
}) {
  final safe = omitModelBinary(text, reference: reference);
  final target = math.max(0, limit);
  if (safe.length <= target) return safe;
  final note =
      '\n[Tool output omitted; source: $reference. Request a smaller page.]';
  if (note.length >= target) return note.substring(0, target);
  return '${safe.substring(0, target - note.length)}$note';
}
