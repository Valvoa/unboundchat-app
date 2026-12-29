// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/typography.dart';
import 'package:unboundchat/shared/widgets/app_canvas.dart';
import 'package:unboundchat/shared/widgets/unbound_logo.dart';

enum StoreTarget {
  playPhone(
    'play_phone',
    Size(360, 640),
    3,
    152,
    56,
    24,
    32,
    Rect.fromLTWH(24, 152, 312, 464),
    Size(360, 536),
  ),
  playTablet7(
    'play_tablet7',
    Size(600, 960),
    2,
    168,
    64,
    32,
    40,
    Rect.fromLTWH(32, 168, 536, 760),
    Size(600, 851),
  ),
  playTablet10(
    'play_tablet10',
    Size(800, 1280),
    2,
    200,
    72,
    40,
    48,
    Rect.fromLTWH(40, 200, 720, 1040),
    Size(800, 1156),
  ),
  msDesktop(
    'ms_desktop',
    Size(1280, 720),
    1.5,
    120,
    40,
    48,
    40,
    Rect.fromLTWH(48, 120, 1184, 552),
    Size(1280, 597),
  );

  const StoreTarget(
    this.id,
    this.canvas,
    this.pixelRatio,
    this.bandHeight,
    this.topPad,
    this.sidePad,
    this.captionSize,
    this.card,
    this.appSize,
  );

  final String id;
  final Size canvas;
  final double pixelRatio;
  final double bandHeight;
  final double topPad;
  final double sidePad;
  final double captionSize;
  final Rect card;
  final Size appSize;

  bool get isDesktop => this == msDesktop;
}

/// Marketing-only composition. [screen] must be a shipped app screen supplied
/// by the capture fixture, with its own real providers and representative data.
class StoreComposition extends StatelessWidget {
  const StoreComposition({
    required this.target,
    required this.caption,
    required this.screen,
    required this.canvasTone,
    super.key,
  });

  final StoreTarget target;
  final String caption;
  final Widget screen;
  final AppCanvasTone canvasTone;

  // Phrase breaks guide portrait wrapping; desktop retains its one-line band.
  String get displayCaption =>
      target.isDesktop ? caption.replaceAll('\n', ' ') : caption;

  StoreScreenLayout layout(BuildContext context) {
    final cjk = RegExp(
      r'[\u3040-\u30ff\u3400-\u9fff\uac00-\ud7af]',
    ).hasMatch(caption);
    final text = StoreTextLayout.fit(
      context,
      text: displayCaption,
      width: target.canvas.width - 2 * target.sidePad,
      initialSize: target.captionSize,
      minimumSize: target.captionSize - 6,
      maxLines: target.isDesktop ? 1 : 2,
      maxHeight: target.bandHeight - target.topPad,
      height: 1.1,
      allowThirdLine: !cjk,
    );
    // Only three-line captions grow the band. The app keeps its width/scale
    // and bottom margin; its logical viewport loses the same scaled height.
    final extra = text.lines == 3 ? text.style.fontSize! * 1.1 : 0.0;
    final card = Rect.fromLTRB(
      target.card.left,
      target.card.top + extra,
      target.card.right,
      target.card.bottom,
    );
    return StoreScreenLayout(
      text,
      card,
      Size(
        target.appSize.width,
        target.appSize.height -
            extra * target.appSize.width / target.card.width,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final direction = Directionality.of(context);
    final geometry = layout(context);
    return SizedBox.fromSize(
      size: target.canvas,
      child: AppCanvas(
        tone: canvasTone,
        child: Stack(
          children: [
            PositionedDirectional(
              top: target.topPad,
              start: target.sidePad,
              end: target.sidePad,
              child: geometry.text.widget(displayCaption),
            ),
            Positioned.fromRect(
              rect: geometry.card,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(AppRadius.xl),
                child: ColoredBox(
                  color: colors.surface,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      FittedBox(
                        fit: BoxFit.contain,
                        child: SizedBox.fromSize(
                          size: geometry.appSize,
                          child: MediaQuery(
                            data: MediaQuery.of(context).copyWith(
                              size: geometry.appSize,
                              padding: EdgeInsets.zero,
                              viewPadding: EdgeInsets.zero,
                              viewInsets: EdgeInsets.zero,
                              systemGestureInsets: EdgeInsets.zero,
                              displayFeatures: const [],
                              textScaler: TextScaler.noScaling,
                            ),
                            child: Directionality(
                              textDirection: direction,
                              child: screen,
                            ),
                          ),
                        ),
                      ),
                      IgnorePointer(
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(AppRadius.xl),
                            border: Border.all(color: colors.outlineVariant),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class StoreFeatureGraphic extends StatelessWidget {
  const StoreFeatureGraphic({required this.headline, super.key});

  final String headline;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return SizedBox(
      width: 1024,
      height: 500,
      child: ColoredBox(
        color: colors.surface,
        child: Stack(
          children: [
            const PositionedDirectional(
              start: 80,
              top: 140,
              child: UnboundLogo(dimension: 220),
            ),
            PositionedDirectional(
              start: 340,
              top: 0,
              bottom: 0,
              width: 620,
              child: Align(
                alignment: AlignmentDirectional.centerStart,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'UnboundChat',
                      style: AppTypography.screenTitle.copyWith(
                        fontSize: 34,
                        fontFamilyFallback: const [
                          'Store',
                          'StoreArabic',
                          'StoreHebrew',
                          'StoreDevanagari',
                          'StoreThai',
                          'StoreCjk',
                        ],
                        height: 1.2,
                        letterSpacing: 0,
                        decoration: TextDecoration.none,
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 18),
                    StoreFittedText(
                      text: headline,
                      initialSize: 78,
                      minimumSize: 66,
                      maxLines: 2,
                      maxHeight: 500 - 40.8 - 18,
                      height: 1.02,
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class StoreScreenLayout {
  const StoreScreenLayout(this.text, this.card, this.appSize);

  final StoreTextLayout text;
  final Rect card;
  final Size appSize;
}

/// A single measurement drives both the caption and the card geometry. Using
/// the same fallback families as capture prevents a later font substitution
/// from changing the line count after the band has been sized.
class StoreTextLayout {
  const StoreTextLayout(this.style, this.width, this.lines);

  final TextStyle style;
  final double width;
  final int lines;

  static StoreTextLayout fit(
    BuildContext context, {
    required String text,
    required double width,
    required double initialSize,
    required double minimumSize,
    required int maxLines,
    required double maxHeight,
    required double height,
    bool allowThirdLine = false,
  }) {
    final direction = Directionality.of(context);
    final explicitBreaks = text.contains('\n');
    var requiredLines = 0;
    var requiredHeight = 0.0;
    // Exhaust the original line budget before allowing a third line at the
    // approved floor. Four lines always fail and copy is never shortened.
    for (var size = initialSize; size >= minimumSize; size -= 2) {
      final style = AppTypography.displaySerif.copyWith(
        fontSize: size,
        fontFamilyFallback: const [
          'Store',
          'StoreArabic',
          'StoreHebrew',
          'StoreDevanagari',
          'StoreThai',
          'StoreCjk',
        ],
        height: height,
        letterSpacing: -.01 * size,
        decoration: TextDecoration.none,
        color: Theme.of(context).colorScheme.onSurface,
      );
      final painter = TextPainter(
        text: TextSpan(text: text, style: style),
        textDirection: direction,
        textAlign: TextAlign.start,
        textScaler: TextScaler.noScaling,
      )..layout(maxWidth: width);
      try {
        var lines = painter.computeLineMetrics();
        final thirdLine = allowThirdLine && size == minimumSize;
        var balancedWidth = width;
        // Desktop keeps its one-line composition unless the approved
        // three-line exception is necessary. Balance that exception as three
        // lines too, rather than introducing an unspecified two-line desktop.
        if (!explicitBreaks &&
            thirdLine &&
            maxLines == 1 &&
            lines.length == 2) {
          while (lines.length < 3 && balancedWidth > 8) {
            balancedWidth -= 8;
            painter.layout(maxWidth: balancedWidth);
            lines = painter.computeLineMetrics();
          }
        }
        final limit = thirdLine ? 3 : maxLines;
        final availableHeight =
            maxHeight + (thirdLine && lines.length == 3 ? size * height : 0);
        requiredLines = lines.length;
        requiredHeight = painter.height;
        if (lines.length > limit ||
            painter.height > availableHeight ||
            lines.any((line) => line.width > balancedWidth)) {
          continue;
        }
        if (!explicitBreaks && lines.length > 1) {
          for (
            var candidate = balancedWidth - 8;
            candidate > 0;
            candidate -= 8
          ) {
            painter.layout(maxWidth: candidate);
            final balanced = painter.computeLineMetrics();
            if (balanced.length != lines.length ||
                balanced.any((line) => line.width > candidate)) {
              break;
            }
            balancedWidth = candidate;
          }
        }
        return StoreTextLayout(style, balancedWidth, lines.length);
      } finally {
        painter.dispose();
      }
    }
    throw StateError(
      'store_caption_does_not_fit: requiredLines=$requiredLines '
      'maxLines=${allowThirdLine ? 3 : maxLines} fontSize=$minimumSize '
      'width=$width height=$requiredHeight',
    );
  }

  Widget widget(String text) => Align(
    alignment: AlignmentDirectional.topStart,
    heightFactor: 1,
    child: SizedBox(
      width: width,
      child: Text(
        text,
        style: style,
        textAlign: TextAlign.start,
        textScaler: TextScaler.noScaling,
        softWrap: true,
        overflow: TextOverflow.visible,
      ),
    ),
  );
}

/// Feature headlines retain their two-line limit; screen captions additionally
/// use [StoreComposition.layout] to size the approved third-line band.
class StoreFittedText extends StatelessWidget {
  const StoreFittedText({
    required this.text,
    required this.initialSize,
    required this.minimumSize,
    required this.maxLines,
    required this.maxHeight,
    required this.height,
    super.key,
  });

  final String text;
  final double initialSize;
  final double minimumSize;
  final int maxLines;
  final double maxHeight;
  final double height;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) => StoreTextLayout.fit(
      context,
      text: text,
      width: constraints.maxWidth,
      initialSize: initialSize,
      minimumSize: minimumSize,
      maxLines: maxLines,
      maxHeight: maxHeight,
      height: height,
    ).widget(text),
  );
}
