// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_catalog.g.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_blocks_plain_text.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_message_segments.dart';
import 'package:unboundchat/features/chat/presentation/helpers/search_message_text.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';

import 'fence_alias_fixtures.dart';
import 'large_table_fixture.dart';

void main() {
  test('recipe fence without type parses the reported pancake recipe', () {
    final segments = splitUiSegments(pancakeAlias);
    expect(segments.single, isA<UiBlockSegment>());
    final segment = segments.single as UiBlockSegment;
    expect(segment.source, '$pancakeSource\n');
    final recipe = segment.block as UiRecipeBlock;
    expect(recipe.title, 'Тонкие блинчики как в ларьке');
    expect(recipe.servings, 4);
    expect(recipe.ingredients.map((i) => (i.qty, i.unit, i.name)), [
      (2, null, 'яйца'),
      (500, 'мл', 'молоко (тёплое)'),
      (200, null, 'мука'),
      (0.5, 'ч. л.', 'соль'),
    ]);
    expect(recipe.steps, hasLength(2));
  });

  test('every registered type works as an alias with no JSON type', () {
    for (final entry in uiBlockCatalog) {
      final object = jsonDecode(entry.example) as Map<String, dynamic>;
      object.remove('type');
      final source = jsonEncode(object);
      final result = splitUiSegments('```${entry.type}\n$source\n```');
      expect(result.single, isA<UiBlockSegment>(), reason: entry.type);
      expect(
        (result.single as UiBlockSegment).block,
        isNot(isA<UiBlockInvalid>()),
        reason: entry.type,
      );
      expect((result.single as UiBlockSegment).source, '$source\n');
    }
  });

  test('Chart alias is case insensitive with either fence marker', () {
    const source =
        '{"type":"chart","kind":"bar","labels":["A"],"series":[{"name":"Count","values":[3]}]}';
    for (final marker in ['```', '~~~']) {
      final result = splitUiSegments(
        '  $marker \tChart \t\r\n$source\r\n$marker',
      );
      expect(result.single, isA<UiBlockSegment>());
      expect((result.single as UiBlockSegment).block, isA<UiChartBlock>());
      expect((result.single as UiBlockSegment).source, '$source\r\n');
    }
  });

  test('JSON type wins over the alias, including invalid explicit types', () {
    for (final type in ['stats', 'future', null, 1]) {
      final source = jsonEncode({
        'type': type,
        'items': [
          {'label': 'A', 'value': '2'},
        ],
      });
      final result = splitUiSegments('```recipe\n$source\n```');
      expect(result.single, isA<UiBlockSegment>());
      expect(
        (result.single as UiBlockSegment).block,
        type == 'stats' ? isA<UiStatsBlock>() : isA<UiBlockInvalid>(),
      );
    }
  });

  test('ordinary and multiword fences remain verbatim Markdown', () {
    for (final text in [
      '```table\n| a | b |\n```',
      '```recipe\n\n```',
      '```recipe extra\n$pancakeSource\n```',
      '```json\n$pancakeSource\n```',
      '```dart\nvoid main() {}\n```',
      '````markdown\n```recipe\n$pancakeSource\n```\n````',
    ]) {
      expect(
        (splitUiSegments(text).single as UiMarkdownSegment).markdown,
        text,
      );
    }
  });

  test('alias streaming tails wait only for empty or object-shaped bodies', () {
    for (final body in ['', '\n', '\n \t', '\n {"title":']) {
      final segments = splitUiSegments(
        'before\n```recipe$body',
        isStreaming: true,
      );
      expect(segments.last, isA<UiPendingBlockSegment>(), reason: body);
      expect((segments.first as UiMarkdownSegment).markdown, 'before\n');
    }
    for (final body in ['hello', '[]', 'null']) {
      final text = 'before\n```recipe\n  $body';
      expect(
        (splitUiSegments(text).single as UiMarkdownSegment).markdown,
        text,
      );
    }
  });

  test(
    'non-JSON aliases do not consume surrounding Markdown or valid blocks',
    () {
      const code = '```table\n| a | b |\n```';
      final segments = splitUiSegments('$code\n$pancakeAlias\n$code');
      expect((segments.first as UiMarkdownSegment).markdown, '$code\n');
      expect(segments[1], isA<UiBlockSegment>());
      expect((segments.last as UiMarkdownSegment).markdown, '\n$code');
    },
  );

  test('plain-text copy matches the canonical recipe fence', () {
    for (final style in UiPlainTextStyle.values) {
      expect(
        uiBlocksToPlainText(pancakeAlias, style: style),
        uiBlocksToPlainText(pancakeUi, style: style),
      );
    }
  });

  test('search text matches the canonical recipe fence', () {
    final cache = SearchMessageTextCache()..useLabels(AppLocalizationsEn());
    Message message(String content) => Message(
      id: 1,
      conversationId: 1,
      content: content,
      role: MessageRole.assistant,
      status: MessageStatus.sent,
      createdAt: DateTime(2026),
      webSearchUsed: false,
      localRevision: 1,
      pendingSync: false,
      isDeleted: false,
    );
    expect(
      cache.textFor(message(pancakeAlias)),
      cache.textFor(message(pancakeUi)),
    );
  });

  test('invalid aliases retain original fences in plain text', () {
    const text = 'before\r\n  ~~~~ ReCiPe \r\n {broken\r\n~~~~~\r\nafter';
    expect(splitUiSegments(text).whereType<UiBlockSegment>(), hasLength(1));
    expect(uiBlocksToPlainText(text), text);
  });

  test('table aliases retain previews at row and byte limits', () {
    for (final source in [
      largeTableSource(rows: 101),
      largeTableSource(rows: 3000),
    ]) {
      final withoutType = source.replaceFirst('"type": "table",', '');
      final segments = splitUiSegments('```table\n$withoutType\n```');
      expect(segments.single, isA<UiBlockSegment>());
      final invalid =
          (segments.single as UiBlockSegment).block as UiBlockInvalid;
      expect(invalid.source, '$withoutType\n');
      expect(invalid.tablePreview!.rows, hasLength(20));
      expect(invalid.tablePreview!.rows.first.first, 'ORDER-001');
      expect(invalid.tablePreview!.rows.last.first, 'ORDER-020');
    }
  });
}
