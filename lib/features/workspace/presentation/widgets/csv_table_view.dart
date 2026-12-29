// SPDX-License-Identifier: MIT
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/platform_ui.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';

/// Maximum width of a CSV preview, including its eagerly built header.
const csvPreviewMaximumColumns = 64;

/// Maximum rectangular cells, including padding in ragged rows.
const csvPreviewMaximumCells = 20000;

/// Maximum rows of a CSV preview, including the header.
const csvPreviewMaximumRows = 5000;

/// Bounded parsed cells and whether the original source extends beyond them.
class DelimitedPreview {
  /// Creates the bounded preview and its truncation evidence.
  const DelimitedPreview(this.rows, this.truncated, this.cellLimitReached);

  /// Retained rows, with the first row used as the header.
  final List<List<String>> rows;

  /// Whether any source rows or fields were omitted.
  final bool truncated;

  /// Whether width or total cell bounds omitted content.
  final bool cellLimitReached;
}

/// Parses RFC 4180 fields with bounded rows, columns and retained cells.
List<List<String>> parseDelimited(
  String text, {
  String separator = ',',
  int maxRows = csvPreviewMaximumRows,
}) => parseDelimitedPreview(text, separator: separator, maxRows: maxRows).rows;

/// Quoted separators, doubled quotes and newlines remain meaningful even in
/// discarded columns, without allocating strings for those fields.
DelimitedPreview parseDelimitedPreview(
  String text, {
  String separator = ',',
  int maxRows = csvPreviewMaximumRows,
}) {
  if (maxRows < 1) throw ArgumentError.value(maxRows, 'maxRows');
  final rowLimit = math.min(maxRows, csvPreviewMaximumRows);
  final rows = <List<String>>[];
  var row = <String>[];
  final field = StringBuffer();
  var quoted = false;
  var fieldStarted = false;
  var cells = 0;
  var truncated = false;
  var cellLimitReached = false;

  DelimitedPreview finish() {
    final columns = rows.fold<int>(0, (n, r) => math.max(n, r.length));
    final limit = columns == 0 ? 0 : csvPreviewMaximumCells ~/ columns;
    if (rows.length > limit) {
      rows.removeRange(limit, rows.length);
      cellLimitReached = true;
    }
    return DelimitedPreview(
      rows,
      truncated || cellLimitReached,
      cellLimitReached,
    );
  }

  bool endField() {
    if (row.length >= csvPreviewMaximumColumns) {
      cellLimitReached = true;
    } else if (cells >= csvPreviewMaximumCells) {
      cellLimitReached = true;
      return false;
    } else {
      row.add(field.toString());
      cells++;
    }
    field.clear();
    fieldStarted = false;
    return true;
  }

  for (var i = text.startsWith('﻿') ? 1 : 0; i < text.length; i++) {
    final char = text[i];
    final keep = row.length < csvPreviewMaximumColumns;
    if (quoted) {
      if (char == '"') {
        if (i + 1 < text.length && text[i + 1] == '"') {
          if (keep) field.write('"');
          i++;
        } else {
          quoted = false;
        }
      } else if (keep) {
        field.write(char);
      }
      continue;
    }
    if (char == '"' && !fieldStarted) {
      quoted = true;
      fieldStarted = true;
    } else if (char == separator) {
      if (!endField()) {
        if (row.isNotEmpty) rows.add(row);
        return finish();
      }
    } else if (char == '\n' || char == '\r') {
      if (char == '\r' && i + 1 < text.length && text[i + 1] == '\n') i++;
      final complete = endField();
      if (row.isNotEmpty) rows.add(row);
      row = <String>[];
      if (!complete || rows.length >= rowLimit) {
        truncated = i + 1 < text.length;
        return finish();
      }
    } else {
      if (keep) field.write(char);
      fieldStarted = true;
    }
  }
  if (fieldStarted || field.isNotEmpty || row.isNotEmpty) {
    endField();
    if (row.isNotEmpty) rows.add(row);
  }
  return finish();
}

final RegExp _numeric = RegExp(r'^[-+]?[\d\s.,]*\d[\d\s.,]*%?$');

/// A CSV file as a table: a pinned header row, lazily built body rows,
/// numbers in right-aligned mono, and sideways scrolling for wide sheets.
class CsvTableView extends StatelessWidget {
  /// Creates a table over already parsed [rows]; the first row is the header.
  const CsvTableView({
    super.key,
    required this.rows,
    this.truncated = false,
    this.cellLimitReached = false,
  });

  /// Parsed rows, header first.
  final List<List<String>> rows;

  /// Whether source cells past the display limits were left out.
  final bool truncated;

  /// Whether columns or total cells, rather than only rows, were bounded.
  final bool cellLimitReached;

  static const double _minColumn = 72;
  static const double _maxColumn = 280;
  static const double _charWidth = 7.4;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    if (rows.isEmpty) {
      return Center(
        child: Text(
          l10n.runtimeHomeEmptyFile,
          style: AppTypography.supporting.copyWith(color: chroma.textTertiary),
        ),
      );
    }
    final boundedRows = rows.take(csvPreviewMaximumRows).toList();
    final sourceColumns = boundedRows.fold<int>(
      0,
      (count, row) => math.max(count, row.length),
    );
    final columns = math.min(sourceColumns, csvPreviewMaximumColumns);
    final rowLimit = columns == 0
        ? csvPreviewMaximumRows
        : csvPreviewMaximumCells ~/ columns;
    final shown = boundedRows.take(rowLimit).toList();
    final limitedCells =
        cellLimitReached ||
        sourceColumns > columns ||
        boundedRows.length > shown.length;
    final limited = truncated || limitedCells || rows.length > shown.length;
    final sample = shown.take(200).toList();
    final scale = MediaQuery.textScalerOf(context).scale(1);
    final widths = List<double>.generate(columns, (column) {
      final longest = sample.fold<int>(
        0,
        (length, row) =>
            column < row.length ? math.max(length, row[column].length) : length,
      );
      return ((longest * _charWidth + AppSpacing.l * 2) * scale).clamp(
        _minColumn,
        _maxColumn * scale,
      );
    });
    final numericColumn = List<bool>.generate(columns, (column) {
      final values = sample
          .skip(1)
          .where((row) => column < row.length && row[column].trim().isNotEmpty)
          .map((row) => row[column].trim())
          .toList();
      return values.isNotEmpty && values.every(_numeric.hasMatch);
    });
    final totalWidth = widths.fold<double>(0, (sum, width) => sum + width);
    final header = shown.first;
    final body = shown.skip(1).toList();

    Widget cells(List<String> row, {required bool isHeader}) => Row(
      children: [
        for (var column = 0; column < columns; column++)
          Container(
            width: widths[column],
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.m,
              vertical: AppSpacing.s,
            ),
            alignment: numericColumn[column]
                ? AlignmentDirectional.centerEnd
                : AlignmentDirectional.centerStart,
            child: Text(
              column < row.length ? row[column] : '',
              maxLines: isHeader ? 2 : 3,
              overflow: TextOverflow.ellipsis,
              style: isHeader
                  ? AppTypography.sectionHeader.copyWith(
                      color: chroma.textSecondary,
                      fontSize: 11,
                    )
                  : numericColumn[column]
                  ? AppTypography.metaMono.copyWith(
                      color: chroma.textPrimary,
                      fontSize: 12.5,
                    )
                  : AppTypography.supporting.copyWith(
                      color: chroma.textPrimary,
                      fontSize: 13,
                    ),
            ),
          ),
      ],
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        final width = math.max(totalWidth, constraints.maxWidth);
        return Scrollbar(
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: SizedBox(
              width: width,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Container(
                    decoration: BoxDecoration(
                      color: chroma.surfaceRaised,
                      border: Border(
                        bottom: BorderSide(color: chroma.borderStrong),
                      ),
                    ),
                    child: Semantics(
                      header: true,
                      child: cells(header, isHeader: true),
                    ),
                  ),
                  Expanded(
                    child: _desktopSelection(
                      ListView.builder(
                        key: const ValueKey('runtimeHome.csvRows'),
                        itemCount: body.length + (limited ? 1 : 0),
                        itemBuilder: (context, index) {
                          if (index == body.length) {
                            return _rowSelection(
                              Padding(
                                padding: const EdgeInsets.all(AppSpacing.l),
                                child: Text(
                                  limitedCells
                                      ? l10n.agentWorkspaceFilesPreviewTruncated
                                      : l10n.runtimeHomeTableTruncated(
                                          body.length,
                                        ),
                                  style: AppTypography.supporting.copyWith(
                                    color: chroma.textTertiary,
                                  ),
                                ),
                              ),
                            );
                          }
                          return _rowSelection(
                            DecoratedBox(
                              decoration: BoxDecoration(
                                color: index.isOdd
                                    ? chroma.surface
                                    : Colors.transparent,
                                border: Border(
                                  bottom: BorderSide(
                                    color: chroma.borderSubtle,
                                  ),
                                ),
                              ),
                              child: cells(body[index], isHeader: false),
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

// Mobile regions own only laid-out cells, never the lazy list's changing rows.
Widget _rowSelection(Widget child) =>
    PlatformUI.isDesktop ? child : SelectionArea(child: child);

Widget _desktopSelection(Widget child) =>
    PlatformUI.isDesktop ? SelectionArea(child: child) : child;
