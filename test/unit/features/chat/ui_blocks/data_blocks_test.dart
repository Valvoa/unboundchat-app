// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_blocks_plain_text.dart';
import '../../../../widget/chat/data_fixtures.dart';

Map<String, dynamic> fixture(String name) =>
    jsonDecode(jsonEncode(dataFixtures[name])) as Map<String, dynamic>;
UiBlock parse(Map<String, dynamic> payload) =>
    parseUiBlock(jsonEncode(payload));
void rejects(Map<String, dynamic> payload, UiBlockInvalidReason reason) {
  final block = parse(payload);
  expect(block, isA<UiBlockInvalid>());
  expect((block as UiBlockInvalid).reason, reason);
  expect(block.source, jsonEncode(payload));
}

void main() {
  test(
    'ticker keeps source time, signed changes and all stats in copy/search',
    () {
      final payload = fixture('eur_usd');
      expect(parse(payload), isNot(isA<UiBlockInvalid>()));
      for (final style in UiPlainTextStyle.values) {
        final text = uiBlocksToPlainText(
          '```ui\n${jsonEncode(payload)}\n```',
          style: style,
        );
        expect(
          text,
          contains(
            'EUR/USD 1.0842 USD ▲ +0.0021 (+0.19 %) as of 2026-10-16T17:30:00+02:00',
          ),
        );
        expect(text, contains('Open: 1.0821'));
        expect(text, contains('Representative FX quote'));
      }
      final text = uiBlocksToPlainText(
        '```ui\n${jsonEncode(fixture('ibex'))}\n```',
      );
      expect(text, contains('▼ -62.4 (-0.52 %)'));
    },
  );
  test('progress copy includes status words, details, time and ETA', () {
    final payload = fixture('job');
    expect(parse(payload), isNot(isA<UiBlockInvalid>()));
    final text = uiBlocksToPlainText('```ui\n${jsonEncode(payload)}\n```');
    expect(text, contains('done: Prepare release · 14:02'));
    expect(text, contains('active: Build Android release'));
    expect(text, contains('failed: Upload symbols'));
    expect(text, contains('pending: Archive artifacts'));
    expect(text, contains('skipped: Direct Windows download'));
    expect(text, contains('Hermes is compiling the release bundle'));
    expect(text, contains('About 8 minutes remaining'));
  });
  test('tree copy is a complete two-space outline even when collapsed', () {
    final payload = fixture('files')..['expanded'] = 0;
    expect(parse(payload), isNot(isA<UiBlockInvalid>()));
    for (final style in UiPlainTextStyle.values) {
      final text = uiBlocksToPlainText(
        '```ui\n${jsonEncode(payload)}\n```',
        style: style,
      );
      expect(
        text,
        contains(
          'unboundchat/\n  lib/\n    features/\n      chat/\n        chat_screen.dart',
        ),
      );
      expect(text, contains('    main.dart — App entry point'));
      expect(text, contains('  pubspec.yaml — Dependencies and assets'));
    }
  });
}
