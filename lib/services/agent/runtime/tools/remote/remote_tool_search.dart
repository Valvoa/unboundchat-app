// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:math';

List<String> _tokens(String text) => RegExp(
  '[a-z0-9]+',
).allMatches(text.toLowerCase()).map((match) => match.group(0)!).toList();

/// Ranks a frozen remote catalogue with Hermes' rarest-word and BM25 rules.
///
/// The device has no Snowball stemmer dependency, so words are compared as
/// written. Everything else follows `tools/tool_search_catalog.py`.
List<String> searchRemoteTools(
  Map<String, Map<String, String>> catalog,
  String query, {
  int limit = 5,
}) {
  final queryTokens = _tokens(query);
  if (queryTokens.isEmpty || catalog.isEmpty || limit <= 0) return const [];
  final documents = <String, List<String>>{};
  for (final entry in catalog.entries) {
    final schema = jsonDecode(entry.value['schema']!) as Map;
    final function = schema['function'] as Map;
    final parameters = function['parameters'] as Map?;
    final properties = parameters?['properties'] as Map?;
    documents[entry.key] = _tokens(
      [
        entry.key.replaceFirst(RegExp('^mcp__'), '').replaceAll('_', ' '),
        entry.value['serverId'] ?? '',
        function['description']?.toString() ?? '',
        if (properties != null) properties.keys.join(' '),
      ].join(' '),
    );
  }
  final frequency = <String, int>{};
  for (final document in documents.values) {
    for (final token in document.toSet()) {
      frequency[token] = (frequency[token] ?? 0) + 1;
    }
  }
  final total = documents.length;
  double idf(String token) => log(
    1 +
        (total - (frequency[token] ?? 0) + 0.5) /
            ((frequency[token] ?? 0) + 0.5),
  );
  final answerable = queryTokens
      .toSet()
      .where((word) => (frequency[word] ?? 0) > 0)
      .toSet();
  if (answerable.isEmpty) return const [];
  final gate = answerable.reduce((a, b) => idf(a) >= idf(b) ? a : b);
  final requiredCoverage = answerable.length < 4
      ? 1
      : (answerable.length / 2).ceil();
  final averageLength =
      documents.values.fold<int>(0, (sum, doc) => sum + doc.length) / total;
  final exact = query.trim().toLowerCase();
  final scored = <(String, double)>[];
  for (final entry in documents.entries) {
    final document = entry.value;
    final tokenSet = document.toSet();
    if (entry.key.toLowerCase() != exact &&
        (!tokenSet.contains(gate) ||
            answerable.where(tokenSet.contains).length < requiredCoverage)) {
      continue;
    }
    final counts = <String, int>{};
    for (final token in document) {
      counts[token] = (counts[token] ?? 0) + 1;
    }
    var score = 0.0;
    for (final token in queryTokens) {
      final termCount = counts[token] ?? 0;
      if (termCount == 0) continue;
      score +=
          idf(token) *
          termCount *
          2.5 /
          (termCount +
              1.5 * (0.25 + 0.75 * document.length / max(averageLength, 1)));
    }
    scored.add((
      entry.key,
      entry.key.toLowerCase() == exact ? double.infinity : score,
    ));
  }
  scored.sort((a, b) {
    final byScore = b.$2.compareTo(a.$2);
    return byScore == 0 ? a.$1.compareTo(b.$1) : byScore;
  });
  return [for (final item in scored.take(limit)) item.$1];
}
