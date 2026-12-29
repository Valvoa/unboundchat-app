// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_blocks_plain_text.dart';

void main() {
  test('news is readable through parsing, copy and search', () {
    final data = {
      'type': 'news',
      'title': 'Сенат Чехии',
      'summary': '**Сенат** принял резолюцию.',
      'region': 'Европа',
      'date': '2026-10-18',
      'points': ['Голосование завершено'],
      'unknown': 'Дата следующего заседания',
      'sources': [
        {'title': 'Senate', 'url': 'https://www.senat.cz/'},
      ],
    };
    expect(parseUiBlock(jsonEncode(data)), isNot(isA<UiBlockInvalid>()));
    final plain = uiBlocksToPlainText(
      '```ui\n${jsonEncode(data)}\n```',
      style: UiPlainTextStyle.plain,
    );
    expect(plain, contains('Сенат принял резолюцию.'));
    expect(plain, contains('• Голосование завершено'));
    expect(plain, contains('Senate (https://www.senat.cz/)'));
    expect(plain, isNot(contains('**')));
  });
}
