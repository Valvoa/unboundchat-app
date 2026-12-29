// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_state.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_blocks_plain_text.dart';

import '../../../../fixtures/media_blocks.dart';

UiBlock parse(String type, Map<String, dynamic> fields) =>
    parseUiBlock(jsonEncode({'type': type, ...fields}));

void main() {
  for (final spec in [
    ('checklist', 'items', 40, {'text': 'Hat'}),
    ('faq', 'items', 12, {'q': 'Where?', 'a': 'Here'}),
    ('tabs', 'tabs', 5, {'label': 'Budget', 'content': 'Picnic'}),
    ('recipe', 'ingredients', 40, {'qty': 1, 'name': 'egg'}),
    ('links', 'items', 8, {'title': 'Source', 'url': 'https://example.org/'}),
    ('gallery', 'images', 12, {'url': 'https://example.org/a.png'}),
  ]) {
    test(
      '${spec.$1} accepts exact cap and rejects overflow and wrong members',
      () {
        final fields = {
          ...mediaExamples[spec.$1]!,
          spec.$2: List.filled(spec.$3, spec.$4),
        }..remove('groups');
        expect(parse(spec.$1, fields), isNot(isA<UiBlockInvalid>()));
        expect(
          parse(spec.$1, {
            ...fields,
            spec.$2: List.filled(spec.$3 + 1, spec.$4),
          }),
          isA<UiBlockInvalid>(),
        );
        expect(
          parse(spec.$1, {
            ...fields,
            spec.$2: [false, false],
          }),
          isA<UiBlockInvalid>(),
        );
        expect(
          parse(spec.$1, {...fields, spec.$2: 'wrong'}),
          isA<UiBlockInvalid>(),
        );
      },
    );
  }

  test(
    'checklist bounds apply across groups and flat checked defaults survive fallback',
    () {
      expect(
        parse('checklist', {
          'groups': List.generate(
            2,
            (i) => {
              'items': List.filled(21, {'text': 'Hat'}),
            },
          ),
        }),
        isA<UiBlockInvalid>(),
      );
      expect(
        parse('checklist', {'groups': [], 'items': []}),
        isA<UiBlockInvalid>(),
      );
      final source = jsonEncode({
        'type': 'checklist',
        'items': [
          {'text': 'Hat', 'checked': true},
        ],
      });
      expect(uiBlocksToPlainText('```ui\n$source\n```'), '- [x] Hat');
    },
  );

  test('tabs reject long content rather than silently changing an answer', () {
    final fields = {
      ...mediaExamples['tabs']!,
      'tabs': [
        {'label': 'A', 'content': 'x' * 800},
        {'label': 'B', 'content': 'x'},
      ],
    };
    expect(parse('tabs', fields), isNot(isA<UiBlockInvalid>()));
    (fields['tabs'] as List).first['content'] = 'x' * 801;
    expect(parse('tabs', fields), isA<UiBlockInvalid>());
    expect(
      parse('tabs', {
        'tabs': [
          {'label': 'A', 'content': 'x'},
        ],
      }),
      isA<UiBlockInvalid>(),
    );
  });

  test(
    'recipe scaling uses source amounts, fractions, countables and text',
    () {
      final recipe = parse('recipe', mediaExamples['recipe']!) as UiRecipeBlock;
      expect(recipe.ingredients[0].scaledQuantity(2, 4), '~2');
      expect(recipe.ingredients[0].scaledQuantity(4, 4), '3');
      expect(
        const UiIngredient(
          qty: 3,
          unit: 'eggs',
          name: 'large eggs',
        ).scaledQuantity(2, 4),
        '~2',
      );
      expect(recipe.ingredients[1].scaledQuantity(2, 4), '¼');
      expect(recipe.ingredients[1].scaledQuantity(4, 4), '½');
      expect(recipe.ingredients[1].scaledQuantity(6, 4), '¾');
      expect(recipe.ingredients[2].scaledQuantity(9, 4), 'to taste');
      expect(
        const UiIngredient(
          qty: '1.5',
          unit: 'kg',
          name: 'potato',
        ).scaledQuantity(8, 4),
        '3',
      );
      expect(
        const UiIngredient(
          qty: 200,
          unit: 'g',
          name: 'potato',
        ).scaledQuantity(3, 4),
        '150',
      );
      expect(
        const UiIngredient(
          qty: 0.01,
          unit: 'g',
          name: 'spice',
        ).scaledQuantity(1, 4),
        '0.0025',
      );
      for (final servings in [0, 101, 2.5, '4']) {
        expect(
          parse('recipe', {...mediaExamples['recipe']!, 'servings': servings}),
          isA<UiBlockInvalid>(),
        );
      }
      for (final qty in [-1, 'NaN', true]) {
        expect(
          parse('recipe', {
            ...mediaExamples['recipe']!,
            'ingredients': [
              {'qty': qty, 'name': 'eggs'},
            ],
          }),
          isA<UiBlockInvalid>(),
        );
      }
    },
  );

  test(
    'state keeps only valid controls and does not replace defaults on an absent draft',
    () {
      for (final type in ['checklist', 'faq', 'tabs', 'recipe']) {
        final block = parse(type, mediaExamples[type]!);
        expect(UiBlockState.validate(block, null), isEmpty);
        expect(UiBlockState.validate(block, {}), isEmpty);
      }
      expect(
        UiBlockState.validate(parse('checklist', mediaExamples['checklist']!), {
          'checked': [-1, 0, 0, 1, 2, true],
        }),
        {
          'checked': [0, 1],
        },
      );
      expect(
        UiBlockState.validate(parse('faq', mediaExamples['faq']!), {
          'open': [1, 2, '0'],
        }),
        {
          'open': [1],
        },
      );
      expect(
        UiBlockState.validate(parse('tabs', mediaExamples['tabs']!), {
          'selected': 2,
        }),
        isEmpty,
      );
      expect(
        UiBlockState.validate(parse('recipe', mediaExamples['recipe']!), {
          'servings': 0,
        }),
        isEmpty,
      );
    },
  );

  test('events require real offset dates and a later exclusive end', () {
    for (final start in [
      '2026-10-20',
      '2026-10-20T10:00:00',
      '2026-02-30T10:00:00Z',
      '2026-10-20T25:00:00Z',
      '2026-10-20T10:00:99Z',
      '2026-10-20T10:00:00+24:00',
      'bad',
    ]) {
      expect(
        parse('event', {'title': 'Walk', 'start': start}),
        isA<UiBlockInvalid>(),
        reason: start,
      );
    }
    expect(
      parse('event', {
        ...mediaExamples['event']!,
        'end': '2026-10-20T08:00:00Z',
      }),
      isA<UiBlockInvalid>(),
    );
    expect(
      parse('event', {...mediaExamples['event']!, 'allDay': true}),
      isA<UiBlockInvalid>(),
    );
  });

  test(
    'links, images and event URLs reject non-web schemes and credentials',
    () {
      for (final url in [
        'file:///private/file',
        'javascript:alert(1)',
        'https://user:pass@example.org/a',
        'https://example.org/a\nX:y',
        '/relative',
        'https://',
      ]) {
        expect(
          parse('links', {
            'items': [
              {'title': 'Source', 'url': url},
            ],
          }),
          isA<UiBlockInvalid>(),
          reason: url,
        );
        expect(
          parse('gallery', {
            'images': [
              {'url': url},
              {'url': 'https://example.org/a'},
            ],
          }),
          isA<UiBlockInvalid>(),
        );
        expect(
          parse('event', {...mediaExamples['event']!, 'url': url}),
          isA<UiBlockInvalid>(),
        );
      }
    },
  );
}
