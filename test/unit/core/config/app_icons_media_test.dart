// SPDX-License-Identifier: MIT
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_icons.dart';

void main() {
  group('iconForMediaFile', () {
    // One row per family the product owner can actually send. A PDF and a ZIP
    // drawing the same glyph is exactly the defect this table exists to catch.
    const byExtension = <String, IconData>{
      'test-document.pdf': AppIcons.filePdf,
      'test-files.zip': AppIcons.fileArchive,
      'backup.tar.gz': AppIcons.fileArchive,
      'message.wav': AppIcons.fileAudio,
      'clip.mp4': AppIcons.fileVideo,
      'shiba.png': AppIcons.fileImage,
      'topology.json': AppIcons.fileJson,
      'expenses.csv': AppIcons.fileSpreadsheet,
      'notes.md': AppIcons.fileDocument,
      'notes.txt': AppIcons.fileDocument,
      'main.dart': AppIcons.fileCode,
      'payload.bin': AppIcons.insertDriveFile,
      'no-extension': AppIcons.insertDriveFile,
      '.hiddenrc': AppIcons.insertDriveFile,
      'trailing.': AppIcons.insertDriveFile,
    };

    byExtension.forEach((fileName, expected) {
      test('$fileName resolves from its extension', () {
        expect(iconForMediaFile(fileName: fileName), expected);
      });
      test('$fileName resolves the same in upper case', () {
        expect(iconForMediaFile(fileName: fileName.toUpperCase()), expected);
      });
    });

    const byMimeType = <String, IconData>{
      'application/pdf': AppIcons.filePdf,
      'application/zip': AppIcons.fileArchive,
      'application/x-7z-compressed': AppIcons.fileArchive,
      'audio/wav': AppIcons.fileAudio,
      'video/mp4': AppIcons.fileVideo,
      'image/png': AppIcons.fileImage,
      'application/json': AppIcons.fileJson,
      'text/csv': AppIcons.fileSpreadsheet,
      'text/markdown': AppIcons.fileDocument,
      'text/plain; charset=utf-8': AppIcons.fileDocument,
      'text/html': AppIcons.fileCode,
    };

    byMimeType.forEach((mimeType, expected) {
      test('$mimeType resolves from its type', () {
        expect(iconForMediaFile(mimeType: mimeType), expected);
      });
      test('$mimeType resolves the same in upper case', () {
        expect(iconForMediaFile(mimeType: mimeType.toUpperCase()), expected);
      });
    });

    test('a declared type beats a misleading extension', () {
      // A sender can name a PDF whatever they like; the declared type is what
      // the relay actually carried.
      expect(
        iconForMediaFile(mimeType: 'application/pdf', fileName: 'report.zip'),
        AppIcons.filePdf,
      );
      expect(
        iconForMediaFile(mimeType: 'audio/ogg', fileName: 'voice.txt'),
        AppIcons.fileAudio,
      );
    });

    test('a generic declared type falls back to the extension', () {
      expect(
        iconForMediaFile(
          mimeType: 'application/octet-stream',
          fileName: 'test-files.zip',
        ),
        AppIcons.fileArchive,
      );
      expect(
        iconForMediaFile(mimeType: '', fileName: 'test-document.pdf'),
        AppIcons.filePdf,
      );
    });

    test('nothing known at all still yields a file, never a crash', () {
      expect(iconForMediaFile(), AppIcons.insertDriveFile);
      expect(
        iconForMediaFile(mimeType: 'application/x-made-up', fileName: 'x.qqq'),
        AppIcons.insertDriveFile,
      );
    });

    test('the families it distinguishes really are distinct glyphs', () {
      const glyphs = <IconData>[
        AppIcons.filePdf,
        AppIcons.fileArchive,
        AppIcons.fileAudio,
        AppIcons.fileVideo,
        AppIcons.fileImage,
        AppIcons.fileJson,
        AppIcons.fileSpreadsheet,
        AppIcons.fileDocument,
        AppIcons.fileCode,
        AppIcons.insertDriveFile,
      ];
      expect(glyphs.map((glyph) => glyph.codePoint).toSet(), hasLength(10));
    });
  });
}
