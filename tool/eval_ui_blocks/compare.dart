// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

/// Deltas are B minus A. Missing data stays unknown, including older metrics.
Future<String> compareDirectories(String a, String b) async {
  Future<Map<String, dynamic>> read(String path) async {
    final value = jsonDecode(await File('$path/report.json').readAsString());
    if (value is! Map<String, dynamic> || value['models'] is! List) {
      throw const FormatException('Expected a finished report.json');
    }
    return value;
  }

  final before = await read(a);
  final after = await read(b);
  Map<String, Map<String, dynamic>> models(Map<String, dynamic> report) {
    final result = <String, Map<String, dynamic>>{};
    for (final item in report['models'] as List) {
      if (item is! Map<String, dynamic> ||
          item['model'] is! String ||
          result.containsKey(item['model'])) {
        throw const FormatException('Invalid or duplicate report model');
      }
      result[item['model'] as String] = item;
    }
    return result;
  }

  final left = models(before);
  final right = models(after);
  final names = {...left.keys, ...right.keys}.toList()..sort();
  final out = StringBuffer('# Evaluation comparison (B − A)\n\n')
    ..writeln(
      'Mode A: ${escape(before['mode'] ?? 'unknown')}; '
      'mode B: ${escape(after['mode'] ?? 'unknown')}.\n',
    )
    ..writeln('Percent deltas are percentage points. Missing values are —.\n');
  String number(Object? value) {
    if (value is! num || !value.isFinite) return '—';
    final rounded = value.toStringAsFixed(6);
    if (rounded == '-0.000000') return '0';
    return rounded.replaceFirst(RegExp(r'\.?0+$'), '');
  }

  for (final name in names) {
    final l = flattenMetrics(left[name] ?? {});
    final r = flattenMetrics(right[name] ?? {});
    l['guidanceChars'] = before['guidanceChars'];
    r['guidanceChars'] = after['guidanceChars'];
    final keys = {...l.keys, ...r.keys}.toList()..sort();
    out.writeln('## ${escape(name)}\n');
    out.writeln('| Metric | A | B | Δ B−A |');
    out.writeln('|---|---:|---:|---:|');
    for (final key in keys) {
      final av = l[key];
      final bv = r[key];
      final delta = av is num && bv is num ? bv - av : null;
      final sign = delta != null && delta > 0 && number(delta) != '0'
          ? '+'
          : '';
      out.writeln(
        '| ${escape(key)} | ${number(av)} | ${number(bv)} | '
        '$sign${number(delta)} |',
      );
    }
    out.writeln();
  }
  return out.toString();
}

Map<String, Object?> flattenMetrics(Map<String, dynamic> model) {
  final metrics = <String, Object?>{};
  void visit(String path, Object? value) {
    if (value is Map) {
      for (final entry in value.entries) {
        visit(
          path.isEmpty ? '${entry.key}' : '$path.${entry.key}',
          entry.value,
        );
      }
    } else if (value == null || value is num) {
      metrics[path] = value;
    }
  }

  visit('', model);
  return metrics;
}

String escape(Object? value) => '$value'
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('|', '&#124;')
    .replaceAll('`', '&#96;')
    .replaceAll('\n', ' ');
