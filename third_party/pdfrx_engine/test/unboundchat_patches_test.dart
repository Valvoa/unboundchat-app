// UnboundChat patch (pdfrx_engine): regression tests for every change listed
// in PATCHES.md, run against the real PDFium.
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:pdfium_dart/pdfium_dart.dart' as pdfium_bindings;
import 'package:pdfrx_engine/pdfrx_engine.dart';
import 'package:pdfrx_engine/src/native/pdfrx_pdfium.dart'
    show debugUnreleasedOpenSources, pdfiumLoadErrorMayNeedPassword;
import 'package:test/test.dart';

import 'unboundchat_pdfs.dart';
import 'utils.dart';

var _nextSource = 0;

/// Opens [bytes] the way the app's preview does: through `openCustom`, either
/// copied into native memory (`inMemory`) or read on demand.
Future<PdfDocument> _open(
  Uint8List bytes, {
  required bool inMemory,
  bool progressive = false,
  PdfPasswordProvider? passwordProvider,
}) => PdfDocument.openCustom(
  read: (buffer, position, size) {
    final count = min(size, bytes.length - position);
    if (count < 0) return -1;
    buffer.setRange(0, count, bytes, position);
    return count;
  },
  fileSize: bytes.length,
  sourceName: 'unboundchat-patch-${_nextSource++}',
  maxSizeToCacheOnMemory: inMemory ? null : 0,
  useProgressiveLoading: progressive,
  passwordProvider: passwordProvider,
);

Future<Object> _openFailure(Uint8List bytes, {required bool inMemory}) async {
  try {
    final document = await _open(bytes, inMemory: inMemory);
    await document.dispose();
  } catch (error) {
    return error;
  }
  fail('the document opened');
}

void main() {
  setUp(() => pdfrxInitialize(tmpPath: tmpRoot.path));
  tearDown(() => Pdfrx.maxPageCount = null);

  group('a failed open releases its source', () {
    for (final inMemory in [true, false]) {
      final source = inMemory ? 'in-memory copy' : 'on-demand file access';

      test('when the bytes are not a PDF ($source)', () async {
        final before = debugUnreleasedOpenSources;
        expect(await _openFailure(notAPdf(4096), inMemory: inMemory), isA<PdfException>());
        expect(debugUnreleasedOpenSources, before);
      });

      test('when it needs a password ($source)', () async {
        final before = debugUnreleasedOpenSources;
        expect(await _openFailure(pdfWithUserPassword(), inMemory: inMemory), isA<PdfPasswordException>());
        expect(debugUnreleasedOpenSources, before);
      });

      test('while an open document keeps it until disposed ($source)', () async {
        final before = debugUnreleasedOpenSources;
        final document = await _open(pdfWithPages([(595, 842)]), inMemory: inMemory);
        expect(debugUnreleasedOpenSources, before + 1);
        await document.dispose();
        expect(debugUnreleasedOpenSources, before);
      });
    }

    test('and the right password still opens the document', () async {
      final document = await _open(pdfWithUserPassword(), inMemory: true, passwordProvider: () => 'secret');
      try {
        expect(document.pages.single.width, 595);
      } finally {
        await document.dispose();
      }
    });
  });

  group('a page PDFium cannot load', () {
    final bytes = pdfWithPages([(595, 842), null, (300, 400)]);

    test('is measured as size 0 while later pages are still measured', () async {
      final document = await _open(bytes, inMemory: true);
      try {
        expect(
          [for (final page in document.pages) (page.isLoaded, page.width, page.height, page.rotation)],
          [
            (true, 595, 842, PdfPageRotation.none),
            (true, 0, 0, PdfPageRotation.none),
            (true, 300, 400, PdfPageRotation.none),
          ],
        );
      } finally {
        await document.dispose();
      }
    });

    test('does not stop progressive loading', () async {
      final document = await _open(bytes, inMemory: true, progressive: true);
      try {
        await document.loadPagesProgressively();
        expect([for (final page in document.pages) (page.isLoaded, page.width)], [(true, 595), (true, 0), (true, 300)]);
      } finally {
        await document.dispose();
      }
    });

    test('as the first page does not fail the open', () async {
      final document = await _open(pdfWithPages([null, (300, 400)]), inMemory: true, progressive: true);
      try {
        expect(document.pages.first.isLoaded, isTrue);
        expect(document.pages.first.width, 0);
        await document.loadPagesProgressively();
        expect(document.pages.last.width, 300);
      } finally {
        await document.dispose();
      }
    });
  });

  group('Pdfrx.maxPageCount', () {
    test('refuses a longer document and releases its source', () async {
      Pdfrx.maxPageCount = 10;
      final before = debugUnreleasedOpenSources;
      final failure = await _openFailure(pdfWithPages([(595, 842)], declaredCount: 11), inMemory: true);
      expect(
        failure,
        isA<PdfTooManyPagesException>()
            .having((error) => error.pageCount, 'pageCount', 11)
            .having((error) => error.maxPageCount, 'maxPageCount', 10),
      );
      expect(debugUnreleasedOpenSources, before);
    });

    test('opens a document at the limit, and none is applied when unset', () async {
      for (final (limit, declared) in [(10, 10), (null, 11)]) {
        Pdfrx.maxPageCount = limit;
        final document = await _open(
          pdfWithPages([(595, 842)], declaredCount: declared),
          inMemory: true,
          progressive: true,
        );
        try {
          expect(document.pages, hasLength(declared));
        } finally {
          await document.dispose();
        }
      }
    });
  });

  group('a load error', () {
    test('asks for a password only when one may help', () {
      const password = pdfium_bindings.FPDF_ERR_PASSWORD;
      const unreliable = [pdfium_bindings.FPDF_ERR_SUCCESS, pdfium_bindings.FPDF_ERR_UNKNOWN];
      const damaged = [
        pdfium_bindings.FPDF_ERR_FILE,
        pdfium_bindings.FPDF_ERR_FORMAT,
        pdfium_bindings.FPDF_ERR_SECURITY,
      ];
      expect(pdfiumLoadErrorMayNeedPassword(password, windows: false), isTrue);
      for (final error in [...unreliable, ...damaged]) {
        expect(pdfiumLoadErrorMayNeedPassword(error, windows: false), isFalse, reason: 'code $error');
      }
      // On Windows a damaged file is no longer taken for a locked one...
      for (final error in damaged) {
        expect(pdfiumLoadErrorMayNeedPassword(error, windows: true), isFalse, reason: 'code $error');
      }
      // ...but a code the VM may have reset still falls back to a password.
      for (final error in [password, ...unreliable]) {
        expect(pdfiumLoadErrorMayNeedPassword(error, windows: true), isTrue, reason: 'code $error');
      }
    });

    test("carries PDFium's own code", () async {
      final failure = await _openFailure(notAPdf(64), inMemory: true);
      expect(
        failure,
        // The Windows fallback may still report a password error instead.
        Platform.isWindows
            ? isA<PdfException>()
            : isA<PdfException>().having((error) => error.errorCode, 'errorCode', pdfium_bindings.FPDF_ERR_FORMAT),
      );
    });
  });
}
