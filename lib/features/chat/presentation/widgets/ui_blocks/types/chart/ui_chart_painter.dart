// SPDX-License-Identifier: MIT
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:unboundchat/core/config/spacing.dart';
import '../../../../../domain/ui_blocks/types/chart/chart.dart';

/// Paints normalized coordinates so even very large finite data stays safe.
class UiChartPainter extends CustomPainter {
  UiChartPainter({
    required this.block,
    required this.colors,
    required this.grid,
    required this.textStyle,
    required this.textScaler,
    required this.direction,
    required this.formatValue,
    required this.selected,
  });
  final UiChartBlock block;
  final List<Color> colors;
  final Color grid;
  final TextStyle textStyle;
  final TextScaler textScaler;
  final TextDirection direction;
  final String Function(double) formatValue;
  final int? selected;

  late final double _magnitude = block.series
      .expand((s) => s.values)
      .fold<double>(0, (a, b) => math.max(a, b.abs()));
  double get _scale => _magnitude == 0 ? 1 : _magnitude;

  bool get _stacked =>
      block.stacked &&
      (block.kind == UiChartKind.bar || block.kind == UiChartKind.area);
  late final _bounds = _range();

  (double, double, double) _range() {
    var low = 0.0;
    var high = 0.0;
    for (var i = 0; i < block.labels.length; i++) {
      var positive = 0.0;
      var negative = 0.0;
      for (final series in block.series) {
        final value = series.values[i] / _scale;
        if (_stacked) {
          if (value >= 0) {
            positive += value;
          } else {
            negative += value;
          }
        } else {
          high = math.max(high, value);
          low = math.min(low, value);
        }
      }
      high = math.max(high, positive);
      low = math.min(low, negative);
    }
    if (high == low) high = low + 1;
    // A power-of-ten step gives three to five readable grid lines.
    final raw = (high - low) / 3;
    final exponent = ((math.log(raw) + math.log(_scale)) / math.ln10)
        .floor()
        .clamp(-323, 308);
    final power = math.pow(10.0, exponent).toDouble() / _scale;
    final fraction = raw / power;
    final step =
        (fraction <= 1
            ? 1
            : fraction <= 2
            ? 2
            : fraction <= 5
            ? 5
            : 10) *
        power;
    return ((low / step).floor() * step, (high / step).ceil() * step, step);
  }

  Rect _plot(Size size) => Rect.fromLTRB(
    math.min(size.width * .32, textScaler.scale(72)),
    AppSpacing.m,
    size.width - AppSpacing.m,
    size.height - textScaler.scale(24) - AppSpacing.s,
  );
  double _base(int series, int category) {
    if (!_stacked) return 0;
    final positive = block.series[series].values[category] >= 0;
    var base = 0.0;
    for (var s = 0; s < series; s++) {
      final value = block.series[s].values[category];
      if ((value >= 0) == positive) base += value / _scale;
    }
    return base;
  }

  Offset _point(int series, int category, Size size, {bool base = false}) {
    final plot = _plot(size);
    final (low, high, _) = _bounds;
    final step = plot.width / block.labels.length;
    var x = plot.left + step * (category + .5);
    if (block.kind == UiChartKind.bar && !_stacked) {
      x +=
          (series - (block.series.length - 1) / 2) *
          step *
          .8 /
          block.series.length;
    }
    final value =
        _base(series, category) +
        (base ? 0 : block.series[series].values[category] / _scale);
    return Offset(x, plot.bottom - (value - low) / (high - low) * plot.height);
  }

  /// Finds a pie slice, bar, or nearest line point for pointer inspection.
  int? nearest(Offset position, Size size) {
    if (block.kind == UiChartKind.pie) {
      final delta = position - size.center(Offset.zero);
      final radius = math.min(size.width, size.height) * .38;
      if (delta.distance > radius || delta.distance < radius * .55) return null;
      var angle =
          (math.atan2(delta.dy, delta.dx) + math.pi / 2) % (math.pi * 2);
      final values = block.series.single.values;
      final total = values.fold<double>(0, (a, b) => a + b / _scale);
      for (var i = 0; i < values.length; i++) {
        final sweep = values[i] / _scale / total * math.pi * 2;
        if (angle < sweep) return i;
        angle -= sweep;
      }
      return values.length - 1;
    }
    if (!_plot(size).contains(position)) return null;
    var distance = double.infinity;
    int? nearest;
    for (var s = 0; s < block.series.length; s++) {
      for (var i = 0; i < block.labels.length; i++) {
        final point = _point(s, i, size);
        final base = _point(s, i, size, base: true);
        final candidate = block.kind == UiChartKind.bar
            ? Offset(
                point.dx,
                position.dy.clamp(
                  math.min(point.dy, base.dy),
                  math.max(point.dy, base.dy),
                ),
              )
            : point;
        final d = (candidate - position).distanceSquared;
        if (d < distance) {
          distance = d;
          nearest = s * block.labels.length + i;
        }
      }
    }
    return nearest;
  }

  void _text(
    Canvas canvas,
    String text,
    Offset at,
    double width, {
    bool end = false,
    bool center = false,
  }) {
    final painter = TextPainter(
      text: TextSpan(text: text, style: textStyle),
      textDirection: direction,
      textScaler: textScaler,
      maxLines: 1,
      ellipsis: '…',
    )..layout(maxWidth: math.max(0, width));
    painter.paint(
      canvas,
      Offset(
        end
            ? at.dx - painter.width
            : center
            ? at.dx - painter.width / 2
            : at.dx,
        at.dy,
      ),
    );
    painter.dispose();
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (block.kind == UiChartKind.pie) {
      final center = size.center(Offset.zero);
      final radius = math.min(size.width, size.height) * .38;
      final rect = Rect.fromCircle(center: center, radius: radius * .775);
      final values = block.series.single.values;
      final total = values.fold<double>(0, (a, b) => a + b / _scale);
      var start = -math.pi / 2;
      for (var i = 0; i < values.length; i++) {
        final sweep = values[i] / _scale / total * math.pi * 2;
        canvas.drawArc(
          rect,
          start,
          sweep,
          false,
          Paint()
            ..color = colors[i]
            ..style = PaintingStyle.stroke
            ..strokeWidth = radius * (selected == i ? .5 : .45),
        );
        start += sweep;
      }
      return;
    }
    final plot = _plot(size);
    final (low, high, tick) = _bounds;
    final intervals = ((high - low) / tick).round();
    for (var i = 0; i <= intervals; i++) {
      final y = plot.bottom - plot.height * i / intervals;
      canvas.drawLine(
        Offset(plot.left, y),
        Offset(plot.right, y),
        Paint()..color = grid,
      );
      final value = (low + tick * i) * _scale;
      _text(
        canvas,
        value == 0 ? '0' : (value.isFinite ? formatValue(value) : '—'),
        Offset(plot.left - AppSpacing.s, y - textScaler.scale(8)),
        plot.left - AppSpacing.s,
        end: true,
      );
    }
    final slotWidth = plot.width / block.labels.length;
    for (var i = 0; i < block.labels.length; i++) {
      final x = plot.left + slotWidth * (i + .5);
      final label = TextPainter(
        text: TextSpan(text: block.labels[i], style: textStyle),
        textDirection: direction,
        textScaler: textScaler,
      )..layout();
      // Every category keeps its slot. Only labels wider than that slot
      // need ellipsis; a fixed character budget used to hide short labels.
      final width = math.min(
        label.width,
        math.max(0.0, slotWidth - AppSpacing.xs),
      );
      label.dispose();
      _text(
        canvas,
        block.labels[i],
        Offset(x, plot.bottom + AppSpacing.s),
        width,
        center: true,
      );
    }
    for (var s = 0; s < block.series.length; s++) {
      final paint = Paint()
        ..color = colors[s]
        ..strokeWidth = 2;
      final path = Path();
      for (var i = 0; i < block.labels.length; i++) {
        final point = _point(s, i, size);
        final base = _point(s, i, size, base: true);
        if (block.kind == UiChartKind.bar) {
          final width =
              plot.width /
              block.labels.length *
              .8 /
              (_stacked ? 1 : block.series.length);
          canvas.drawRect(
            Rect.fromLTRB(
              point.dx - width / 2,
              math.min(point.dy, base.dy),
              point.dx + width / 2,
              math.max(point.dy, base.dy),
            ),
            paint,
          );
        } else {
          if (i == 0) {
            path.moveTo(point.dx, point.dy);
          } else {
            path.lineTo(point.dx, point.dy);
          }
          canvas.drawCircle(
            point,
            selected == s * block.labels.length + i ? 5 : 3,
            paint,
          );
        }
        if (selected == s * block.labels.length + i &&
            block.kind == UiChartKind.bar) {
          canvas.drawCircle(point, 4, Paint()..color = colors[s]);
        }
      }
      if (block.kind == UiChartKind.area) {
        final area = Path.from(path);
        for (var i = block.labels.length - 1; i >= 0; i--) {
          final base = _point(s, i, size, base: true);
          area.lineTo(base.dx, base.dy);
        }
        area.close();
        canvas.drawPath(
          area,
          Paint()..color = colors[s].withValues(alpha: .18),
        );
      }
      if (block.kind != UiChartKind.bar) {
        canvas.drawPath(path, paint..style = PaintingStyle.stroke);
      }
    }
  }

  @override
  bool shouldRepaint(UiChartPainter oldDelegate) => true;
}
