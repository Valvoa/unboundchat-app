// SPDX-License-Identifier: MIT
// Real-engine tests: PDFium itself, loaded into `flutter test` through the
// pdfium_dart native asset, opens every document here. Each one runs inside
// runAsync because pdfrx works on a real worker isolate that fake time can
// never advance.
import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:pdfrx/pdfrx.dart' show PdfException, PdfTooManyPagesException;
import 'package:unboundchat/shared/widgets/media_preview/media_preview_pdf.dart';
import 'package:unboundchat/shared/widgets/media_preview/media_preview_pdfrx.dart';

import '../../../fixtures/pdf/pdf_fixtures.dart';

const _engine = PdfrxMediaPreviewPdfEngine();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<T> real<T>(WidgetTester tester, Future<T> Function() body) async =>
      (await tester.runAsync(body)) as T;

  Future<MediaPreviewPdfOpenException> openFailure(Uint8List bytes) async {
    try {
      final document = await _engine.open(bytes);
      await document.dispose();
    } on MediaPreviewPdfOpenException catch (error) {
      return error;
    }
    fail('the document opened');
  }

  testWidgets('the page count is the active page tree, not a byte scan '
      '(chatapp-2rxke)', (tester) async {
    final bytes = pdfTwoPagesDeclaringHundred();
    // The fixture really carries the numbers that fooled the old probe.
    final text = latin1.decode(bytes);
    expect(text, contains('/Count 100'));
    expect(RegExp(r'/Type /Page\b(?!s)').allMatches(text), hasLength(3));

    final count = await real(tester, () async {
      final document = await _engine.open(bytes);
      try {
        return document.pageCount;
      } finally {
        await document.dispose();
      }
    });

    expect(count, 2);
  });

  testWidgets('a 7,200 pt page is sized first and drawn within the caps '
      '(chatapp-8js6h)', (tester) async {
    final (pageSize, image) = await real(tester, () async {
      final document = await _engine.open(pdfPosterPage());
      try {
        return (await document.pageSize(0), await document.rasterPage(0));
      } finally {
        await document.dispose();
      }
    });
    addTearDown(() => image?.dispose());

    expect(pageSize, const ui.Size(7200, 7200));
    expect(image, isNotNull);
    expect(image!.width, lessThanOrEqualTo(mediaPreviewPdfMaximumEdge));
    expect(image.height, lessThanOrEqualTo(mediaPreviewPdfMaximumEdge));
    expect(
      image.width * image.height,
      lessThanOrEqualTo(mediaPreviewPdfMaximumPixels),
    );
    expect((image.width, image.height), (1773, 1773));
  });

  testWidgets('an ordinary page keeps the full preview resolution', (
    tester,
  ) async {
    final images = await real(tester, () async {
      final document = await _engine.open(
        pdfWithPages(const [(595, 842), (842, 595)]),
      );
      try {
        return [await document.rasterPage(0), await document.rasterPage(1)];
      } finally {
        await document.dispose();
      }
    });
    addTearDown(() {
      for (final image in images) {
        image?.dispose();
      }
    });

    expect((images[0]!.width, images[0]!.height), (909, 1286));
    // Landscape is the page's own size; no orientation is assumed.
    expect((images[1]!.width, images[1]!.height), (1286, 909));
  });

  testWidgets('bytes that are not a PDF are unreadable', (tester) async {
    final failure = await real(
      tester,
      () => openFailure(Uint8List.fromList(utf8.encode('not a pdf at all'))),
    );
    expect(failure.reason, MediaPreviewPdfFailure.unreadable);
    // PDFium's own verdict, not an engine that failed to start.
    expect(failure.cause, isA<PdfException>());
  });

  testWidgets('a user-password PDF is encrypted, not unreadable', (
    tester,
  ) async {
    final failure = await real(
      tester,
      () => openFailure(pdfWithUserPassword()),
    );
    expect(failure.reason, MediaPreviewPdfFailure.encrypted);
  });

  testWidgets('a PDF without pages has nothing to preview', (tester) async {
    final failure = await real(tester, () => openFailure(pdfWithNoPages()));
    expect(failure.reason, MediaPreviewPdfFailure.empty);
  });

  testWidgets('a page PDFium cannot load fails alone; later pages are still '
      'measured', (tester) async {
    final (sizes, image) = await real(tester, () async {
      final document = await _engine.open(
        pdfWithUnloadablePages(const [(595, 842), null, (300, 400)]),
      );
      try {
        return (
          [await document.pageSize(1), await document.pageSize(2)],
          await document.rasterPage(1),
        );
      } finally {
        await document.dispose();
      }
    });
    addTearDown(() => image?.dispose());

    expect(sizes, [null, const ui.Size(300, 400)]);
    expect(image, isNull);
  });

  testWidgets('a first page PDFium cannot load is unreadable, not an engine '
      'failure', (tester) async {
    final failure = await real(
      tester,
      () => openFailure(pdfWithUnloadablePages(const [null, (595, 842)])),
    );
    expect(failure.reason, MediaPreviewPdfFailure.unreadable);
    expect(failure.reason.logToken, 'unreadable');
  });

  testWidgets('a declared page count over the cap is refused before a page '
      'is built', (tester) async {
    final failure = await real(
      tester,
      () => openFailure(pdfDeclaringPages(1000000)),
    );
    expect(failure.reason, MediaPreviewPdfFailure.tooManyPages);
    // The engine's own refusal, made before it built one record per page;
    // the preview's later check would carry no cause.
    expect(failure.cause, isA<PdfTooManyPagesException>());
  });

  testWidgets('a document at the page cap still opens', (tester) async {
    final (count, lastSize) = await real(tester, () async {
      final document = await _engine.open(
        pdfDeclaringPages(mediaPreviewPdfMaximumPages),
      );
      try {
        return (
          document.pageCount,
          await document.pageSize(mediaPreviewPdfMaximumPages - 1),
        );
      } finally {
        await document.dispose();
      }
    });
    expect(count, mediaPreviewPdfMaximumPages);
    // Every page after the first is one PDFium cannot load.
    expect(lastSize, isNull);
  });

  testWidgets('a disposed document answers nothing', (tester) async {
    final (beforeCount, afterSize, afterImage) = await real(tester, () async {
      final document = await _engine.open(pdfWithPages(const [(595, 842)]));
      final count = document.pageCount;
      await document.dispose();
      // A second dispose is harmless.
      await document.dispose();
      return (count, await document.pageSize(0), await document.rasterPage(0));
    });

    expect(beforeCount, 1);
    expect(afterSize, isNull);
    expect(afterImage, isNull);
  });

  testWidgets('a page outside the document has no bitmap', (tester) async {
    final images = await real(tester, () async {
      final document = await _engine.open(pdfWithPages(const [(595, 842)]));
      try {
        return [await document.rasterPage(-1), await document.rasterPage(1)];
      } finally {
        await document.dispose();
      }
    });
    expect(images, [isNull, isNull]);
  });

  testWidgets('pages past the first are measured lazily but truly', (
    tester,
  ) async {
    final sizes = await real(tester, () async {
      final document = await _engine.open(
        pdfWithPages([for (var i = 0; i < 40; i++) (300.0 + i, 400.0)]),
      );
      try {
        return [await document.pageSize(39), await document.pageSize(1)];
      } finally {
        await document.dispose();
      }
    });
    expect(sizes, [const ui.Size(339, 400), const ui.Size(301, 400)]);
  });
}
