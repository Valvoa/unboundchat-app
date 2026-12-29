// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:math' as math;

import '../../../logging/app_logger.dart';
import '../../../logging/log_events.dart';
import '../../../logging/log_fields.dart';
import '../contracts/repeated_result_stub.dart';
import '../session/model_tool_text.dart';

/// Projects recognized native file pages without copying an already backed file.
/// Invalid/error envelopes remain unchanged at the caller.
String? projectPublicFileResult(
  String raw, {
  required int ceilingChars,
  required int remainingChars,
}) {
  // The guardrail's repeat-call stub is plain text on purpose; it is not a
  // file page and not a failure.
  if (isRepeatedResultStub(raw)) return null;
  Object? decoded;
  try {
    decoded = jsonDecode(raw);
  } on FormatException catch (error) {
    AppLogger.instance.event(
      LogEvents.agentOrchestratorRunDegraded,
      fields: {'failureType': LogValue.errorType(error)},
    );
    return null;
  }
  if (decoded is! Map<String, dynamic> ||
      decoded.containsKey('error') ||
      decoded['path'] is! String ||
      (decoded['path'] as String).length > 1024) {
    return null;
  }
  final binary =
      decoded['encoding'] == 'base64' &&
      decoded['content_base64'] is String &&
      decoded['bytes'] is int &&
      (decoded['bytes'] as int) >= 0;
  final text =
      decoded['content'] is String &&
      decoded['revision'] is int &&
      decoded['total_lines'] is int &&
      (decoded['total_lines'] as int) >= 0 &&
      decoded['truncated'] is bool;
  if (!binary && !text) return null;
  if ((decoded.containsKey('revision') &&
          decoded['revision'] != null &&
          decoded['revision'] is! int) ||
      (decoded.containsKey('total_lines') && decoded['total_lines'] is! int) ||
      (decoded.containsKey('bytes') && decoded['bytes'] is! int) ||
      (decoded.containsKey('encoding') && decoded['encoding'] is! String) ||
      (binary && decoded.containsKey('content'))) {
    return null;
  }
  final target = math.max(0, math.min(ceilingChars, remainingChars));
  final hasBinaryText =
      !binary &&
      omitModelBinary(
            decoded['content'] as String,
            reference: decoded['path'] as String,
          ) !=
          decoded['content'];
  if (!binary &&
      !hasBinaryText &&
      raw.length <= target &&
      decoded['truncated_lines'] != true) {
    return raw;
  }
  final metadata = <String, Object?>{
    for (final key in ['path', 'revision', 'total_lines', 'encoding', 'bytes'])
      if (decoded.containsKey(key)) key: decoded[key],
  };
  if (decoded['note'] != null) {
    if (decoded['note'] is! String ||
        jsonEncode(decoded['note']).length > 1024) {
      return null;
    }
    metadata['note'] = omitModelBinary(
      decoded['note'] as String,
      reference: decoded['path'] as String,
    );
  }
  final projection = <String, Object?>{
    'omitted': true,
    if (text) 'original_truncated': decoded['truncated'],
    if (decoded.containsKey('truncated_by'))
      'original_truncated_by': decoded['truncated_by'],
    if (decoded.containsKey('truncated_lines'))
      'original_truncated_lines': decoded['truncated_lines'],
    'guidance':
        'Content omitted from model context. If available, use read_file for '
        'continuation or execute_code with read_file for exact programmatic '
        'processing; do not treat this preview as the complete source.',
  };
  // Only known scalar flags can enter this bounded metadata envelope.
  if (projection['original_truncated_by'] != null &&
      (projection['original_truncated_by'] is! String ||
          (projection['original_truncated_by'] as String).length > 64)) {
    return null;
  }
  if (projection.containsKey('original_truncated_lines') &&
      projection['original_truncated_lines'] is! bool) {
    return null;
  }
  metadata['truncated'] = true;
  metadata['truncated_by'] = 'model_context';
  metadata['public_projection'] = projection;
  if (binary) {
    projection['requires_programmatic_processing'] = true;
    final encoded = jsonEncode(metadata);
    return boundModelToolText(
      encoded,
      limit: target,
      reference: decoded['path'] as String,
    );
  }
  final content = decoded['content'] as String;
  final lines = content.isEmpty ? <String>[] : content.split('\n');
  final numbers = <int>[];
  for (final line in lines) {
    final match = RegExp(r'^(\d+)\|').firstMatch(line);
    if (match == null) return null;
    final number = int.tryParse(match.group(1)!);
    if (number == null ||
        number < 1 ||
        (numbers.isNotEmpty && number != numbers.last + 1)) {
      return null;
    }
    numbers.add(number);
  }
  if (numbers.isEmpty) return null;
  if (numbers.last > (decoded['total_lines'] as int)) return null;
  metadata['content'] = '';
  metadata['next_offset'] = numbers.first;
  projection['requires_programmatic_processing'] = true;
  final floor = jsonEncode(metadata);
  // Metadata shares the same hard remaining budget as content.
  if (floor.length > math.min(4096, ceilingChars)) return null;
  if (decoded['truncated_lines'] == true || floor.length > target) {
    return boundModelToolText(
      floor,
      limit: target,
      reference: decoded['path'] as String,
    );
  }
  String encode(int count) {
    metadata['content'] = lines.take(count).join('\n');
    metadata['next_offset'] = numbers.first + count;
    projection['requires_programmatic_processing'] = count == 0;
    return jsonEncode(metadata);
  }

  var low = 0;
  final sourcePath = decoded['path'] as String;
  final firstBinaryLine = lines.indexWhere(
    (line) => omitModelBinary(line, reference: sourcePath) != line,
  );
  var high = firstBinaryLine < 0 ? lines.length : firstBinaryLine;
  while (low < high) {
    final middle = (low + high + 1) ~/ 2;
    if (encode(middle).length <= target) {
      low = middle;
    } else {
      high = middle - 1;
    }
  }
  if (low == lines.length) {
    if (decoded['truncated'] == true && decoded['next_offset'] is! int) {
      return null;
    }
    // Every native line fits after dropping unknown payload fields; preserve
    // native continuation rather than inventing public truncation.
    metadata['truncated'] = decoded['truncated'];
    if (decoded['truncated_by'] != null) {
      metadata['truncated_by'] = decoded['truncated_by'];
    } else {
      metadata.remove('truncated_by');
    }
    metadata['content'] = lines.join('\n');
    projection['requires_programmatic_processing'] = false;
    if (decoded['truncated'] == true) {
      metadata['next_offset'] = decoded['next_offset'];
    } else {
      metadata.remove('next_offset');
    }
    final encoded = jsonEncode(metadata);
    return encoded.length <= target ? encoded : floor;
  }
  return encode(low);
}
