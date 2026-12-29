// SPDX-License-Identifier: MIT
/// Optional exact checks; these flag lost supplied facts, not general truth.
class EvalExpectation {
  const EvalExpectation({
    this.mustContain = const [],
    this.mustNotContain = const [],
    this.language,
  });

  factory EvalExpectation.fromJson(Object? value) {
    if (value is! Map<String, dynamic> ||
        value.keys.any(
          (key) => !{'mustContain', 'mustNotContain', 'language'}.contains(key),
        )) {
      throw const FormatException('Invalid expectation object');
    }
    List<String> strings(String key) {
      final items = value[key] ?? const <String>[];
      if (items is! List ||
          items.any((s) => s is! String || s.trim().isEmpty)) {
        throw const FormatException('Expectation strings must be nonempty');
      }
      return items.cast<String>();
    }

    final language = value['language'];
    if (language != null && !{'ru', 'en'}.contains(language)) {
      throw const FormatException('Language heuristic supports ru and en only');
    }
    return EvalExpectation(
      mustContain: strings('mustContain'),
      mustNotContain: strings('mustNotContain'),
      language: language as String?,
    );
  }

  final List<String> mustContain;
  final List<String> mustNotContain;
  final String? language;
  bool get checksAccuracy =>
      mustContain.isNotEmpty || mustNotContain.isNotEmpty;

  Map<String, dynamic> toJson() => {
    'mustContain': mustContain,
    'mustNotContain': mustNotContain,
    if (language != null) 'language': language,
  };
}

Map<String, EvalExpectation> parseExpectations(Object? value) {
  if (value is! Map<String, dynamic>) {
    throw const FormatException('Expectations must be keyed by prompt id');
  }
  return value.map((id, item) => MapEntry(id, EvalExpectation.fromJson(item)));
}
