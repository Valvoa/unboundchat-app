// SPDX-License-Identifier: MIT
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

/// Resolution one page is rasterised at.
///
/// 110 DPI is legible on a phone at full width without turning an A4 page into
/// a 4 megapixel bitmap; the viewer zooms with a transform rather than by
/// re-rasterising, so this is the only decode the preview ever pays.
const double mediaPreviewPdfDpi = 110;

/// How many rasterised pages stay resident.
///
/// Small and fixed: the point of rasterising lazily is that a 400-page
/// document costs the same as a 3-page one.
const int mediaPreviewPdfPageCacheLimit = 6;

/// Longest edge one page bitmap may have, in pixels.
///
/// Every ordinary sheet up to A3 and tabloid still gets the full
/// [mediaPreviewPdfDpi] (A3 is 1,819 px tall at 110 DPI), and 2,048 stays
/// inside the 4,096 px texture limit of older phone GPUs.
const int mediaPreviewPdfMaximumEdge = 2048;

/// Most pixels one page bitmap may have: 3 MiP, 12 MiB of BGRA.
///
/// A4 and Letter need 1.2 MP at 110 DPI and A3 2.3 MP, so no ordinary page is
/// softened. A 7,200 × 7,200 pt page, which 110 DPI would make an 11,000 px
/// square of 484 MB, is drawn at 1,773 px instead — decided from the page
/// size before the engine allocates a single pixel.
const int mediaPreviewPdfMaximumPixels = 3 * 1024 * 1024;

/// Most pages a previewed document may declare.
///
/// The engine keeps one small record per page; past this, a document is
/// almost certainly hostile rather than a book, and it goes to the hand-off.
const int mediaPreviewPdfMaximumPages = 10000;

/// The bitmap size for a page of [pageSize] points, or null when the page
/// reports no usable size.
///
/// The page keeps its aspect ratio. [dpi] decides the size until either cap
/// binds: [maxEdge] first, then [maxPixels], each only ever shrinking.
({int width, int height})? mediaPreviewPdfRasterSize(
  ui.Size pageSize, {
  double dpi = mediaPreviewPdfDpi,
  int maxEdge = mediaPreviewPdfMaximumEdge,
  int maxPixels = mediaPreviewPdfMaximumPixels,
}) {
  final width = pageSize.width;
  final height = pageSize.height;
  if (!width.isFinite || !height.isFinite || width <= 0 || height <= 0) {
    return null;
  }
  var scale = dpi / 72;
  scale = math.min(scale, maxEdge / math.max(width, height));
  final pixels = width * scale * height * scale;
  if (pixels > maxPixels) scale *= math.sqrt(maxPixels / pixels);
  return (
    width: math.max(1, (width * scale).floor()),
    height: math.max(1, (height * scale).floor()),
  );
}

/// Why a PDF could not be opened for preview.
enum MediaPreviewPdfFailure {
  /// Not a PDF, or one the engine cannot parse.
  unreadable,

  /// It needs a password the preview does not ask for.
  encrypted,

  /// It parses but has no pages.
  empty,

  /// It declares more than [mediaPreviewPdfMaximumPages] pages.
  tooManyPages,

  /// The engine itself failed — it could not load, or broke on its worker —
  /// so the document was never judged. Kept apart from [unreadable] so a
  /// platform without a working engine is not mistaken for bad files.
  engineFailed;

  /// A stable, content-free name for the host's log.
  String get logToken => switch (this) {
    unreadable => 'unreadable',
    encrypted => 'encrypted',
    empty => 'empty',
    tooManyPages => 'too_many_pages',
    engineFailed => 'engine_failed',
  };
}

/// The one failure [MediaPreviewPdfEngine.open] throws.
///
/// [cause] is the engine's own error, kept for its type only: the host logs
/// the type and the [reason], never a message.
final class MediaPreviewPdfOpenException implements Exception {
  const MediaPreviewPdfOpenException(this.reason, [this.cause]);

  final MediaPreviewPdfFailure reason;
  final Object? cause;

  @override
  String toString() => 'MediaPreviewPdfOpenException(${reason.name})';
}

/// Opens PDFs for the preview.
///
/// A seam, so a widget test can drive the viewer without a native engine,
/// and so every host ends in the same visible fallback whatever went wrong.
abstract interface class MediaPreviewPdfEngine {
  /// Opens [bytes], reading only the page tree.
  ///
  /// Throws [MediaPreviewPdfOpenException] when the bytes cannot be shown.
  /// The caller owns the result and must [MediaPreviewPdfDocument.dispose] it.
  Future<MediaPreviewPdfDocument> open(Uint8List bytes);
}

/// One open document. Every page is read on demand.
abstract interface class MediaPreviewPdfDocument {
  /// The number of pages in the active page tree.
  int get pageCount;

  /// The page at [index] in points, rotation applied; null when the engine
  /// cannot size it.
  Future<ui.Size?> pageSize(int index);

  /// The page at [index] as a bitmap no larger than [maxEdge] on either side
  /// and [maxPixels] in total, or null when it cannot be produced.
  ///
  /// The caps are applied to the page size before rendering, so they bound
  /// the allocation itself, not just the result. The caller owns the image.
  Future<ui.Image?> rasterPage(
    int index, {
    double dpi = mediaPreviewPdfDpi,
    int maxEdge = mediaPreviewPdfMaximumEdge,
    int maxPixels = mediaPreviewPdfMaximumPixels,
  });

  /// Cancels any render in flight and releases the document.
  ///
  /// Later calls answer null. Safe to call more than once.
  Future<void> dispose();
}
