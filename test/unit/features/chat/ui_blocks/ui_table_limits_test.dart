// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/utils/utf16_sanitizer.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_limits.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';

import 'large_table_fixture.dart';

void main() {
  test(
    'emulator JSON is valid until display-only soft breaks are inserted',
    () {
      final source = emulatorTableSource();
      expect(utf8.encode(source), hasLength(1511));
      expect((parseUiBlock(source) as UiTableBlock).rows, hasLength(60));
      final displayText = Utf16Sanitizer.prepareForTextLayout(source);
      expect(utf8.encode(displayText), hasLength(1526));
      expect(displayText.indexOf('\u200b'), 303);
      final invalid = parseUiBlock(displayText) as UiBlockInvalid;
      expect(invalid.reason, UiBlockInvalidReason.malformedJson);
      expect(invalid.tablePreview, isNull);
    },
  );

  test('100 rows of eight full Unicode cells fit the wire limit', () {
    final source = fullUnicodeTableSource();
    expect(utf8.encode(source).length, lessThan(UiBlockLimits.maxSourceBytes));
    final block = parseUiBlock(source) as UiTableBlock;
    expect(block.rows, hasLength(100));
    expect(block.rows.last.last, '🌍' * 120);

    final largest = source.padRight(
      source.length + UiBlockLimits.maxSourceBytes - utf8.encode(source).length,
    );
    expect(utf8.encode(largest), hasLength(UiBlockLimits.maxSourceBytes));
    expect(parseUiBlock(largest), isA<UiTableBlock>());
  });

  test('wire cap counts Latin, CJK and surrogate pairs as UTF-8 bytes', () {
    for (final character in ['é', '漢', '🌍']) {
      final source = jsonEncode({
        'type': 'table',
        'columns': [
          {'label': 'A'},
        ],
        'rows': [
          ['kept'],
        ],
        'unused': character * 100000,
      });
      final exact = source.padRight(
        source.length +
            UiBlockLimits.maxSourceBytes -
            utf8.encode(source).length,
      );
      expect(parseUiBlock(exact), isA<UiTableBlock>());
      final over = parseUiBlock('$exact ') as UiBlockInvalid;
      expect(over.reason, UiBlockInvalidReason.tooLarge);
    }
  });

  test('oversized table recovers rows from a bounded incomplete prefix', () {
    final source = largeTableSource(rows: 3000);
    expect(source.length, greaterThan(UiBlockLimits.maxSourceBytes));
    final result = parseUiBlock(source) as UiBlockInvalid;
    expect(result.reason, UiBlockInvalidReason.tooLarge);
    expect(result.source, source);
    expect(result.tablePreview!.rows, hasLength(20));
    expect(result.tablePreview!.rows.first.first, 'ORDER-001');
    expect(result.tablePreview!.rows.last.first, 'ORDER-020');
  });

  test('over-row preview handles property order and escaped delimiters', () {
    final source = jsonEncode({
      'rows': List.generate(101, (i) => ['Row $i: "] } , \\ " \n 🌍', null, i]),
      'columns': [
        {'label': 'Text'},
        {'label': 'Empty'},
        {'label': 'Count'},
      ],
      'type': 'table',
    });
    final result = parseUiBlock(source) as UiBlockInvalid;
    expect(result.reason, UiBlockInvalidReason.tooMany);
    expect(result.tablePreview!.rows.first, [
      'Row 0: "] } , \\ " \n 🌍',
      null,
      0,
    ]);
    final oversized =
        parseUiBlock(source.padRight(512 * 1024 + 1)) as UiBlockInvalid;
    expect(oversized.tablePreview!.rows, result.tablePreview!.rows);
  });

  test(
    'oversized malformed prefix and unsupported tables stay unavailable',
    () {
      for (final source in [
        '{"type":"table","columns":[oops],"rows":[]}',
        largeTableSource().replaceFirst('"v": 1', '"v": 2'),
        largeTableSource().replaceFirst('"ORDER-001"', 'true'),
        '{"type":"stats","items":[]}',
      ]) {
        final block =
            parseUiBlock(source.padRight(512 * 1024 + 1)) as UiBlockInvalid;
        expect(block.tablePreview, isNull);
      }
    },
  );
}
