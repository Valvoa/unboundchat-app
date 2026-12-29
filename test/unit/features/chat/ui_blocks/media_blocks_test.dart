// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_invalid.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_blocks_plain_text.dart';

import '../../../../fixtures/media_blocks.dart';

void main() {
  for (final entry in mediaExamples.entries) {
    test('${entry.key} parses and has readable fallback', () {
      final source = jsonEncode({'type': entry.key, ...entry.value});
      expect(parseUiBlock(source), isNot(isA<UiBlockInvalid>()));
      final plain = uiBlocksToPlainText('```ui\n$source\n```');
      expect(plain, isNot(contains('```')));
      expect(plain.trim(), isNotEmpty);
    });
    test('${entry.key} rejects missing fields', () {
      expect(
        parseUiBlock(jsonEncode({'type': entry.key})),
        isA<UiBlockInvalid>(),
      );
    });
  }
}
