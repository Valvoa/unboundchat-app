// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../../../core/config/app_chroma.dart';
import '../../../core/config/motion.dart';
import '../../../core/config/spacing.dart';
import '../../../core/config/typography.dart';
import '../../../l10n/app_localizations.dart';
import 'media_preview_pdf.dart';

/// One open PDF, rasterised a page at a time as the reader swipes.
///
/// Memory stays flat regardless of the document's length: at most
/// [mediaPreviewPdfPageCacheLimit] bitmaps are resident, and every evicted one
/// is disposed rather than left to the garbage collector. Each bitmap is
/// bounded by the engine's edge and pixel caps before it is drawn.
///
/// The host opens [document] and disposes it; this widget only reads pages.
class MediaPreviewPdfBody extends StatefulWidget {
  const MediaPreviewPdfBody({
    super.key,
    required this.document,
    this.onUnavailable,
    this.onPageFailed,
  });

  final MediaPreviewPdfDocument document;

  /// Called once when the first page cannot be rasterised at all, so the host
  /// can offer the hand-off instead of an empty viewer.
  final VoidCallback? onUnavailable;

  /// Called for every page that cannot be rasterised, with the engine's error
  /// when there was one, so the host can log what this layer cannot.
  final void Function(int pageIndex, Object? error)? onPageFailed;

  @override
  State<MediaPreviewPdfBody> createState() => _MediaPreviewPdfBodyState();
}

class _MediaPreviewPdfBodyState extends State<MediaPreviewPdfBody> {
  final _controller = PageController();
  final Map<int, ui.Image> _cache = <int, ui.Image>{};
  final _loading = <int>{};
  final _failed = <int>{};
  int _page = 0;
  bool _reportedUnavailable = false;

  @override
  void dispose() {
    _controller.dispose();
    for (final image in _cache.values) {
      image.dispose();
    }
    _cache.clear();
    super.dispose();
  }

  Future<void> _load(int index) async {
    if (_cache.containsKey(index) ||
        _failed.contains(index) ||
        !_loading.add(index)) {
      return;
    }
    ui.Image? raster;
    Object? failure;
    try {
      raster = await widget.document.rasterPage(index);
    } catch (error) {
      // Kept for onPageFailed below: this layer cannot log, the host does.
      raster = null;
      failure = error;
    }
    _loading.remove(index);
    if (!mounted) {
      raster?.dispose();
      return;
    }
    final image = raster;
    if (image == null) {
      _failed.add(index);
      widget.onPageFailed?.call(index, failure);
      if (index == 0 && !_reportedUnavailable) {
        _reportedUnavailable = true;
        widget.onUnavailable?.call();
      }
      setState(() {});
      return;
    }
    setState(() {
      _cache[index] = image;
      while (_cache.length > mediaPreviewPdfPageCacheLimit) {
        final oldest = _cache.keys.first;
        _cache.remove(oldest)?.dispose();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    return Column(
      children: [
        Expanded(
          child: PageView.builder(
            key: const ValueKey('media-preview-pdf-pages'),
            controller: _controller,
            itemCount: widget.document.pageCount,
            onPageChanged: (index) => setState(() => _page = index),
            itemBuilder: (context, index) {
              final image = _cache[index];
              if (image == null) {
                // The read cannot start inside a build.
                WidgetsBinding.instance.addPostFrameCallback(
                  (_) => _scheduleLoad(index),
                );
                return Center(
                  child: !_failed.contains(index)
                      ? SizedBox(
                          width: 24,
                          height: 24,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: chroma.accent,
                            // An indeterminate spinner is an unbounded ticker;
                            // reduced motion keeps the same reserved space and
                            // the same meaning with a static ring.
                            value: AppMotion.reduce(context) ? 0 : null,
                          ),
                        )
                      : Text(
                          l10n.hermesMediaUnavailable,
                          style: AppTypography.supporting.copyWith(
                            color: chroma.textSecondary,
                          ),
                        ),
                );
              }
              return InteractiveViewer(
                minScale: 1,
                maxScale: 4,
                child: Center(
                  // The PDF assumes paper. A page that paints no background
                  // of its own must never show the dark canvas through it,
                  // or black text is unreadable, so the page always sits on
                  // white — paper is not a theme colour.
                  child: AspectRatio(
                    aspectRatio: image.width / image.height,
                    child: ColoredBox(
                      key: ValueKey('media-preview-pdf-sheet-$index'),
                      color: Colors.white,
                      child: RawImage(image: image, fit: BoxFit.fill),
                    ),
                  ),
                ),
              );
            },
          ),
        ),
        Padding(
          padding: const EdgeInsets.all(AppSpacing.s),
          child: Semantics(
            container: true,
            child: Text(
              // `{current} of {total}`, the app's existing positional counter.
              l10n.matchCount(_page + 1, widget.document.pageCount),
              key: const ValueKey('media-preview-pdf-page-indicator'),
              style: AppTypography.compactLabel.copyWith(
                color: chroma.textSecondary,
              ),
            ),
          ),
        ),
      ],
    );
  }

  /// A deliberate fire-and-forget: the page either arrives and rebuilds, or
  /// leaves the slot showing the unavailable body.
  void _scheduleLoad(int index) {
    if (!mounted) return;
    _load(index).ignore();
  }
}
