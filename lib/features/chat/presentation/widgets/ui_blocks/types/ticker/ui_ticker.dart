// SPDX-License-Identifier: MIT
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/typography.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import '../../../../../domain/ui_blocks/types/ticker/ticker.dart';
import '../../ui_block_render_args.dart';
import '../../ui_block_shell.dart';

/// A quiet quote card; arrows and signs carry meaning without color.
class UiTicker extends StatelessWidget {
  const UiTicker({super.key, required this.block});
  final UiTickerBlock block;

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    final locale = Localizations.localeOf(context).toString();
    final tone = !block.hasChange
        ? c.textSecondary
        : block.isDown
        ? c.danger
        : c.success;
    final supporting = AppTypography.supporting.copyWith(
      color: c.textSecondary,
    );
    return UiBlockShell(
      title: block.symbol,
      kicker: block.range,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(block.name, style: supporting),
          const SizedBox(height: AppSpacing.m),
          Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Flexible(
                child: Text(
                  _price(locale),
                  style: AppTypography.proPriceSerif.copyWith(
                    color: c.textPrimary,
                  ),
                ),
              ),
              const SizedBox(width: AppSpacing.xs),
              Text(block.currency, style: supporting),
            ],
          ),
          if (block.hasChange) ...[
            const SizedBox(height: AppSpacing.s),
            Text(
              block.changeText,
              style: AppTypography.rowTitle.copyWith(color: tone),
            ),
          ],
          if (block.series.isNotEmpty) ...[
            const SizedBox(height: AppSpacing.l),
            ExcludeSemantics(
              // The quote, change and time remain the accessible source facts.
              child: SizedBox(
                height: AppSpacing.xxl * 2,
                child: CustomPaint(
                  painter: _Sparkline(block.series, tone, c.borderSubtle),
                ),
              ),
            ),
          ],
          if (block.stats.isNotEmpty) ...[
            const SizedBox(height: AppSpacing.l),
            Divider(height: 1, color: c.borderSubtle),
            const SizedBox(height: AppSpacing.m),
            LayoutBuilder(
              builder: (context, size) {
                final available =
                    size.maxWidth / MediaQuery.textScalerOf(context).scale(1);
                final columns = math.min(
                  block.stats.length,
                  available < 300
                      ? 1
                      : available < 520
                      ? 2
                      : 4,
                );
                return Wrap(
                  spacing: AppSpacing.m,
                  runSpacing: AppSpacing.m,
                  children: [
                    for (final stat in block.stats)
                      SizedBox(
                        width:
                            (size.maxWidth - AppSpacing.m * (columns - 1)) /
                            columns,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(stat.label, style: supporting),
                            SingleChildScrollView(
                              scrollDirection: Axis.horizontal,
                              child: Text(
                                stat.value,
                                maxLines: 1,
                                style: AppTypography.rowTitle.copyWith(
                                  color: c.textPrimary,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                  ],
                );
              },
            ),
          ],
          const SizedBox(height: AppSpacing.l),
          Text(
            [
              AppLocalizations.of(context)!.uiDataAsOf(_asOf(locale)),
              if (block.source != null) block.source!,
            ].join(' · '),
            style: supporting,
          ),
        ],
      ),
    );
  }

  String _price(String locale) {
    if (block.price != 0 && block.price.abs() < 0.00005) {
      // Four decimals would erase this quote. Convert before localizing so
      // subnormal doubles cannot underflow during exponent calculation.
      final parts = block.price.toStringAsExponential(3).split('e');
      final mantissa = NumberFormat(
        '0.###',
        locale,
      ).format(double.parse(parts.first));
      final exponent = NumberFormat('0', locale).format(int.parse(parts.last));
      return '${mantissa}E$exponent';
    }
    final raw = tickerNumber(block.price);
    final precision = raw.contains('.') ? raw.split('.').last.length : 2;
    final format = NumberFormat.decimalPattern(locale)
      ..minimumFractionDigits = precision.clamp(2, 4)
      ..maximumFractionDigits = precision.clamp(2, 4);
    return format.format(block.price);
  }

  String _asOf(String locale) {
    final instant = DateTime.parse(block.asOf);
    // Keep the source clock time. DateTime.parse otherwise normalizes to UTC.
    final wall = DateTime.parse(
      block.asOf.replaceFirst(RegExp(r'(Z|[+-]\d{2}:\d{2})$'), 'Z'),
    );
    final offset = wall.difference(instant);
    final now = DateTime.now().toUtc().add(offset);
    final today =
        wall.year == now.year && wall.month == now.month && wall.day == now.day;
    final format = today
        ? DateFormat.Hm(locale)
        : DateFormat.MMMd(locale).addPattern('Hm', ', ');
    final time = format.format(wall);
    if (offset == instant.toLocal().timeZoneOffset) return time;
    final minutes = offset.inMinutes.abs();
    final hours = minutes ~/ 60;
    final remainder = minutes % 60;
    final zone =
        '${offset.isNegative ? '-' : '+'}$hours'
        '${remainder == 0 ? '' : ':${remainder.toString().padLeft(2, '0')}'}';
    return '$time UTC$zone';
  }
}

class _Sparkline extends CustomPainter {
  const _Sparkline(this.values, this.tone, this.baseline);
  final List<double> values;
  final Color tone, baseline;

  @override
  void paint(Canvas canvas, Size size) {
    if (values.isEmpty) return;
    // Normalize before subtracting so even finite extreme values cannot overflow.
    final scale = values.fold<double>(1, (n, v) => math.max(n, v.abs()));
    final normalized = values.map((v) => v / scale).toList();
    final low = normalized.reduce(math.min);
    final high = normalized.reduce(math.max);
    double y(double value) => high == low
        ? size.height / 2
        : AppSpacing.xs +
              (high - value) / (high - low) * (size.height - AppSpacing.s);
    canvas.drawLine(
      Offset(0, y(normalized.first)),
      Offset(size.width, y(normalized.first)),
      Paint()
        ..color = baseline
        ..strokeWidth = 1,
    );
    final path = Path();
    for (var i = 0; i < normalized.length; i++) {
      final point = Offset(
        normalized.length == 1
            ? size.width / 2
            : i * size.width / (normalized.length - 1),
        y(normalized[i]),
      );
      if (i == 0) {
        path.moveTo(point.dx, point.dy);
      } else {
        path.lineTo(point.dx, point.dy);
      }
      if (normalized.length == 1) {
        canvas.drawCircle(point, 2, Paint()..color = tone);
      }
    }
    canvas.drawPath(
      path,
      Paint()
        ..color = tone
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2
        ..strokeJoin = StrokeJoin.round
        ..strokeCap = StrokeCap.round,
    );
  }

  @override
  bool shouldRepaint(covariant _Sparkline oldDelegate) =>
      oldDelegate.values != values ||
      oldDelegate.tone != tone ||
      oldDelegate.baseline != baseline;
}

Widget buildUiBlock(UiBlockRenderArgs args) =>
    UiTicker(block: args.block as UiTickerBlock);
