// SPDX-License-Identifier: MIT
import 'dart:convert';

/// A bounded, readable activity excerpt of a model-visible tool result.
String runtimeToolResultPreview(String raw, {required int maxChars}) {
  var trimmed = raw.trim();
  if (trimmed.startsWith('<untrusted_tool_result ')) {
    final start = trimmed.indexOf('\n\n');
    final end = trimmed.lastIndexOf('</untrusted_tool_result>');
    if (start >= 0 && end > start) {
      trimmed = trimmed.substring(start + 2, end).trim();
    }
  }
  var result = trimmed;
  if (trimmed.startsWith('{') || trimmed.startsWith('[')) {
    try {
      final decoded = jsonDecode(trimmed);
      result = const JsonEncoder.withIndent('  ').convert(decoded);
      if (decoded is Map && decoded['results'] is List) {
        // Summarize every URL before content. One long success must not bury
        // the failed pages that explain a batch's failed status.
        final pages = (decoded['results'] as List).whereType<Map>().take(5);
        final summaries = <String>[];
        for (final page in pages) {
          summaries.add(
            [
              '[${_clip('${page['status'] ?? (page['error'] == null ? 'ok' : 'error')}', 32)}] '
                  '${_clip('${page['url'] ?? ''}', 100)}',
              if (page['error'] != null)
                'error: ${_clip('${page['error']}', 100)}',
              if (page['fallback'] != null)
                'fallback: ${_clip('${page['fallback']}', 60)}',
            ].join('\n'),
          );
        }
        if (summaries.isNotEmpty) {
          result = '${summaries.join('\n\n')}\n\n$result';
        }
      }
      // log-hygiene: ignore non-JSON results are shown verbatim below
    } on FormatException {
      result = trimmed;
    }
  }
  return _clip(result, maxChars);
}

String _clip(String text, int limit) =>
    text.length <= limit ? text : '${text.substring(0, limit)}…';
