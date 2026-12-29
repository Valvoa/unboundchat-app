// SPDX-License-Identifier: MIT
import 'dart:collection';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import '../../../core/utils/sensitive_data_redactor.dart';

/// Converts arbitrary trace detail to bounded JSON without credentials.
/// Limits also cover cycles, depth and collection width, not just leaf strings.
final class AgentTraceSanitizer {
  /// Maximum UTF-8 bytes retained in one string, including its omission marker.
  static const maxStringBytes = 64 * 1024;

  /// Maximum text budget for one record's detail tree.
  static const maxDetailBytes = 256 * 1024;

  /// Uses smaller budgets for critical records near the run cap, preserving
  /// small facts while shortening large values with the same privacy rules.
  AgentTraceSanitizer({
    int stringBytes = maxStringBytes,
    int detailBytes = maxDetailBytes,
    List<String> priorityKeys = const [],
  }) : _stringBytes = stringBytes,
       _remaining = detailBytes,
       _priorityKeys = priorityKeys;

  final int _stringBytes;
  final List<String> _priorityKeys;
  final _ancestors = HashSet<Object>.identity();
  int _nodes = 0;
  int _remaining;

  static final _base64 = RegExp(r'[A-Za-z0-9+/_-]{1366,}={0,2}');

  /// Returns a fresh JSON-safe tree. Do not reuse an instance across records.
  Object? sanitize(Object? value, [int depth = 0]) {
    if (++_nodes > 2048 || depth > 12 || _remaining <= 128) {
      return '[trace detail omitted]';
    }
    if (value == null || value is bool || value is int) return value;
    if (value is double && value.isFinite) return value;
    if (value is String) return text(value);
    if (value is DateTime) return value.toUtc().toIso8601String();
    if (value is Enum) return value.name;
    if (value is TypedData && value.lengthInBytes > 1024) {
      return '[binary ${value.lengthInBytes} bytes omitted]';
    }
    if (_ancestors.contains(value)) return '[cyclic value omitted]';
    _ancestors.add(value);
    try {
      if (value is Map) {
        final result = <String, Object?>{};
        // Visit named facts first without copying an unbounded input map.
        final entries = _priorityKeys
            .where((key) => value.containsKey(key))
            .map((key) => MapEntry<Object?, Object?>(key, value[key]))
            .followedBy(
              value.entries
                  .where((entry) => !_priorityKeys.contains(entry.key))
                  .map(
                    (entry) =>
                        MapEntry<Object?, Object?>(entry.key, entry.value),
                  ),
            );
        for (final entry in entries) {
          if (_nodes > 2048 || _remaining <= 128) {
            result['[omitted]'] = '[trace detail omitted]';
            break;
          }
          final key = text(entry.key.toString());
          result[key] =
              SensitiveDataRedactor.isSensitiveKey(entry.key.toString()) &&
                  !_publicCount(entry.key.toString(), entry.value)
              ? '[REDACTED]'
              : sanitize(entry.value, depth + 1);
        }
        return result;
      }
      if (value is Iterable) {
        final result = <Object?>[];
        for (final child in value) {
          if (_nodes > 2048 || _remaining <= 128) {
            result.add('[trace detail omitted]');
            break;
          }
          result.add(sanitize(child, depth + 1));
        }
        return result;
      }
      return text(value.toString());
    } finally {
      _ancestors.remove(value);
    }
  }

  static bool _publicCount(String key, Object? value) =>
      value is num &&
      const {
        'inputTokens',
        'outputTokens',
        'cachedTokens',
        'reasoningTokens',
        'totalTokens',
        'maxTokens',
        'approxInputTokens',
        'tokenCount',
        'tokenLimit',
        'input_tokens',
        'output_tokens',
        'cached_tokens',
        'reasoning_tokens',
        'total_tokens',
        'max_tokens',
      }.contains(key);

  /// Redacts complete tokens before taking a head and tail, so a cut never
  /// removes a credential's identifying prefix while leaving its secret tail.
  String text(String value, {int maxBytes = maxStringBytes}) {
    final originalLength = value.length;
    if (utf8.encode(value).length > 1024 && value.contains('\u0000')) {
      return '[binary ${utf8.encode(value).length} bytes omitted]';
    }
    var clean = value.replaceAllMapped(_base64, (match) {
      final length = match.end - match.start;
      final padding = match[0]!.endsWith('==')
          ? 2
          : match[0]!.endsWith('=')
          ? 1
          : 0;
      final bytes = length * 3 ~/ 4 - padding;
      return bytes > 1024 ? '[binary $bytes bytes omitted]' : match[0]!;
    });
    clean = SensitiveDataRedactor.redactGeneric(clean)!;
    final limit = math.min(math.min(maxBytes, _stringBytes), _remaining);
    if (utf8.encode(clean).length > limit) {
      final marker = '\n[omitted; original length $originalLength chars]\n';
      final available = math.max(0, limit - utf8.encode(marker).length);
      final head = _prefix(clean, available ~/ 2);
      final tail = _prefix(
        String.fromCharCodes(clean.runes.toList().reversed),
        available ~/ 2,
      );
      clean =
          '$head$marker${String.fromCharCodes(tail.runes.toList().reversed)}';
    }
    _remaining -= utf8.encode(clean).length;
    return clean;
  }

  static String _prefix(String value, int maxBytes) {
    var bytes = 0;
    final output = StringBuffer();
    for (final rune in value.runes) {
      final width = rune <= 0x7f
          ? 1
          : rune <= 0x7ff
          ? 2
          : rune <= 0xffff
          ? 3
          : 4;
      if (bytes + width > maxBytes) break;
      output.writeCharCode(rune);
      bytes += width;
    }
    return output.toString();
  }
}
