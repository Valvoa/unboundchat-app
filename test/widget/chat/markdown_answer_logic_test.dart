// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/material.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/syntax_chroma.dart';
import 'package:gpt_markdown/gpt_markdown.dart';
import 'package:unboundchat/features/chat/presentation/widgets/markdown_answer_table.dart';
import 'package:unboundchat/features/chat/presentation/widgets/markdown_code_highlight.dart';
import 'package:unboundchat/features/chat/presentation/widgets/markdown_raw_source.dart';
import 'package:unboundchat/core/utils/utf16_sanitizer.dart';

void main() {
  test(
    'exception identifiers use the type ink without colouring strings',
    () async {
      const raw = 'raise ValueError("ValueError is a name")';
      final tokens = await CodeHighlightCache().highlight(raw, 'python');
      expect(tokens.map((token) => token.text).join(), raw);
      final chroma = AppChroma.from(
        brightness: Brightness.light,
        seed: AccentPresets.defaultSeed,
      );
      final exception = tokens.firstWhere(
        (token) => token.text.contains('ValueError') && token.scope != 'string',
      );
      expect(
        chroma.syntaxStyle(exception.scope, token: exception.text).color,
        chroma.syntaxType,
      );
      expect(
        tokens.any(
          (token) =>
              token.text.contains('ValueError is a name') &&
              token.scope == 'string',
        ),
        isTrue,
      );
    },
  );

  test('table source keeps long cell data out of layout-only soft breaks', () {
    final raw = '| Name |\n|---|\n| ${'x' * 600} |';
    final prepared = Utf16Sanitizer.prepareForTextLayout(raw);
    expect(prepared, contains('\u200b'));
    expect(prepareRawAnswerMarkdown(raw), raw);
  });

  test('layout-only breaks never enter a parsed code fence or its copy', () {
    final raw = '```python\n${'x' * 600}\n```';
    final prepared = Utf16Sanitizer.prepareForTextLayout(raw);
    expect(prepared, contains('\u200b'));
    expect(prepareRawAnswerMarkdown(raw), raw);
  });

  test('numeric columns accept amounts, decimals, percentages and gaps', () {
    for (final values in [
      ['€15', '€42', '€9'],
      ['€15', '€42', 'Free', '€18'],
      ['1,234.5', '-2', ''],
      ['25%', '—', '10%'],
    ]) {
      expect(markdownNumericColumn(values), isTrue, reason: '$values');
    }
    for (final values in [
      <String>[],
      ['', '—'],
      ['2 hours', '1 day'],
      ['Name', '42'],
      ['2026-10-17'],
    ]) {
      expect(markdownNumericColumn(values), isFalse, reason: '$values');
    }
  });

  test('CSV copies all rows, escapes commas, quotes and line breaks', () {
    final rows = [
      CustomTableRow(
        isHeader: true,
        fields: [
          CustomTableField(data: ' Place '),
          CustomTableField(data: 'Cost'),
        ],
      ),
      CustomTableRow(
        fields: [
          CustomTableField(data: '**Old town**'),
          CustomTableField(data: '€15'),
        ],
      ),
      CustomTableRow(
        fields: [
          CustomTableField(data: 'Park, "north"\nGate'),
          CustomTableField(data: ''),
        ],
      ),
    ];
    expect(
      markdownTableCsv(rows),
      'Place,Cost\r\nOld town,€15\r\n"Park, ""north""\nGate",',
    );
  });

  test('cache keys include exact code and a normalized language', () {
    final cache = CodeHighlightCache();
    expect(
      cache.keyFor('print(1)', 'py'),
      cache.keyFor('print(1)', ' Python '),
    );
    expect(
      cache.keyFor('print(1)', 'python'),
      isNot(cache.keyFor('print(2)', 'python')),
    );
    expect(
      cache.keyFor('print(1)', 'python'),
      isNot(cache.keyFor('print(1)', 'dart')),
    );
  });

  test(
    'unknown and empty languages preserve the entire plain source',
    () async {
      for (final language in ['', 'no-such-language']) {
        final tokens = await CodeHighlightCache().highlight(
          'hello\n"world" € 🚀',
          language,
        );
        expect(tokens, [(text: 'hello\n"world" € 🚀', scope: null)]);
      }
    },
  );

  test(
    'closed code is parsed once, preserving raw text across tokens',
    () async {
      final cache = CodeHighlightCache(capacity: 1);
      const code = 'def greet():\n    # hello\n    return "world"';
      final first = cache.highlight(code, 'python');
      expect(identical(first, cache.highlight(code, 'py')), isTrue);
      final tokens = await first;
      expect(tokens.map((t) => t.text).join(), code);
      expect(tokens.any((t) => t.scope == 'keyword'), isTrue);
      expect(tokens.any((t) => t.scope == 'string'), isTrue);
      expect(tokens.any((t) => t.scope == 'comment'), isTrue);
      await cache.highlight('{}', 'json');
      expect(identical(first, cache.highlight(code, 'python')), isFalse);
    },
  );
  test('every supported grammar colours and preserves valid source', () async {
    const examples = {
      'python': 'def value():\n    return 42',
      'js': 'const value = 42;',
      'ts': 'const value: number = 42;',
      'dart': 'final value = 42;',
      'kotlin': 'val value = 42',
      'swift': 'let value = 42',
      'java': 'class Value { int count = 42; }',
      'c': 'int main() { return 42; }',
      'cpp': 'int value = 42;',
      'go': 'package main\nfunc main() { count := 42 }',
      'rust': 'fn main() { let value = 42; }',
      'sql': 'SELECT 42 AS value;',
      'json': '{"value": 42}',
      'yaml': 'value: 42',
      'bash': 'if true; then echo hello; fi',
      'shell': 'if true; then echo hello; fi',
      'html': '<div class="value">Hello</div>',
      'css': '.value { color: red; }',
      'markdown': '# Title\n\n**bold**',
    };
    for (final example in examples.entries) {
      final tokens = await CodeHighlightCache().highlight(
        example.value,
        example.key,
      );
      expect(
        tokens.map((t) => t.text).join(),
        example.value,
        reason: example.key,
      );
      expect(
        tokens.any((token) => token.scope != null),
        isTrue,
        reason: example.key,
      );
    }
  });
}
