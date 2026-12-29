// SPDX-License-Identifier: MIT
import '../../ui_block_render_args.dart';
import '../../ui_block_shell.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/typography.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import '../../../../../domain/ui_blocks/types/chart/chart.dart';
import 'ui_chart_painter.dart';

/// Native, local chart with touch, pointer, keyboard and spoken values.
class UiChart extends StatefulWidget {
  const UiChart({super.key, required this.block});
  final UiChartBlock block;
  @override
  State<UiChart> createState() => _UiChartState();
}

class _UiChartState extends State<UiChart> {
  int? _selected;
  final _tooltip = GlobalKey<TooltipState>();
  bool _focused = false;
  void _advance(int delta) => setState(() {
    _selected =
        ((_selected ?? -1) + delta) %
        (widget.block.labels.length * widget.block.series.length);
  });

  @override
  Widget build(BuildContext context) {
    final block = widget.block;
    final c = context.chroma;
    final colors = [
      c.accent,
      c.success,
      c.warning,
      c.pRouter,
      c.pGoogle,
      c.danger,
      c.pSelf,
      c.textSecondary,
    ];
    final format = NumberFormat.compact(
      locale: Localizations.localeOf(context).toLanguageTag(),
    );
    String value(double number) {
      final magnitude = number.abs();
      // Intl compact rounding cannot represent subnormal or huge doubles.
      final text = magnitude != 0 && (magnitude < .001 || magnitude >= 1e15)
          ? number.toStringAsExponential(2)
          : format.format(number);
      return '$text${block.unit == null ? '' : ' ${block.unit}'}';
    }

    String summary(int index) {
      final series = block.series[index ~/ block.labels.length];
      final category = index % block.labels.length;
      return '${series.name}: ${block.labels[category]} ${value(series.values[category])}';
    }

    final count = block.labels.length * block.series.length;
    final spoken = [
      for (var s = 0; s < block.series.length; s++)
        for (var i = 0; i < block.labels.length && i < 3; i++)
          summary(s * block.labels.length + i),
    ].join('; ');
    final selected = _selected;
    final pie = block.kind == UiChartKind.pie;
    return Semantics(
      label:
          '${block.title ?? AppLocalizations.of(context)!.uiBlockChart}. $spoken',
      value: summary(selected ?? 0),
      increasedValue: summary(((selected ?? -1) + 1) % count),
      decreasedValue: summary(((selected ?? -1) - 1) % count),
      onIncrease: () => _advance(1),
      onDecrease: () => _advance(-1),
      child: Focus(
        onFocusChange: (value) => setState(() => _focused = value),
        onKeyEvent: (_, event) {
          if (event is! KeyDownEvent) return KeyEventResult.ignored;
          if (event.logicalKey == LogicalKeyboardKey.arrowRight) {
            _advance(1);
          } else if (event.logicalKey == LogicalKeyboardKey.arrowLeft) {
            _advance(-1);
          } else {
            return KeyEventResult.ignored;
          }
          return KeyEventResult.handled;
        },
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            DecoratedBox(
              decoration: BoxDecoration(
                border: _focused ? Border.all(color: c.accentBorder) : null,
                borderRadius: AppRadius.rS,
              ),
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final size = Size(
                    constraints.maxWidth,
                    240 * MediaQuery.textScalerOf(context).scale(1),
                  );
                  final painter = UiChartPainter(
                    block: block,
                    colors: colors,
                    grid: c.borderSubtle,
                    textStyle: AppTypography.supporting.copyWith(
                      color: c.textSecondary,
                    ),
                    textScaler: MediaQuery.textScalerOf(context),
                    direction: Directionality.of(context),
                    formatValue: value,
                    selected: selected,
                  );
                  void select(Offset position) {
                    final next = painter.nearest(position, size);
                    setState(() => _selected = next);
                    if (next != null) {
                      WidgetsBinding.instance.addPostFrameCallback((_) {
                        if (mounted) {
                          _tooltip.currentState?.ensureTooltipVisible();
                        }
                      });
                    }
                  }

                  return Tooltip(
                    key: _tooltip,
                    triggerMode: TooltipTriggerMode.manual,
                    message: selected == null ? '' : summary(selected),
                    child: MouseRegion(
                      onHover: (event) => select(event.localPosition),
                      child: GestureDetector(
                        onTapDown: (event) => select(event.localPosition),
                        child: CustomPaint(size: size, painter: painter),
                      ),
                    ),
                  );
                },
              ),
            ),
            if (pie || block.series.length > 1) ...[
              const SizedBox(height: AppSpacing.s),
              Wrap(
                spacing: AppSpacing.m,
                runSpacing: AppSpacing.s,
                children: [
                  for (
                    var i = 0;
                    i < (pie ? block.labels.length : block.series.length);
                    i++
                  )
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        SizedBox.square(
                          dimension: AppSpacing.s,
                          child: ColoredBox(color: colors[i]),
                        ),
                        const SizedBox(width: AppSpacing.xs),
                        Flexible(
                          child: Text(
                            pie ? block.labels[i] : block.series[i].name,
                            style: AppTypography.supporting.copyWith(
                              color: c.textSecondary,
                            ),
                          ),
                        ),
                      ],
                    ),
                ],
              ),
            ],
            if (selected != null) ...[
              const SizedBox(height: AppSpacing.s),
              Text(summary(selected), style: AppTypography.supporting),
            ],
          ],
        ),
      ),
    );
  }
}

/// Registry entry with the shared answer card header and spacing.
Widget buildUiBlock(UiBlockRenderArgs args) => UiBlockShell(
  title: args.block.title,
  child: UiChart(block: args.block as UiChartBlock),
);
