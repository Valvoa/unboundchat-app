// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_blocks_plain_text.dart';

UiBlock parse(Map<String, dynamic> data) => parseUiBlock(jsonEncode(data));
const news = {
  'type': 'news',
  'title': 'Senate report',
  'summary': 'A summary.',
};
const quote = {'type': 'quote', 'text': 'Exact words.', 'author': 'AP'};
const score = {
  'type': 'score',
  'status': 'scheduled',
  'home': {'name': 'CD Tenerife'},
  'away': {'name': 'Málaga CF'},
};
void reject(Map<String, dynamic> data) =>
    expect(parse(data), isA<UiBlockInvalid>());
String plain(Map<String, dynamic> data) => uiBlocksToPlainText(
  '```ui\n${jsonEncode(data)}\n```',
  style: UiPlainTextStyle.plain,
);

void main() {
  test('news defaults to normal and accepts all urgency values', () {
    expect((parse(news) as UiNewsBlock).urgency, UiNewsUrgency.normal);
    for (final value in UiNewsUrgency.values) {
      expect(
        (parse({...news, 'urgency': value.name}) as UiNewsBlock).urgency,
        value,
      );
    }
    reject({...news, 'urgency': 'urgent'});
  });
  for (final item in [
    (news, 'title'),
    (news, 'summary'),
    (quote, 'text'),
    (quote, 'author'),
    (score, 'status'),
    (score, 'home'),
    (score, 'away'),
  ]) {
    test('missing ${item.$1['type']}.${item.$2} is rejected', () {
      reject({...item.$1}..remove(item.$2));
      reject({...item.$1, item.$2: null});
      reject({...item.$1, item.$2: ''});
    });
  }
  for (final item in [
    (news, 'title', 160),
    (news, 'summary', 700),
    (news, 'region', 40),
    (news, 'topic', 80),
    (news, 'unknown', 400),
    (quote, 'text', 600),
    (quote, 'author', 80),
    (quote, 'role', 120),
    (quote, 'source', 160),
    (score, 'competition', 120),
    (score, 'venue', 160),
  ]) {
    test('${item.$1['type']}.${item.$2} respects character limit', () {
      expect(
        parse({...item.$1, item.$2: 'я' * item.$3}),
        isNot(isA<UiBlockInvalid>()),
      );
      reject({...item.$1, item.$2: 'я' * (item.$3 + 1)});
      reject({...item.$1, item.$2: 10});
    });
  }
  test('news points and sources have strict item and count limits', () {
    expect(
      parse({...news, 'points': List.filled(6, 'a' * 200)}),
      isA<UiNewsBlock>(),
    );
    reject({
      ...news,
      'points': ['a' * 201],
    });
    reject({...news, 'points': List.filled(7, 'a')});
    reject({
      ...news,
      'points': [42],
    });
    const source = {'title': 'AP', 'url': 'https://apnews.com/'};
    expect(
      parse({...news, 'sources': List.filled(6, source)}),
      isA<UiNewsBlock>(),
    );
    reject({...news, 'sources': List.filled(7, source)});
    reject({
      ...news,
      'sources': [
        {'url': 'https://apnews.com/'},
      ],
    });
    reject({
      ...news,
      'sources': [
        {'title': 'AP'},
      ],
    });
  });
  for (final url in [
    'javascript:alert(1)',
    'file:///tmp/a',
    'data:image/png,a',
    '//example.com',
    'https://u:p@example.com',
    'https://',
    'https://a.com/a b',
  ]) {
    test('rejects unsafe URLs: $url', () {
      reject({...news, 'image': url});
      reject({
        ...news,
        'sources': [
          {'title': 'Source', 'url': url},
        ],
      });
      reject({...quote, 'url': url});
    });
  }
  test('dates reject rolled-over calendar days and missing offsets', () {
    for (final date in [
      '2026-02-29',
      '2026-13-01',
      '2026-10-18T13:00',
      '2026-10-18T25:00Z',
      '2026-10-18T13:61Z',
      '2026-10-18T13:00:61Z',
      '2026-10-18T13:00+24:00',
    ]) {
      reject({...news, 'date': date});
      reject({...quote, 'date': date});
      reject({...score, 'start': date});
    }
    for (final date in ['2024-02-29', '2026-10-18T23:30:00-05:00']) {
      expect(parse({...news, 'date': date}), isA<UiNewsBlock>());
      expect(parse({...quote, 'date': date}), isA<UiQuoteBlock>());
    }
    expect(parse({...score, 'start': '2026-10-18'}), isA<UiScoreBlock>());
    expect(
      parse({...score, 'start': '2026-10-18T23:30:00-05:00'}),
      isA<UiScoreBlock>(),
    );
  });
  test('quote copy preserves exact words and complete attribution', () {
    final text = plain({
      ...quote,
      'role': 'Reporter',
      'source': 'AP News',
      'url': 'https://apnews.com/',
      'date': '2026-10-18',
    });
    expect(
      text,
      '“Exact words.”\n— AP, Reporter · AP News (https://apnews.com/) · 2026-10-18',
    );
    expect(parse(quote), isA<UiQuoteBlock>());
  });
  test('all statuses allow unknown scores; minute is live only', () {
    for (final status in [
      'scheduled',
      'live',
      'halftime',
      'final',
      'postponed',
      'cancelled',
    ]) {
      expect(parse({...score, 'status': status}), isA<UiScoreBlock>());
      final withMinute = parse({...score, 'status': status, 'minute': '90+3'});
      expect(
        withMinute,
        status == 'live' ? isA<UiScoreBlock>() : isA<UiBlockInvalid>(),
      );
    }
    reject({...score, 'status': 'started'});
    for (final minute in [-1, 2.5, 'soon', '1' * 13]) {
      reject({...score, 'status': 'live', 'minute': minute});
    }
    expect(
      parse({...score, 'status': 'live', 'minute': 67}),
      isA<UiScoreBlock>(),
    );
    expect(plain(score), contains('CD Tenerife vs Málaga CF'));
    expect(plain(score), isNot(contains('0 – 0')));
  });
  test('team names, short codes and scores enforce their shape', () {
    for (final team in [
      <String, dynamic>{},
      {'name': 'a' * 61},
      {'name': 'A', 'short': '123456'},
      {'name': 'A', 'score': -1},
      {'name': 'A', 'score': 1.5},
      {'name': 'A', 'score': '2'},
    ]) {
      reject({...score, 'home': team});
    }
    reject({
      ...score,
      'home': {'name': 'A', 'score': 1},
    });
    expect(
      parse({
        ...score,
        'home': {'name': 'a' * 60, 'short': '12345', 'score': 0},
        'away': {'name': 'B', 'score': 1},
      }),
      isA<UiScoreBlock>(),
    );
  });
  test(
    'events validate kind, side, minute, text and count; copy keeps sides',
    () {
      final event = {
        'minute': '64',
        'side': 'home',
        'kind': 'goal',
        'text': 'A goal',
      };
      expect(
        parse({...score, 'events': List.filled(16, event)}),
        isA<UiScoreBlock>(),
      );
      reject({...score, 'events': List.filled(17, event)});
      for (final field in ['minute', 'side', 'kind', 'text']) {
        reject({
          ...score,
          'events': [
            {...event}..remove(field),
          ],
        });
      }
      for (final change in [
        {'kind': 'penalty'},
        {'side': 'referee'},
        {'text': 'a' * 201},
      ]) {
        reject({
          ...score,
          'events': [
            {...event, ...change},
          ],
        });
      }
      for (final kind in ['goal', 'card', 'sub', 'other']) {
        expect(
          parse({
            ...score,
            'events': [
              {...event, 'kind': kind},
            ],
          }),
          isA<UiScoreBlock>(),
        );
      }
      final result = {
        ...score,
        'status': 'final',
        'competition': 'LaLiga',
        'venue': 'Heliodoro',
        'home': {'name': 'CD Tenerife', 'score': 2},
        'away': {'name': 'Málaga CF', 'score': 1},
        'events': [event],
      };
      final text = plain(result);
      for (final fact in [
        'CD Tenerife 2 – 1 Málaga CF',
        'final',
        'LaLiga',
        'Heliodoro',
        '64 · CD Tenerife · goal · A goal',
      ]) {
        expect(text, contains(fact));
      }
    },
  );
}
