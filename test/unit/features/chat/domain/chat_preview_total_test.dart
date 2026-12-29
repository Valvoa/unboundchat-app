// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:math';

import 'package:flutter/widgets.dart' show StringCharacters;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/math_preview_text.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_blocks_plain_text.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

String fence(String source, [String language = 'ui']) =>
    '```$language\n$source\n```';

Iterable<String> hostileCards() sync* {
  for (final value in [
    'NaN',
    'Infinity',
    '-Infinity',
    '1e999',
    '-1e999',
    '1e308',
    '9007199254740993',
    '"NaN"',
    '"Infinity"',
    'null',
    '{}',
    '[]',
  ]) {
    yield '{"type":"chart","title":"Chart","kind":"bar",'
        '"labels":["A"],"series":[{"name":"Total","values":[$value]}]}';
    yield '{"type":"stats","title":"Stats",'
        '"items":[{"label":"Count","value":$value}]}';
    yield '{"type":"calc","title":"Calc","inputs":[{"id":"x",'
        '"label":"X","min":0,"max":1e308,"default":$value}],'
        '"outputs":[{"label":"Y","formula":"round(pow(x,99),999)"}]}';
    yield '{"type":"table","title":"Table",'
        '"columns":[{"label":"A"}],"rows":[[$value]]}';
    yield '{"type":"ticker","title":$value,"symbol":"ABC",'
        '"price":$value,"currency":"EUR"}';
    yield '{"type":"score","home":{"name":"A","score":$value},'
        '"away":{"name":"B","score":$value}}';
  }
  for (final url in [
    'https://[',
    'https://%zz',
    '://',
    'https://[::1',
    '\u0000',
  ]) {
    yield jsonEncode({
      'type': 'links',
      'items': [
        {'title': 'Link', 'url': url},
      ],
    });
    yield jsonEncode({'type': 'place', 'name': 'Place', 'website': url});
  }
  yield '{"type":"stats","items":[';
  yield 'not json';
  yield '[null, false, 1e999]';
  yield '{"type":"future","title":null}';
}

void main() {
  test('bad UI numbers and URLs do not throw in either preview stage', () {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    for (final source in hostileCards()) {
      final card = fence(source);
      // Check below the safety net too: known bad values must not depend on it.
      expect(() => uiBlocksToPlainText(card, preview: true), returnsNormally);
      expect(() => chatPreviewText(card), returnsNormally);
      expect(
        chatPreviewText('The answer is ready.\n\n$card'),
        'The answer is ready.',
      );
    }
    expect(
      logs.where((line) => line.contains('event=chat.preview.degraded')),
      isEmpty,
    );
  });

  test('deep and broken math stays bounded beside nested code examples', () {
    for (final depth in [1, 8, 64, 256]) {
      final root = '${r'\sqrt{' * depth}x${'}' * depth}';
      final preview = chatPreviewText('\$$root\$');
      expect(preview, isNotNull);
      expect(preview!.characters.length, lessThanOrEqualTo(81));
    }
    expect(
      chatPreviewText('Before.\n\n````text\n```ui\n{}\n```\n````\n\nAfter.'),
      'Before. ```ui {} ``` After.',
    );
  });

  test('malformed Markdown table recovers from the real parser assertion', () {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    // Minimized from seeded fuzz input: Markdown 7.3.1's list/table combination
    // throws AssertionError rather than advancing its block parser.
    const source = 'Here is the result.\n\n[\n-|-';
    expect(chatPreviewText(source), 'Here is the result. [ -|-');
    expect(chatPreviewText(source), 'Here is the result. [ -|-');
    expect(
      logs.where(
        (line) =>
            line.contains('event=chat.preview.degraded') &&
            line.contains('errorCode=chat_preview_invalid') &&
            line.contains('errorType=AssertionError'),
      ),
      hasLength(1),
    );
    expect(logs.join('\n'), isNot(contains('Here is the result')));
  });

  test('unexpected errors fall back and log once per type across callers', () {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final errors = [
      UnsupportedError('PRIVATE exception payload'),
      const FormatException('PRIVATE decoder payload'),
      StateError('PRIVATE renderer payload'),
    ];
    final card = fence('{"type":"stats","title":"PRIVATE card"}');
    for (final error in errors) {
      for (var i = 0; i < 3; i++) {
        expect(
          chatPreviewText(
            '**Safe** words.\n\n$card\n\nAfter.',
            render: (_) => throw error,
          ),
          'Safe words. After.',
        );
      }
    }
    final events = logs
        .where((line) => line.contains('event=chat.preview.degraded'))
        .toList();
    expect(events, hasLength(3));
    for (final type in ['UnsupportedError', 'FormatException', 'StateError']) {
      expect(
        events.where((line) => line.contains('errorType=$type')),
        hasLength(1),
      );
    }
    expect(
      events.every((line) => line.contains('errorCode=chat_preview_invalid')),
      isTrue,
    );
    expect(logs.join('\n'), isNot(contains('PRIVATE')));
    expect(logs.join('\n'), isNot(contains('Safe words')));
  });

  test('fallback drops nested, tilde, indented and unfinished blocks', () {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    String? fallback(String text) => chatPreviewText(
      text,
      render: (_) => throw RangeError('PRIVATE failure'),
    );
    for (final block in [
      fence('{"PRIVATE":true}'),
      '~~~table\n{"PRIVATE":true}\n~~~',
      '> ```ui\n> {"PRIVATE":true}\n> ```',
      '- ````ui\n  {"PRIVATE":true}\n  ````',
      '1. ```ui\n   {"PRIVATE":true}\n   ```',
      '> 2) > ```ui\n> {"PRIVATE":true}\n> ```',
      '    {"PRIVATE":true}',
    ]) {
      expect(fallback('Before.\n$block\nAfter.'), 'Before. After.');
    }
    expect(fallback('Before.\n```ui\n{"PRIVATE":true}'), 'Before.');
    expect(fallback(fence('{"PRIVATE":true}')), isNull);
    expect(fallback(' \n\t'), isNull);
    expect(fallback('🙂' * 100), '${'🙂' * 80}…');
    expect(fallback('a' * 100000), '${'a' * 80}…');
    expect(
      logs.where(
        (line) =>
            line.contains('event=chat.preview.degraded') &&
            line.contains('errorType=RangeError') &&
            line.contains('errorCode=chat_preview_invalid'),
      ),
      hasLength(1),
    );
    expect(logs.join('\n'), isNot(contains('PRIVATE')));
  });

  test('6000 seeded generated and mutated messages never throw', () {
    final random = Random(0x173);
    final cards = hostileCards().toList();
    final pieces = [
      '',
      'Plain answer.',
      '- [x] Done\n- [ ] Next',
      r'$\frac{a+b}{2}$',
      r'\[\sqrt[3]{x}\]',
      r'$5 and $10',
      r'$$\frac{{}{x}\sqrt[}$$',
      r'`$x$`',
      '**_unfinished',
      '[link](https://[)',
      '![image](data:image/png;base64,PRIVATE)',
      '> ```ui\n> {}\n> ```',
      '````text\n```ui\n{}\n```\n````',
      '| A | B |\n| --- | --- |\n| 1 | two |',
      'e\u0301🙂👨‍👩‍👧‍👦',
      '\u0000\ud800\udfff',
    ];
    for (var i = 0; i < 6000; i++) {
      final parts = <String>[];
      for (var j = 0; j < 1 + random.nextInt(5); j++) {
        var part = random.nextBool()
            ? pieces[random.nextInt(pieces.length)]
            : fence(
                cards[random.nextInt(cards.length)],
                random.nextBool() ? 'ui' : 'table',
              );
        if (part.isNotEmpty && random.nextInt(3) == 0) {
          final cut = random.nextInt(part.length);
          part = random.nextBool()
              ? part.substring(0, cut)
              : '${part.substring(0, cut)}${pieces[random.nextInt(pieces.length)]}${part.substring(cut)}';
        }
        parts.add(part);
      }
      final result = chatPreviewText(parts.join('\n\n'));
      expect(
        result == null || result.characters.length <= 81,
        isTrue,
        reason: 'seed 0x173 case $i',
      );
    }
  });
}
