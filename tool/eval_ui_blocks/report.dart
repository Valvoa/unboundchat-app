// SPDX-License-Identifier: MIT
import 'analyzer.dart';
import 'client.dart';
import 'expectations.dart';

Map<String, dynamic> buildReport(List<Map<String, dynamic>> records) {
  final details = <Map<String, dynamic>>[];
  final grouped = <String, List<Map<String, dynamic>>>{};
  for (final record in records) {
    final prompt = EvalPrompt.fromJson(
      record['prompt'] as Map<String, dynamic>,
    );
    final response = record['response'];
    final content = response is Map<String, dynamic>
        ? responseText(response)
        : null;
    if (record['outcome'] == 'ok' && content == null) {
      throw const FormatException(
        'Saved successful response has no assistant content',
      );
    }
    // A retried HTTP response can also return usage. Count each once.
    final attempts = record['attempts'];
    final returned = attempts is List && attempts.isNotEmpty
        ? attempts
              .whereType<Map>()
              .map((a) => a['response'])
              .whereType<Map>()
              .toList()
        : response is Map
        ? [response]
        : <Map>[];
    final usage = <String, num>{};
    final costs = <num>[];
    for (final returnedResponse in returned) {
      final returnedUsage = returnedResponse['usage'];
      if (returnedUsage is Map) {
        for (final key in [
          'prompt_tokens',
          'completion_tokens',
          'total_tokens',
        ]) {
          final amount = returnedUsage[key];
          if (amount is num && amount.isFinite && amount >= 0) {
            usage.update(key, (n) => n + amount, ifAbsent: () => amount);
          }
        }
      }
      final cost = returnedUsage is Map && returnedUsage['cost'] is num
          ? returnedUsage['cost']
          : returnedResponse['cost'];
      if (cost is num && cost.isFinite && cost >= 0) costs.add(cost);
    }
    final cost = costs.isEmpty ? null : costs.reduce((a, b) => a + b);
    final detail = <String, dynamic>{
      'model': record['model'],
      'promptId': prompt.id,
      'lang': prompt.lang,
      'expect': prompt.expect,
      if (record['expectation'] != null) 'expectation': record['expectation'],
      'repeat': record['repeat'] ?? 1,
      'outcome': record['outcome'],
      ...finishReasons(response is Map<String, dynamic> ? response : {}),
      'latencyMs': record['latencyMs'],
      'cost': cost,
      'usage': usage,
      if (record['error'] != null) 'error': record['error'],
      if (record['outcome'] == 'ok')
        'analysis': analyzeResponse(
          content!,
          prompt,
          expectation: record['expectation'] == null
              ? null
              : EvalExpectation.fromJson(record['expectation']),
        ),
    };
    details.add(detail);
    grouped.putIfAbsent(record['model'] as String, () => []).add(detail);
  }
  final modelNames = grouped.keys.toList()..sort();
  details.sort(
    (a, b) => '${a['model']}/${a['promptId']}/${a['repeat']}'.compareTo(
      '${b['model']}/${b['promptId']}/${b['repeat']}',
    ),
  );
  return {
    'schemaVersion': 1,
    ...guidanceMetadata(records),
    'registeredTypes': registeredTypes.toList()..sort(),
    'definitions': {
      'blockPercentages':
          'valid/invalid/alias use closed native fences as denominator; json-fence uses closed native plus block-shaped json fences',
      'replyPercentages':
          'under-use/wrong-type use successful expected-block replies; over-use uses successful no-block replies; prose uses all successful replies',
      'underUse': 'expected a block but no valid rendered block',
      'wrongType': 'valid rendered blocks exist but none has an expected type',
      'overUse':
          'a native block attempt or block-shaped json fence on a no-block prompt, including unfinished native fences',
      'prose':
          'outside all fenced code: a letter-containing sentence ending in . ! ? or at least three words; headings and table rows excluded; list markers stripped',
      'language':
          'ru/en script proxy in text outside fences, URLs and inline code; >=12 letters and >=60% Russian Cyrillic/ASCII Latin; otherwise unknown; mismatch uses detected replies only, with checked/unknown counts exposed',
      'accuracy':
          'case-sensitive exact substrings in the complete reply, including decoded JSON strings; only successful replies with mustContain/mustNotContain checks; no general factual verification',
      'truncated':
          'length/max_tokens/max_output_tokens in finish_reason or native_finish_reason; successful replies with either reason known only; missing reasons are unknown',
      'latency':
          'end-to-end call time including retries and backoff; available calls only',
      'cost':
          'sum of returned USD costs; null is unknown, never zero; timed-out calls may still cost money',
    },
    'models': [
      for (final model in modelNames) summarize(model, grouped[model]!),
    ],
    'responses': details,
  };
}

Map<String, dynamic> summarize(String model, List<Map<String, dynamic>> rows) {
  final ok = rows.where((row) => row['outcome'] == 'ok').toList();
  final analyses = ok
      .map((row) => row['analysis'] as Map<String, dynamic>)
      .toList();
  final expected = ok.where((row) => (row['expect'] as List).isNotEmpty).length;
  final plain = ok.length - expected;
  int sum(String key) =>
      analyses.fold(0, (total, a) => total + (a[key] as int));
  int flags(String key) => analyses.where((a) => a[key] == true).length;
  double? pct(int numerator, int denominator) =>
      denominator == 0 ? null : numerator * 100 / denominator;
  final valid = sum('validBlocks');
  final invalid = sum('invalidBlocks');
  final native = valid + invalid;
  final json = sum('jsonFenceBlocks');
  final latency = rows.map((r) => r['latencyMs']).whereType<num>().toList();
  final costs = rows.map((r) => r['cost']).whereType<num>().toList();
  final validByType = <String, int>{};
  final invalidByReason = <String, int>{};
  for (final a in analyses) {
    for (final entry in (a['validByType'] as Map<String, int>).entries) {
      validByType.update(
        entry.key,
        (n) => n + entry.value,
        ifAbsent: () => entry.value,
      );
    }
    for (final entry in (a['invalidByReason'] as Map<String, int>).entries) {
      invalidByReason.update(
        entry.key,
        (n) => n + entry.value,
        ifAbsent: () => entry.value,
      );
    }
  }
  final tokenUsage = <String, num>{};
  for (final row in rows) {
    final usage = row['usage'];
    if (usage is! Map) continue;
    for (final key in ['prompt_tokens', 'completion_tokens', 'total_tokens']) {
      if (usage[key] is num) {
        tokenUsage.update(
          key,
          (n) => n + (usage[key] as num),
          ifAbsent: () => usage[key] as num,
        );
      }
    }
  }
  return {
    'model': model,
    'calls': rows.length,
    'successful': ok.length,
    'failed': rows.where((r) => r['outcome'] == 'failed').length,
    'timedOut': rows.where((r) => r['outcome'] == 'timedOut').length,
    'expectedReplies': expected,
    'plainReplies': plain,
    'validBlocks': valid,
    'invalidBlocks': invalid,
    'nativeFences': native,
    'validByType': validByType,
    'invalidByReason': invalidByReason,
    'validPct': pct(valid, native),
    'invalidPct': pct(invalid, native),
    'aliasPct': pct(sum('aliasBlocks'), native),
    'jsonFencePct': pct(json, native + json),
    'underUsePct': pct(flags('underUse'), expected),
    'overUsePct': pct(flags('overUse'), plain),
    'wrongTypePct': pct(flags('wrongType'), expected),
    'prosePct': pct(flags('prose'), ok.length),
    'languageCheckedReplies': analyses
        .where((a) => a['languageMismatch'] is bool)
        .length,
    'languageUnknownReplies': analyses
        .where(
          (a) => a['languageExpected'] != null && a['languageMismatch'] == null,
        )
        .length,
    'languageMismatchPct': pct(
      flags('languageMismatch'),
      analyses.where((a) => a['languageMismatch'] is bool).length,
    ),
    'accuracyCheckedReplies': analyses
        .where((a) => a['accuracyFail'] is bool)
        .length,
    'accuracyFailPct': pct(
      flags('accuracyFail'),
      analyses.where((a) => a['accuracyFail'] is bool).length,
    ),
    'unclosedFences': sum('unclosedFences'),
    'truncatedReplies': ok.where(isTruncated).length,
    'finishReasonKnownReplies': ok
        .where(
          (r) =>
              r['finishReason'] is String || r['nativeFinishReason'] is String,
        )
        .length,
    'truncatedPct': pct(
      ok.where(isTruncated).length,
      ok
          .where(
            (r) =>
                r['finishReason'] is String ||
                r['nativeFinishReason'] is String,
          )
          .length,
    ),
    'averageLatencyMs': latency.isEmpty
        ? null
        : latency.reduce((a, b) => a + b) / latency.length,
    'knownCostUsd': costs.isEmpty ? null : costs.reduce((a, b) => a + b),
    'costKnownCalls': costs.length,
    'tokenUsage': tokenUsage,
  };
}

String markdownReport(Map<String, dynamic> report) {
  final buffer = StringBuffer('# UI block evaluation\n\n')
    ..writeln(
      'Mode: ${report['mode']}. Guidance characters: ${report['guidanceChars'] ?? 'unknown/mixed'}.',
    )
    ..writeln(
      'Saved guidance character counts: ${report['savedGuidanceChars']}.\n',
    )
    ..writeln(
      'Percentages use the denominators below. “—” means no samples or unknown. '
      'Failed calls and timeouts are excluded from reply scores.\n',
    )
    ..writeln(
      '| Model | OK/calls | Failed/timeout | Valid % | Invalid % | Alias % | JSON-fence % | Under-use % | Over-use % | Wrong type % | Prose % | Truncated % | Unclosed fences | Accuracy fail % | Language mismatch % | Avg s | Known cost USD (calls) |',
    )
    ..writeln(
      '|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|',
    );
  String number(Object? value, [int digits = 1]) =>
      value is num ? value.toStringAsFixed(digits) : '—';
  for (final model in report['models'] as List) {
    final r = model as Map<String, dynamic>;
    buffer.writeln(
      '| ${cell(r['model'])} | ${r['successful']}/${r['calls']} | '
      '${r['failed']}/${r['timedOut']} | ${number(r['validPct'])} | '
      '${number(r['invalidPct'])} | ${number(r['aliasPct'])} | '
      '${number(r['jsonFencePct'])} | ${number(r['underUsePct'])} | '
      '${number(r['overUsePct'])} | ${number(r['wrongTypePct'])} | '
      '${number(r['prosePct'])} | ${number(r['truncatedPct'])} | ${r['unclosedFences']} | ${number(r['accuracyFailPct'])} | ${number(r['languageMismatchPct'])} | ${number(r['averageLatencyMs'] == null ? null : (r['averageLatencyMs'] as num) / 1000)} | '
      '${number(r['knownCostUsd'], 6)} (${r['costKnownCalls']}/${r['calls']}) |',
    );
  }
  buffer.writeln('\n## How scores work\n');
  for (final entry in (report['definitions'] as Map).entries) {
    buffer.writeln('- **${entry.key}:** ${entry.value}');
  }
  buffer.writeln('\n## Per-model counts\n');
  for (final model in report['models'] as List) {
    buffer.writeln(
      '- **${cell(model['model'])}**: valid types ${cell(model['validByType'])}; '
      'invalid reasons ${cell(model['invalidByReason'])}; '
      'unclosed fences ${model['unclosedFences']}; accuracy checked ${model['accuracyCheckedReplies']}; language checked/unknown ${model['languageCheckedReplies']}/${model['languageUnknownReplies']}; finish reasons known ${model['finishReasonKnownReplies']}; tokens ${cell(model['tokenUsage'])}.',
    );
  }
  buffer.writeln('\n## Per-prompt details\n');
  final groups = <String, List<Map<String, dynamic>>>{};
  for (final row
      in (report['responses'] as List).cast<Map<String, dynamic>>()) {
    groups
        .putIfAbsent('${row['model']} / ${row['promptId']}', () => [])
        .add(row);
  }
  for (final entry in groups.entries) {
    buffer.writeln('### ${cell(entry.key)}\n');
    buffer.writeln('Expected: ${cell(entry.value.first['expect'])}.\n');
    if (entry.value.first['expectation'] != null) {
      buffer.writeln(
        'Exact/language checks: ${cell(entry.value.first['expectation'])}.\n',
      );
    }
    final failures = <String, int>{};
    for (final row in entry.value) {
      final a = row['analysis'] as Map<String, dynamic>?;
      buffer.writeln(
        '- Run ${row['repeat']}: ${row['outcome']}; '
        'finish ${cell(row['finishReason'])}; native finish ${cell(row['nativeFinishReason'])}; '
        '${row['latencyMs'] ?? 'unknown'} ms; cost ${number(row['cost'], 6)}; '
        '${a == null ? cell(row['error']) : 'valid ${cell(a['validByType'])}; '
                  'invalid ${cell(a['invalidByReason'])}; alias ${a['aliasBlocks']}; '
                  'json ${a['jsonFenceBlocks']}; unclosed ${a['unclosedFences']}; '
                  'under ${a['underUse']}; over ${a['overUse']}; wrong ${a['wrongType']}; '
                  'prose ${a['prose']}; language ${a['languageDetected']}/${a['languageExpected']}; accuracy fail ${a['accuracyFail']}; missing ${cell(a['missingExpected'])}; forbidden ${cell(a['forbiddenFound'])}'}.',
      );
      if (a != null) {
        for (final failure in a['failures'] as List) {
          final snippet = '${failure['kind']}: ${failure['snippet']}';
          failures.update(snippet, (n) => n + 1, ifAbsent: () => 1);
        }
      }
    }
    final common = failures.entries.toList()
      ..sort((a, b) {
        final count = b.value.compareTo(a.value);
        return count == 0 ? a.key.compareTo(b.key) : count;
      });
    if (common.isNotEmpty) {
      buffer.writeln('\nMost common failure snippets (up to 3):\n');
    }
    for (final failure in common.take(3)) {
      buffer.writeln('- ${failure.value}× ${cell(failure.key)}');
    }
    buffer.writeln();
  }
  return buffer.toString();
}

String cell(Object? value) => '$value'
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('|', '&#124;')
    .replaceAll('`', '&#96;')
    .replaceAll('\n', ' ');
