// SPDX-License-Identifier: MIT
import '../../ui_block_render_args.dart';
import '../../ui_block_shell.dart';
import '../../../answer_horizontal_scroll.dart';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/typography.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import '../../../../../domain/ui_blocks/types/table/table.dart';

/// Scrollable table with stable numeric or lexical three-state sorting.
class UiTable extends StatefulWidget {
  const UiTable({super.key, required this.block});
  final UiTableBlock block;
  @override
  State<UiTable> createState() => _UiTableState();
}

class _UiTableState extends State<UiTable> {
  final _horizontal = ScrollController();

  @override
  void dispose() {
    _horizontal.dispose();
    super.dispose();
  }

  int? _column;
  bool _ascending = true;
  bool _numeric(int column) => widget.block.rows
      .where((row) => row[column] != null)
      .every((row) => row[column] is num);
  @override
  Widget build(BuildContext context) {
    final indexes = List.generate(widget.block.rows.length, (i) => i);
    final column = _column;
    if (column != null) {
      final numeric = _numeric(column);
      indexes.sort((a, b) {
        final left = widget.block.rows[a][column];
        final right = widget.block.rows[b][column];
        final order = left == null
            ? (right == null ? 0 : -1)
            : right == null
            ? 1
            : numeric
            ? (left as num).compareTo(right as num)
            : left.toString().compareTo(right.toString());
        return order == 0 ? a.compareTo(b) : (_ascending ? order : -order);
      });
    }
    return Semantics(
      label: widget.block.title ?? AppLocalizations.of(context)!.uiBlockTable,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: widget.block.rows.length > 12 ? 480 : double.infinity,
        ),
        child: SingleChildScrollView(
          child: LayoutBuilder(
            builder: (context, constraints) {
              final scaler = MediaQuery.textScalerOf(context);
              final direction = Directionality.of(context);
              final c = context.chroma;
              // Keep the native sort controls while matching MarkdownAnswerTable.
              final headingStyle = AppTypography.mono.copyWith(
                fontSize: 10.5,
                fontWeight: FontWeight.w500,
                letterSpacing: .7,
                color: c.textTertiary,
              );
              final cellStyle = AppTypography.settingsTitle.copyWith(
                fontWeight: FontWeight.w400,
                color: c.textSecondary,
                fontFeatures: const [FontFeature.tabularFigures()],
              );
              const sortWidth = 18.0;
              const padding = AppSpacing.xl;
              double measure(String text, TextStyle style, {double? width}) {
                final painter = TextPainter(
                  text: TextSpan(text: text, style: style),
                  textDirection: direction,
                  textScaler: scaler,
                )..layout(maxWidth: width ?? double.infinity);
                final result = width == null
                    ? painter.minIntrinsicWidth.ceilToDouble()
                    : painter.height;
                painter.dispose();
                return result;
              }

              final widths = [
                for (var i = 0; i < widget.block.columns.length; i++)
                  math.max(
                    AppLayout.hitTarget,
                    math.max(
                          measure(
                                widget.block.columns[i].label.toUpperCase(),
                                headingStyle,
                              ) +
                              sortWidth,
                          widget.block.rows.fold<double>(
                            0,
                            (width, row) => math.max(
                              width,
                              measure(
                                row[i]?.toString() ?? '—',
                                i == 0
                                    ? cellStyle.copyWith(
                                        fontWeight: FontWeight.w600,
                                      )
                                    : cellStyle,
                              ),
                            ),
                          ),
                        ) +
                        padding,
                  ),
              ];
              final minimum = widths.fold<double>(0, (a, b) => a + b);
              final extra =
                  math.max(0, constraints.maxWidth - minimum) / widths.length;
              for (var i = 0; i < widths.length; i++) {
                widths[i] += extra;
              }
              var headingHeight = AppLayout.hitTarget;
              for (var i = 0; i < widths.length; i++) {
                headingHeight = math.max(
                  headingHeight,
                  measure(
                        widget.block.columns[i].label.toUpperCase(),
                        headingStyle,
                        width: widths[i] - padding - sortWidth - AppSpacing.xs,
                      ) +
                      AppSpacing.l,
                );
              }
              return AnswerHorizontalScroll(
                controller: _horizontal,
                overflows: minimum > constraints.maxWidth,
                child: SizedBox(
                  width: math.max(minimum, constraints.maxWidth),
                  child: DataTable(
                    headingRowHeight: headingHeight,
                    headingTextStyle: headingStyle,
                    dataTextStyle: cellStyle,
                    headingRowColor: WidgetStatePropertyAll(c.surfaceRaised),
                    dataRowMinHeight: AppLayout.hitTarget,
                    dataRowMaxHeight: double.infinity,
                    horizontalMargin: AppSpacing.m,
                    columnSpacing: AppSpacing.xl,
                    dividerThickness: 1,
                    border: TableBorder(
                      horizontalInside: BorderSide(
                        color: context.chroma.borderSubtle,
                      ),
                    ),
                    sortColumnIndex: _column,
                    sortAscending: _ascending,
                    columns: [
                      for (var i = 0; i < widget.block.columns.length; i++)
                        DataColumn(
                          columnWidth: FixedColumnWidth(widths[i]),
                          label: Semantics(
                            hint: AppLocalizations.of(
                              context,
                            )!.uiBlockSortBy(widget.block.columns[i].label),
                            child: SizedBox(
                              width: widths[i] - padding - sortWidth,
                              child: Tooltip(
                                message: widget.block.columns[i].label,
                                // Mono tracking paints beyond its advance.
                                // Leave room before the sort glyph.
                                child: Padding(
                                  padding: const EdgeInsetsDirectional.only(
                                    end: AppSpacing.xs,
                                  ),
                                  child: Text(
                                    widget.block.columns[i].label.toUpperCase(),
                                    semanticsLabel:
                                        widget.block.columns[i].label,
                                    textAlign:
                                        _numeric(i) ||
                                            widget.block.columns[i].align ==
                                                UiColumnAlign.end
                                        ? TextAlign.end
                                        : TextAlign.start,
                                    softWrap: true,
                                  ),
                                ),
                              ),
                            ),
                          ),
                          numeric:
                              _numeric(i) ||
                              widget.block.columns[i].align ==
                                  UiColumnAlign.end,
                          onSort: (index, _) => setState(() {
                            if (_column != index) {
                              _column = index;
                              _ascending = true;
                            } else if (_ascending) {
                              _ascending = false;
                            } else {
                              _column = null;
                            }
                          }),
                        ),
                    ],
                    rows: [
                      for (final index in indexes)
                        DataRow(
                          key: ValueKey(index),
                          cells: [
                            for (
                              var cell = 0;
                              cell < widget.block.columns.length;
                              cell++
                            )
                              DataCell(
                                ConstrainedBox(
                                  constraints: const BoxConstraints(),
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(
                                      vertical: AppSpacing.s,
                                    ),
                                    child: Text(
                                      widget.block.rows[index][cell]
                                              ?.toString() ??
                                          '—',
                                      softWrap: true,
                                      style: cell == 0
                                          ? cellStyle.copyWith(
                                              fontWeight: FontWeight.w600,
                                              color: c.textPrimary,
                                            )
                                          : cellStyle,
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}

/// Registry entry with the shared answer card header and spacing.
Widget buildUiBlock(UiBlockRenderArgs args) => UiBlockShell(
  title: args.block.title,
  padding: args.block.title == null
      ? EdgeInsets.zero
      : const EdgeInsets.only(top: AppSpacing.m),
  child: UiTable(block: args.block as UiTableBlock),
);
