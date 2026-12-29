// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:pdfrx/pdfrx.dart' as pdfrx;

import 'media_preview_pdf.dart';

/// The shipped engine: PDFium through pdfrx.
///
/// Every PDFium call runs on pdfrx's one worker isolate, so a large page never
/// blocks a frame, and the page count and page sizes come from PDFium's own
/// page tree rather than from scanning bytes.
///
/// Only the in-app preview routes may construct this: pdfrx 2.4.8 has no
/// guard for a second Flutter engine in the same process, so it must never
/// run from a background engine (`test/unit/architecture/
/// media_preview_pdf_engine_architecture_test.dart` pins that).
final class PdfrxMediaPreviewPdfEngine implements MediaPreviewPdfEngine {
  const PdfrxMediaPreviewPdfEngine();

  /// Names each open document uniquely without hashing or naming the file:
  /// pdfrx otherwise derives the name from a SHA-256 of every byte, on the
  /// calling isolate.
  static int _nextSource = 0;

  @override
  Future<MediaPreviewPdfDocument> open(Uint8List bytes) async {
    final pdfrx.PdfDocument document;
    try {
      // `pdfrxFlutterInitialize` is deliberately not called: it only adds an
      // asset loader and a path_provider cache directory, which in-memory
      // documents never use, and opening initialises PDFium on its own.
      //
      // The engine refuses an over-long document before it builds one record
      // per declared page; a 300-byte file can declare a million. The limit
      // is process-wide, which is safe because this is the app's only pdfrx
      // user, and set here because a const engine has no start-up hook.
      pdfrx.Pdfrx.maxPageCount = mediaPreviewPdfMaximumPages;
      document = await pdfrx.PdfDocument.openCustom(
        read: (buffer, position, size) {
          final count = math.min(size, bytes.length - position);
          if (count < 0) return -1;
          buffer.setRange(0, count, bytes, position);
          return count;
        },
        fileSize: bytes.length,
        sourceName: 'media-preview-${_nextSource++}',
        // Only the first page is measured before the viewer can show; the
        // rest are measured on the worker while the reader looks at it.
        useProgressiveLoading: true,
      );
    } on pdfrx.PdfPasswordException catch (error) {
      throw MediaPreviewPdfOpenException(
        MediaPreviewPdfFailure.encrypted,
        error,
      );
    } on pdfrx.PdfTooManyPagesException catch (error) {
      throw MediaPreviewPdfOpenException(
        MediaPreviewPdfFailure.tooManyPages,
        error,
      );
    } on pdfrx.PdfException catch (error) {
      // PDFium looked at the bytes and refused them.
      throw MediaPreviewPdfOpenException(
        MediaPreviewPdfFailure.unreadable,
        error,
      );
    } catch (error) {
      // Anything else never reached a verdict on the document: the native
      // library did not load, or the worker failed.
      throw MediaPreviewPdfOpenException(
        MediaPreviewPdfFailure.engineFailed,
        error,
      );
    }
    final pages = document.pages;
    final MediaPreviewPdfFailure? failure;
    if (pages.isEmpty) {
      failure = MediaPreviewPdfFailure.empty;
    } else if (pages.length > mediaPreviewPdfMaximumPages) {
      // Checked here too, so the cap still holds, only later, if the engine
      // ever runs without its page limit.
      failure = MediaPreviewPdfFailure.tooManyPages;
    } else if (!_hasSize(pages.first)) {
      // PDFium could not load the first page: the engine measures a page it
      // cannot load as zero-sized.
      failure = MediaPreviewPdfFailure.unreadable;
    } else {
      failure = null;
    }
    if (failure != null) {
      await document.dispose();
      throw MediaPreviewPdfOpenException(failure);
    }
    return _PdfrxDocument(document).._measureRemainingPages();
  }
}

bool _hasSize(pdfrx.PdfPage page) => page.width > 0 && page.height > 0;

final class _PdfrxDocument implements MediaPreviewPdfDocument {
  _PdfrxDocument(this._document) : pageCount = _document.pages.length;

  final pdfrx.PdfDocument _document;
  final _renders = <pdfrx.PdfPageRenderCancellationToken>{};
  final _closed = Completer<pdfrx.PdfPage?>();
  bool _disposed = false;

  /// Measures every page after the first on the worker, once. A failure is
  /// not lost: it reaches every page request still waiting for a size, and
  /// through the viewer the host, which logs it.
  late final Future<void> _measured = _document.loadPagesProgressively()
    // Marks a failure handled only when no page is waiting for it.
    ..ignore();

  @override
  final int pageCount;

  void _measureRemainingPages() => _measured;

  /// The page at [index] once PDFium has measured it.
  Future<pdfrx.PdfPage?> _page(int index) async {
    if (_disposed || index < 0 || index >= pageCount) return null;
    var page = _document.pages[index];
    if (!page.isLoaded) {
      final loaded = await Future.any<pdfrx.PdfPage?>([
        page.waitForLoaded(),
        _measured.then((_) => _document.pages[index]),
        _closed.future,
      ]);
      if (loaded == null || !loaded.isLoaded) return null;
      page = loaded;
    }
    return _disposed ? null : page;
  }

  @override
  Future<ui.Size?> pageSize(int index) async {
    final page = await _page(index);
    if (page == null || !_hasSize(page)) return null;
    return ui.Size(page.width, page.height);
  }

  @override
  Future<ui.Image?> rasterPage(
    int index, {
    double dpi = mediaPreviewPdfDpi,
    int maxEdge = mediaPreviewPdfMaximumEdge,
    int maxPixels = mediaPreviewPdfMaximumPixels,
  }) async {
    final page = await _page(index);
    if (page == null) return null;
    final size = mediaPreviewPdfRasterSize(
      ui.Size(page.width, page.height),
      dpi: dpi,
      maxEdge: maxEdge,
      maxPixels: maxPixels,
    );
    if (size == null) return null;
    final cancel = page.createCancellationToken();
    _renders.add(cancel);
    final pdfrx.PdfImage? raw;
    try {
      // Drawing the full page into a bitmap of exactly this size is what
      // bounds the native buffer: pdfrx allocates width × height × 4.
      raw = await page.render(
        width: size.width,
        height: size.height,
        fullWidth: size.width.toDouble(),
        fullHeight: size.height.toDouble(),
        cancellationToken: cancel,
      );
    } finally {
      _renders.remove(cancel);
    }
    if (raw == null) return null;
    try {
      if (_disposed) return null;
      return await raw.createImage();
    } finally {
      raw.dispose();
    }
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _closed.complete(null);
    for (final render in _renders.toList()) {
      render.cancel();
    }
    _renders.clear();
    await _document.dispose();
  }
}
