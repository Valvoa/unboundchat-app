// SPDX-License-Identifier: MIT
import 'dart:typed_data';
import 'dart:io';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as image;
import 'package:unboundchat/features/agent/domain/agent_browser_snapshot.dart';
import 'package:unboundchat/services/agent/browser/browser_page_extras.dart';

import '../../../../helpers/public_copy.dart';

void main() {
  test(
    'read and image parsers remove secret query keys and retain safe repeats',
    () {
      final keys = [
        'token',
        'code',
        'key',
        'sig',
        'signature',
        'auth',
        'session',
        'sessionid',
        'access_token',
        'id_token',
        'refresh_token',
        'password',
        'pass',
        'otp',
        'api_key',
        'apikey',
        'ToKeN',
      ];
      final url =
          'https://example.com/reset?size=1&size=2&${keys.map((key) => '$key=secret').join('&')}';
      final result = parseBrowserReadResult({
        'code': 'OK',
        'url': url,
        'matches': [
          {
            'ref': 'e1',
            'attributes': {'href': url, 'src': url},
          },
        ],
      });
      expect(result['url'], 'https://example.com/reset?size=1&size=2');
      final attributes = (result['matches'] as List).single['attributes'];
      expect(attributes['href'], result['url']);
      expect(attributes['src'], result['url']);
      expect(
        parseBrowserImages([
          {'src': url},
        ]).single['src'],
        result['url'],
      );
    },
  );

  test(
    'image URLs keep distinct queries and dedupe after stripping fragments',
    () {
      final images = parseBrowserImages([
        {'src': 'https://example.com/thumb?size=1#a'},
        {'src': 'https://example.com/thumb?size=1#b'},
        {'src': 'https://example.com/thumb?size=2'},
      ]);
      expect(images.map((image) => image['src']), [
        'https://example.com/thumb?size=1',
        'https://example.com/thumb?size=2',
      ]);
    },
  );

  test('300-row table pages pass the actual WebView read parser', () async {
    if (skipWithoutChromiumInPublicCopy()) return;
    final result = await Process.run('node', [
      'test/unit/services/agent/browser/page_understanding_fixture.mjs',
      'table',
    ]);
    expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
    final pages = (result.stdout as String)
        .split('\n')
        .where((line) => line.startsWith('TABLE_JSON:'))
        .map((line) => parseBrowserReadResult(jsonDecode(line.substring(11))))
        .toList();
    expect(pages, isNotEmpty);
    expect(pages.map((page) => page['text']).join('\n'), contains('299:9'));
  });

  test('legacy extraction remains readable through the safe parser', () {
    expect(
      parseBrowserReadResult({'text': 'Readable'}, requireCode: false)['text'],
      'Readable',
    );
    expect(
      () => parseBrowserReadResult({
        'code': 'BOGUS',
        'text': 'Readable',
      }, requireCode: false),
      throwsFormatException,
    );
    expect(
      () => parseBrowserReadResult({}, requireCode: false),
      throwsFormatException,
    );
    expect(
      () => parseBrowserReadResult({'text': 'Readable'}),
      throwsFormatException,
    );
  });

  test(
    'page read parser bounds safe facts and rejects arbitrary attributes',
    () {
      expect(
        () => parseBrowserReadResult({
          'code': 'OK',
          'matches': [
            {
              'ref': 'e1',
              'role': 'link',
              'name': 'Next',
              'attributes': {'onclick': 'secret'},
            },
          ],
        }),
        throwsFormatException,
      );
      final result = parseBrowserReadResult({
        'code': 'OK',
        'doc': 'a' * 32,
        'rev': 1,
        'matches': [
          {
            'ref': 'e1',
            'role': 'link',
            'name': 'Next',
            'attributes': {'href': 'https://example.com/path?token=secret'},
          },
        ],
        'count': 1,
        'scanLimited': false,
        'incomplete': true,
      });
      expect(result['incomplete'], isTrue);
      expect(
        (result['matches'] as List).single['attributes']['href'],
        'https://example.com/path',
      );
    },
  );

  test('image list excludes data and private URLs, deduplicates, and caps', () {
    final raw = [
      {'src': 'data:image/png;base64,AAAA', 'alt': 'embedded'},
      {'src': 'http://127.0.0.1/a.png', 'alt': 'private'},
      for (var i = 0; i < 110; i++)
        {
          'src': 'https://example.com/$i.png',
          'alt': 'Image $i',
          'width': 42,
          'height': 24,
          'visible': true,
        },
      {'src': 'https://example.com/0.png', 'alt': 'duplicate'},
    ];
    final result = parseBrowserImages(raw);
    expect(result, hasLength(100));
    expect(result.first, containsPair('alt', 'Image 0'));
    expect(result.first, containsPair('visible', true));
    expect(
      result.every((item) => (item['src'] as String).startsWith('https://')),
      isTrue,
    );
  });

  test('console ring keeps newest entries and redacts obvious secrets', () {
    final buffer = BrowserConsoleBuffer();
    for (var i = 0; i < 101; i++) {
      buffer.add('log', 'message $i');
    }
    buffer.add('warn', 'Bearer abc.xyz');
    buffer.addError('Uncaught token Bearer secret.value');
    final items = buffer.read(clear: true);
    expect(items, hasLength(100));
    expect(items.first['text'], 'message 2');
    expect(items.last['text'], 'Bearer [REDACTED]');
    expect(buffer.read(), isEmpty);
    expect(
      buffer.readErrors(clear: true).single['message'],
      'Uncaught token Bearer [REDACTED]',
    );
    expect(buffer.readErrors(), isEmpty);
  });

  test('annotation labels match the boxes actually drawn', () {
    final boxes = parseBrowserAnnotationBoxes({
      'boxes': [
        {'ref': 'e2', 'x': 10, 'y': 10, 'w': 30, 'h': 20},
        {'ref': 'e3', 'x': 150, 'y': 10, 'w': 20, 'h': 20},
        {'ref': 'bad', 'x': 1, 'y': 1, 'w': 5, 'h': 5},
      ],
    });
    final plain = image.Image(width: 100, height: 60);
    image.fill(plain, color: image.ColorRgb8(255, 255, 255));
    final shot = BrowserImageBytes(
      bytes: Uint8List.fromList(image.encodeJpg(plain)),
      mimeType: 'image/jpeg',
      viewport: const BrowserAxViewport(
        width: 100,
        height: 60,
        dpr: 1,
        scrollX: 0,
        scrollY: 0,
        scrollHeight: 60,
      ),
    );
    final result = annotateBrowserScreenshot(shot, boxes);
    expect(result.refs, ['e2']);
    final painted = image.decodeImage(result.image.bytes)!;
    final pixel = painted.getPixel(10, 10);
    expect(pixel.r, greaterThan(pixel.g));
  });
}
