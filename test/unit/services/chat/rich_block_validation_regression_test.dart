// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';

import '../../../helpers/silent_error_log_capture.dart';

void main() {
  final logs = SilentErrorLogCapture();
  setUp(logs.install);
  tearDown(logs.clear);

  String tabs(List<int> sizes) => jsonEncode({
    'type': 'tabs',
    'tabs': [
      for (final size in sizes)
        {'label': 'Alternative', 'content': List.filled(size, '🦊').join()},
    ],
  });

  test('T2 five tabs at the documented 800 character limit stay intact', () {
    final parsed = parseUiBlock(tabs([800, 800, 800, 800, 800]));
    expect(parsed, isA<UiTabsBlock>());
    expect((parsed as UiTabsBlock).tabs, hasLength(5));
    expect(parsed.tabs.every((tab) => tab.content.runes.length == 800), isTrue);
  });

  test('U15 rejected tabs retain source and export length and limit', () {
    final source = tabs([771, 812, 824]);
    final parsed = parseUiBlock(source);
    expect(parsed, isA<UiBlockInvalid>());
    expect((parsed as UiBlockInvalid).source, source);
    expect(parsed.reason, UiBlockInvalidReason.tooMany);
    expect(
      logs.lines,
      contains(
        allOf(
          contains('event=chat.block_validation.degraded'),
          contains('blockType=tabs'),
          contains('reason=too_many'),
          contains('actualCount=824'),
          contains('limit=800'),
          contains('errorCode=chat_preview_invalid'),
          contains('errorRuntimeType=FormatException'),
        ),
      ),
    );
    expect(logs.lines.join(), isNot(contains('Alternative')));
    expect(logs.lines.join(), isNot(contains('🦊')));
  });
}
