// SPDX-License-Identifier: MIT
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/shared/widgets/media_preview/media_preview_pdf.dart';
import 'package:unboundchat/shared/widgets/media_preview/media_preview_video.dart';

void main() {
  group('mediaPreviewPdfRasterSize', () {
    test('ordinary pages keep the full preview resolution', () {
      // A4 and A3 at 110 DPI: neither cap binds, so nothing is softened.
      expect(mediaPreviewPdfRasterSize(const Size(595, 842)), (
        width: 909,
        height: 1286,
      ));
      expect(mediaPreviewPdfRasterSize(const Size(842, 1191)), (
        width: 1286,
        height: 1819,
      ));
    });

    test('a 7,200 pt page is capped before any pixel exists '
        '(chatapp-8js6h)', () {
      // 110 DPI alone would ask for 11,000 x 11,000 px, about 484 MB.
      final size = mediaPreviewPdfRasterSize(const Size(7200, 7200))!;
      expect(size, (width: 1773, height: 1773));
      expect(
        size.width * size.height,
        lessThanOrEqualTo(mediaPreviewPdfMaximumPixels),
      );
    });

    test('the edge cap binds a long strip and keeps its aspect ratio', () {
      final size = mediaPreviewPdfRasterSize(const Size(200, 20000))!;
      expect(size.height, mediaPreviewPdfMaximumEdge);
      expect(size.width, 20);
      // An extreme strip still gets at least one pixel across.
      expect(mediaPreviewPdfRasterSize(const Size(1, 100000))!.width, 1);
    });

    test('the pixel cap binds when the edge cap alone is not enough', () {
      final size = mediaPreviewPdfRasterSize(
        const Size(1000, 1000),
        maxEdge: 4000,
        maxPixels: 10000,
      )!;
      expect(size.width * size.height, lessThanOrEqualTo(10000));
      expect(size.width, inInclusiveRange(99, 100));
      expect(size.height, size.width);
    });

    test('a page without a usable size has no bitmap', () {
      for (final size in const [
        Size.zero,
        Size(0, 842),
        Size(-595, 842),
        Size(double.infinity, 842),
        Size(double.nan, 842),
      ]) {
        expect(mediaPreviewPdfRasterSize(size), isNull, reason: '$size');
      }
    });
  });

  test('the rasteriser caps stay where the body expects them', () {
    expect(mediaPreviewPdfPageCacheLimit, 6);
    expect(mediaPreviewPdfDpi, 110);
    expect(mediaPreviewPdfMaximumEdge, 2048);
    expect(mediaPreviewPdfMaximumPixels, 3 * 1024 * 1024);
  });

  group('formatMediaPreviewDuration', () {
    test('pads seconds and grows an hour field only when needed', () {
      expect(formatMediaPreviewDuration(Duration.zero), '0:00');
      expect(formatMediaPreviewDuration(const Duration(seconds: 9)), '0:09');
      expect(
        formatMediaPreviewDuration(const Duration(minutes: 12, seconds: 5)),
        '12:05',
      );
      expect(
        formatMediaPreviewDuration(
          const Duration(hours: 1, minutes: 2, seconds: 3),
        ),
        '1:02:03',
      );
      expect(formatMediaPreviewDuration(const Duration(seconds: -5)), '0:00');
    });
  });
}
