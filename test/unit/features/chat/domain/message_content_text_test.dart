// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/message_content_text.dart';

void main() {
  const dataUrl = 'data:image/png;base64,AA+/==';

  group('getCleanTextContent', () {
    test('trims prose and preserves citation destinations', () {
      expect(
        getCleanTextContent('  See [source](https://example.test/paper).  '),
        'See [source](https://example.test/paper).',
      );
    });

    test('removes Markdown image payloads', () {
      expect(
        getCleanTextContent(
          ' ![remote](https://example.test/plot) ![local]($dataUrl) ',
        ),
        isEmpty,
      );
    });

    test('removes embedded base64 payloads without rewriting prose', () {
      expect(getCleanTextContent('Before $dataUrl after'), 'Before  after');
    });
  });

  group('extractImageUrl', () {
    test('ignores image URLs in visual fences', () {
      expect(
        extractImageUrl(
          'Prose\n```ui\n{"image":"https://example.test/x.png"}\n```',
        ),
        isNull,
      );
    });

    test('a visual segment also suppresses the mixed answer image', () {
      expect(
        extractImageUrl('![plot](https://example.test/plot)\n```ui\n{}'),
        isNull,
      );
    });

    test('prefers Markdown data URLs to remote Markdown images', () {
      expect(
        extractImageUrl(
          '![remote](https://example.test/plot) ![local]($dataUrl)',
        ),
        dataUrl,
      );
    });

    test('prefers remote Markdown images to standalone base64 payloads', () {
      expect(
        extractImageUrl('$dataUrl ![plot](https://example.test/plot)'),
        'https://example.test/plot',
      );
    });

    test('prefers standalone base64 payloads to image-extension URLs', () {
      expect(extractImageUrl('https://example.test/x.png $dataUrl'), dataUrl);
    });

    test('finds image extensions case-insensitively in surrounding prose', () {
      expect(
        extractImageUrl('See [https://example.test/plot.JPEG] for details.'),
        'https://example.test/plot.JPEG',
      );
    });

    test('finds known image hosts without an extension', () {
      expect(
        extractImageUrl('See https://replicate.delivery/token for details.'),
        'https://replicate.delivery/token',
      );
    });

    test('finds generation keywords without an extension', () {
      expect(
        extractImageUrl('See https://example.test/FLUX/token for details.'),
        'https://example.test/FLUX/token',
      );
    });

    test('finds common image paths without an extension', () {
      expect(
        extractImageUrl('See https://example.test/img/token for details.'),
        'https://example.test/img/token',
      );
    });

    test('accepts a short standalone URL after trimming', () {
      expect(
        extractImageUrl('  https://example.test/token  '),
        'https://example.test/token',
      );
    });

    test('rejects bare URLs mixed with prose', () {
      expect(extractImageUrl('https://example.test/token details'), isNull);
    });

    test('rejects the bare URL fallback at 500 characters', () {
      const prefix = 'https://example.test/';
      expect(extractImageUrl(prefix.padRight(500, 'x')), isNull);
    });

    test('returns null for prose without an image', () {
      expect(extractImageUrl('Plain text'), isNull);
    });
  });
}
