// SPDX-License-Identifier: MIT
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../../core/config/motion.dart';

/// Reveals each grapheme from one shaped paragraph, so joined scripts stay
/// joined while their painted glyphs rise independently.
class AnimatedGreeting extends StatefulWidget {
  const AnimatedGreeting({
    required this.greeting,
    required this.name,
    required this.style,
    required this.nameColor,
    this.nameRange,
    super.key,
  });

  final String greeting;
  final String? name;
  final TextStyle style;
  final Color nameColor;

  /// Start and end UTF-16 offsets of the formatted name inside [greeting].
  final TextRange? nameRange;

  @override
  State<AnimatedGreeting> createState() => _AnimatedGreetingState();
}

class _AnimatedGreetingState extends State<AnimatedGreeting>
    with SingleTickerProviderStateMixin {
  TextPainter? _paragraph;
  (String, String?, TextRange?, TextStyle, Color)? _paragraphContentKey;
  double? _paragraphWidth;
  TextDirection? _paragraphDirection;
  TextScaler? _paragraphScaler;
  late final AnimationController _arrival = AnimationController(
    vsync: this,
    duration: _totalDuration,
  );

  String get _text => widget.nameRange != null || widget.name == null
      ? widget.greeting
      : '${widget.greeting}, ${widget.name}';

  Duration get _totalDuration =>
      AppMotionFx.greetingChar +
      AppMotionFx.greetingCharStagger *
          math.max(0, _text.characters.length - 1);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    AppMotion.syncToggle(context, _arrival, active: true);
  }

  @override
  void didUpdateWidget(covariant AnimatedGreeting oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.greeting != widget.greeting ||
        oldWidget.name != widget.name ||
        oldWidget.nameRange != widget.nameRange) {
      _arrival.duration = _totalDuration;
      if (AppMotion.reduce(context)) {
        _arrival.value = 1;
      } else {
        _arrival.forward(from: 0);
      }
    }
  }

  @override
  void dispose() {
    _paragraph?.dispose();
    _arrival.dispose();
    super.dispose();
  }

  TextPainter _layoutParagraph(
    InlineSpan span,
    (String, String?, TextRange?, TextStyle, Color) contentKey,
    BoxConstraints constraints,
    TextDirection direction,
    TextScaler scaler,
  ) {
    if (_paragraph == null ||
        _paragraphContentKey != contentKey ||
        _paragraphWidth != constraints.maxWidth ||
        _paragraphDirection != direction ||
        _paragraphScaler != scaler) {
      _paragraph?.dispose();
      _paragraph = TextPainter(
        text: span,
        textDirection: direction,
        textAlign: TextAlign.start,
        textScaler: scaler,
      )..layout(maxWidth: constraints.maxWidth);
      _paragraphContentKey = contentKey;
      _paragraphWidth = constraints.maxWidth;
      _paragraphDirection = direction;
      _paragraphScaler = scaler;
    }
    return _paragraph!;
  }

  @override
  Widget build(BuildContext context) {
    final text = _text;
    final start = widget.nameRange?.start;
    final end = widget.nameRange?.end;
    final span = TextSpan(
      style: widget.style,
      children: [
        TextSpan(
          text: start == null
              ? widget.greeting
              : widget.greeting.substring(0, start),
        ),
        if (start != null && end != null)
          TextSpan(
            text: widget.greeting.substring(start, end),
            style: widget.style.copyWith(
              color: widget.nameColor,
              fontStyle: FontStyle.italic,
            ),
          ),
        if (end != null) TextSpan(text: widget.greeting.substring(end)),
        if (start == null && widget.name != null)
          TextSpan(
            text: ', ${widget.name}',
            style: widget.style.copyWith(
              color: widget.nameColor,
              fontStyle: FontStyle.italic,
            ),
          ),
      ],
    );
    return Semantics(
      label: text,
      child: ExcludeSemantics(
        child: LayoutBuilder(
          builder: (context, constraints) {
            final painter = _layoutParagraph(
              span,
              (
                widget.greeting,
                widget.name,
                widget.nameRange,
                widget.style,
                widget.nameColor,
              ),
              constraints,
              Directionality.of(context),
              MediaQuery.textScalerOf(context),
            );
            return AnimatedBuilder(
              animation: _arrival,
              builder: (context, _) {
                final reduced = AppMotion.reduce(context);
                final elapsed =
                    _arrival.value * _arrival.duration!.inMicroseconds;
                final progress = <double>[
                  for (var i = 0; i < text.characters.length; i++)
                    reduced
                        ? 1
                        : AppMotion.easeOut.transform(
                            ((elapsed -
                                        AppMotionFx
                                                .greetingCharStagger
                                                .inMicroseconds *
                                            i) /
                                    AppMotionFx.greetingChar.inMicroseconds)
                                .clamp(0.0, 1.0),
                          ),
                ];
                return CustomPaint(
                  size: Size(painter.width, painter.height),
                  painter: GreetingGlyphPainter(
                    paragraph: painter,
                    text: text,
                    italicStart:
                        widget.nameRange?.start ??
                        (widget.name == null
                            ? null
                            : widget.greeting.length + 2),
                    progress: progress,
                    fontSize: widget.style.fontSize ?? 32,
                    color: widget.style.color!,
                  ),
                );
              },
            );
          },
        ),
      ),
    );
  }
}

/// Paints clips from the same fully shaped paragraph for every grapheme.
class GreetingGlyphPainter extends CustomPainter {
  const GreetingGlyphPainter({
    required this.paragraph,
    required this.text,
    required this.italicStart,
    required this.progress,
    required this.fontSize,
    required this.color,
  });

  final TextPainter paragraph;
  final String text;
  final int? italicStart;

  /// Per-grapheme progress, exposed for motion tests.
  @visibleForTesting
  final List<double> progress;
  final double fontSize;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (progress.every((value) => value == 1)) {
      paragraph.paint(canvas, Offset.zero);
      return;
    }

    var offset = 0;
    var index = 0;
    for (final grapheme in text.characters) {
      final end = offset + grapheme.length;
      final boxes = paragraph.getBoxesForSelection(
        TextSelection(baseOffset: offset, extentOffset: end),
      );
      final value = progress[index];
      if (value > 0) {
        for (final box in boxes) {
          final rect = box.toRect();
          final pivot = rect.bottomCenter;
          canvas.save();
          canvas.translate(pivot.dx, pivot.dy);
          canvas.translate(0, .4 * fontSize * (1 - value));
          canvas.rotate(4 * math.pi / 180 * (1 - value));
          canvas.translate(-pivot.dx, -pivot.dy);
          final italicOverhang = italicStart != null && offset >= italicStart!
              ? .25 * fontSize
              : 0.0;
          final clip = Rect.fromLTRB(
            rect.left - italicOverhang,
            rect.top - 1,
            rect.right + italicOverhang,
            rect.bottom + 1,
          );
          canvas.clipRect(clip);
          canvas.saveLayer(
            clip.inflate(1),
            Paint()..color = color.withValues(alpha: value),
          );
          paragraph.paint(canvas, Offset.zero);
          canvas.restore();
          canvas.restore();
        }
      }
      offset = end;
      index++;
    }
  }

  @override
  bool shouldRepaint(covariant GreetingGlyphPainter oldDelegate) =>
      oldDelegate.text != text ||
      oldDelegate.italicStart != italicStart ||
      oldDelegate.progress != progress ||
      oldDelegate.color != color ||
      oldDelegate.fontSize != fontSize;
}
