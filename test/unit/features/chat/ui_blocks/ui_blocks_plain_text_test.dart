// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_blocks_plain_text.dart';

String fence(Map<String, Object?> block) => '```ui\n${jsonEncode(block)}\n```';

void main() {
  final cases = <(Map<String, Object?>, String)>[
    (
      {
        'type': 'table',
        'columns': [
          {'label': 'A|B'},
          {'label': 'N', 'align': 'end'},
        ],
        'rows': [
          ['x|y', 2],
        ],
      },
      'A|B | N\nx|y | 2',
    ),
    (
      {
        'type': 'chart',
        'kind': 'bar',
        'labels': ['Jan', 'Feb'],
        'series': [
          {
            'name': 'One',
            'values': [1, 2],
          },
          {
            'name': 'Two',
            'values': [3, 4],
          },
        ],
        'unit': 'kg',
      },
      'One · Two\nJan: 1 kg · 3 kg\nFeb: 2 kg · 4 kg',
    ),
    (
      {
        'type': 'stats',
        'items': [
          {'label': 'Count', 'value': '12', 'note': 'today'},
        ],
      },
      'Count: 12 (today)',
    ),
    (
      {
        'type': 'compare',
        'items': [
          {
            'name': 'A',
            'subtitle': 'Small',
            'badge': 'Pick',
            'highlights': ['Fast'],
            'pros': ['Light'],
            'cons': ['Cost'],
          },
          {'name': 'B'},
        ],
      },
      'A\nSmall\nPick\n- Fast\nPros:\n- Light\nCons:\n- Cost\nB',
    ),
    (
      {
        'type': 'steps',
        'items': [
          {'title': 'Go', 'detail': 'Walk', 'meta': 'Now'},
          {'title': 'Stop'},
        ],
      },
      '1. Go\n   Walk\n   Now\n2. Stop',
    ),
    (
      {
        'type': 'choices',
        'prompt': 'Pick',
        'options': [
          {'label': 'Yes', 'reply': 'hidden reply'},
          {'label': 'No'},
        ],
      },
      'Pick\n- Yes\n- No',
    ),
    (
      {
        'type': 'form',
        'fields': [
          {
            'id': 'mode',
            'label': 'Mode',
            'kind': 'select',
            'options': ['A', 'B'],
            'default': 'A',
          },
          {'id': 'name', 'label': 'Name', 'kind': 'text'},
        ],
      },
      '- Mode (select, A, B): A\n- Name (text)',
    ),
    (
      {
        'type': 'calc',
        'inputs': [
          {
            'id': 'x',
            'label': 'X',
            'min': 0,
            'max': 10,
            'default': 3,
            'unit': 'kg',
          },
        ],
        'outputs': [
          {'label': 'Twice', 'formula': 'x*2', 'unit': 'kg'},
          {'label': 'Bad', 'formula': 'x/0'},
        ],
      },
      'X: 3 kg (0–10)\nTwice: 6.00 kg\nBad: —',
    ),
  ];
  for (final (block, expected) in cases) {
    for (final style in UiPlainTextStyle.values) {
      test(
        '${block['type']} ${style.name} includes saved title and values',
        () {
          final body =
              block['type'] == 'table' && style == UiPlainTextStyle.markdown
              ? '| A\\|B | N |\n| --- | ---: |\n| x\\|y | 2 |'
              : expected;
          final title = style == UiPlainTextStyle.markdown
              ? '**Title**'
              : 'Title';
          expect(
            uiBlocksToPlainText(
              fence({...block, 'title': 'Title'}),
              style: style,
            ),
            '$title\n$body',
          );
        },
      );
    }
  }
  test('invalid fences retain exact markers, spacing and line endings', () {
    for (final source in [
      '```ui\n{\n```',
      '  ~~~~ UI\r\n{}\r\n  ~~~~~  \r\n',
      '```ui\n```',
    ]) {
      for (final style in UiPlainTextStyle.values) {
        expect(uiBlocksToPlainText(source, style: style), source);
      }
    }
  });
  test('pending tail is dropped, including a bare opener', () {
    expect(
      uiBlocksToPlainText('Before\n```ui\n{"type":', isStreaming: true),
      'Before\n',
    );
    expect(uiBlocksToPlainText('```ui', isStreaming: true), '');
  });
  test('terminal unfinished fences survive Copy but stay out of previews', () {
    for (final tail in ['```ui', '  ~~~~ UI\r\n{"type":', '```recipe\n{']) {
      for (final style in UiPlainTextStyle.values) {
        expect(uiBlocksToPlainText(tail, style: style), tail);
        final prefix = '${fence(cases[2].$1)}\r\nBefore\n';
        expect(
          uiBlocksToPlainText('$prefix$tail', style: style),
          '${cases[2].$2}\r\nBefore\n$tail',
        );
      }
      expect(uiBlocksToPlainText(tail, preview: true), '');
      expect(uiBlocksToPlainText(tail, omitInvalid: true), '');
    }
  });
  test('fast path returns the same instance and shields code examples', () {
    for (final text in [
      'ordinary **words**',
      '```dart\nprint(1);\n```',
      '````markdown\n```ui\n{}\n```\n````',
    ]) {
      expect(identical(uiBlocksToPlainText(text), text), isTrue);
    }
  });
  test('mixed text order and invalid source stay intact', () {
    final stats = fence(cases[2].$1);
    expect(
      uiBlocksToPlainText(
        'Before\n$stats\nMiddle\n```ui\n{}\n```\n$stats\nAfter',
      ),
      'Before\nCount: 12 (today)\nMiddle\n```ui\n{}\n```\nCount: 12 (today)\nAfter',
    );
  });
  test('comparison labels can be localized', () {
    final result = uiBlocksToPlainText(
      fence(cases[3].$1),
      prosLabel: 'Za',
      consLabel: 'Protiv',
    );
    expect(result, contains('Za:\n- Light\nProtiv:\n- Cost'));
  });
}
