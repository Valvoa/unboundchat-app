// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/shared/widgets/media_preview/media_preview_kind.dart';

/// Every platform answers video, so a table can ask for the other branch.
bool _videoEverywhere() => true;
bool _videoNowhere() => false;

void main() {
  group('previewKindFor', () {
    const small = 1024;

    test('a declared type decides every kind', () {
      final table = <(String, MediaPreviewKind)>[
        ('application/pdf', MediaPreviewKind.pdf),
        ('application/zip', MediaPreviewKind.archive),
        ('application/x-zip-compressed', MediaPreviewKind.archive),
        ('text/markdown', MediaPreviewKind.markdown),
        ('text/x-markdown', MediaPreviewKind.markdown),
        ('application/json', MediaPreviewKind.json),
        ('text/json', MediaPreviewKind.json),
        ('text/csv', MediaPreviewKind.csv),
        ('text/tab-separated-values', MediaPreviewKind.csv),
        ('text/plain', MediaPreviewKind.text),
        ('text/html', MediaPreviewKind.code),
        ('application/x-sh', MediaPreviewKind.code),
        ('application/xml', MediaPreviewKind.code),
        ('video/mp4', MediaPreviewKind.video),
        ('application/x-tar', MediaPreviewKind.none),
        ('application/vnd.rar', MediaPreviewKind.none),
        ('image/png', MediaPreviewKind.none),
      ];
      for (final (mimeType, expected) in table) {
        expect(
          previewKindFor(
            mimeType: mimeType,
            fileName: 'subject',
            sizeBytes: small,
            videoSupported: _videoEverywhere,
          ),
          expected,
          reason: mimeType,
        );
      }
    });

    test('a charset parameter and odd casing do not change the answer', () {
      expect(
        previewKindFor(
          mimeType: '  TEXT/Plain; charset=utf-8 ',
          sizeBytes: small,
        ),
        MediaPreviewKind.text,
      );
    });

    test('the declared type beats the extension', () {
      expect(
        previewKindFor(
          mimeType: 'application/pdf',
          fileName: 'report.bin',
          sizeBytes: small,
        ),
        MediaPreviewKind.pdf,
      );
      // And the other way round: a PDF named `.md` is still a PDF.
      expect(
        previewKindFor(
          mimeType: 'application/pdf',
          fileName: 'notes.md',
          sizeBytes: small,
        ),
        MediaPreviewKind.pdf,
      );
    });

    test('a generic type falls back to the extension', () {
      final table = <(String, MediaPreviewKind)>[
        ('notes.md', MediaPreviewKind.markdown),
        ('notes.markdown', MediaPreviewKind.markdown),
        ('report.pdf', MediaPreviewKind.pdf),
        ('bundle.zip', MediaPreviewKind.archive),
        ('data.json', MediaPreviewKind.json),
        ('rows.csv', MediaPreviewKind.csv),
        ('rows.tsv', MediaPreviewKind.csv),
        ('readme.txt', MediaPreviewKind.text),
        ('server.log', MediaPreviewKind.text),
        ('main.dart', MediaPreviewKind.code),
        ('page.html', MediaPreviewKind.code),
        ('clip.mp4', MediaPreviewKind.video),
        ('clip.mkv', MediaPreviewKind.video),
        ('bundle.tar.gz', MediaPreviewKind.none),
        ('firmware.bin', MediaPreviewKind.none),
        ('nameless', MediaPreviewKind.none),
        ('.hidden', MediaPreviewKind.none),
        ('trailing.', MediaPreviewKind.none),
      ];
      for (final (fileName, expected) in table) {
        expect(
          previewKindFor(
            mimeType: 'application/octet-stream',
            fileName: fileName,
            sizeBytes: small,
            videoSupported: _videoEverywhere,
          ),
          expected,
          reason: fileName,
        );
      }
    });

    test('text-like files stop at two mebibytes', () {
      expect(mediaPreviewTextMaximumBytes, 2 * 1024 * 1024);
      for (final mimeType in [
        'text/plain',
        'text/markdown',
        'text/html',
        'application/json',
        'text/csv',
      ]) {
        expect(
          previewKindFor(
            mimeType: mimeType,
            sizeBytes: mediaPreviewTextMaximumBytes,
          ),
          isNot(MediaPreviewKind.none),
          reason: '$mimeType at the cap',
        );
        expect(
          previewKindFor(
            mimeType: mimeType,
            sizeBytes: mediaPreviewTextMaximumBytes + 1,
          ),
          MediaPreviewKind.none,
          reason: '$mimeType one byte over',
        );
      }
    });

    test('a PDF stops at 32 MiB and an archive at 64 MiB', () {
      expect(mediaPreviewPdfMaximumBytes, 32 * 1024 * 1024);
      expect(mediaPreviewArchiveMaximumBytes, 64 * 1024 * 1024);
      expect(
        previewKindFor(
          mimeType: 'application/pdf',
          sizeBytes: mediaPreviewPdfMaximumBytes,
        ),
        MediaPreviewKind.pdf,
      );
      expect(
        previewKindFor(
          mimeType: 'application/pdf',
          sizeBytes: mediaPreviewPdfMaximumBytes + 1,
        ),
        MediaPreviewKind.none,
      );
      expect(
        previewKindFor(
          mimeType: 'application/zip',
          sizeBytes: mediaPreviewArchiveMaximumBytes,
        ),
        MediaPreviewKind.archive,
      );
      expect(
        previewKindFor(
          mimeType: 'application/zip',
          sizeBytes: mediaPreviewArchiveMaximumBytes + 1,
        ),
        MediaPreviewKind.none,
      );
    });

    test('an unknown size is treated as over every cap', () {
      for (final mimeType in [
        'text/plain',
        'application/pdf',
        'application/zip',
      ]) {
        expect(
          previewKindFor(mimeType: mimeType),
          MediaPreviewKind.none,
          reason: mimeType,
        );
      }
      // Video has no size cap of its own: it is streamed from a leased file
      // rather than decoded into memory.
      expect(
        previewKindFor(mimeType: 'video/mp4', videoSupported: _videoEverywhere),
        MediaPreviewKind.video,
      );
    });

    test('video is refused where the platform has no player', () {
      expect(
        previewKindFor(
          mimeType: 'video/mp4',
          sizeBytes: small,
          videoSupported: _videoNowhere,
        ),
        MediaPreviewKind.none,
      );
      expect(
        previewKindFor(
          fileName: 'clip.mp4',
          sizeBytes: small,
          videoSupported: _videoNowhere,
        ),
        MediaPreviewKind.none,
      );
      // Only video is gated; the other kinds are pure Dart everywhere.
      expect(
        previewKindFor(
          mimeType: 'text/plain',
          sizeBytes: small,
          videoSupported: _videoNowhere,
        ),
        MediaPreviewKind.text,
      );
    });
  });

  test('the shipped platform predicate matches the plugin support matrix', () {
    for (final platform in TargetPlatform.values) {
      expect(
        mediaPreviewVideoSupportedOn(platform),
        const {
          TargetPlatform.android,
          TargetPlatform.iOS,
          TargetPlatform.macOS,
        }.contains(platform),
        reason: platform.name,
      );
    }
    // The two desktops the app actually ships to without a player.
    expect(mediaPreviewVideoSupportedOn(TargetPlatform.windows), isFalse);
    expect(mediaPreviewVideoSupportedOn(TargetPlatform.linux), isFalse);
  });
}
