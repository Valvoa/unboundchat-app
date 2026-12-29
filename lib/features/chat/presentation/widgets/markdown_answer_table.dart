// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:gpt_markdown/custom_widgets/markdown_config.dart';
import 'package:gpt_markdown/gpt_markdown.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/utils/markdown_plain_text.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/linear_markdown_components.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../data/providers/chat_utility_providers.dart';
import 'answer_horizontal_scroll.dart';
import 'markdown_raw_source.dart';

/// Mostly numeric columns align amounts even when one row says "Free".
/// Text is only a label; it never becomes a numeric zero.
bool markdownNumericColumn(Iterable<String> cells) {
  final values = cells
      .map(markdownInlineText)
      .map((v) => v.trim())
      .where((v) => v.isNotEmpty && v != '—' && v != '-')
      .toList();
  if (values.isEmpty) return false;
  final amount = RegExp(
    r'^[+−-]?(?:[$€£¥₹]\s*)?\d+(?:[.,\s\u00a0]\d+)*(?:\s*[%$€£¥₹])?$',
  );
  return values.where(amount.hasMatch).length / values.length >= .6;
}

/// RFC 4180 escaping. Copy uses source text, before any layout-only ZWSP.
String markdownTableCsv(List<CustomTableRow> rows) => rows
    .map(
      (row) => row.fields
          .map((field) {
            final value = markdownInlineText(field.data.trim());
            return RegExp('[,"\\r\\n]').hasMatch(value)
                ? '"${value.replaceAll('"', '""')}"'
                : value;
          })
          .join(','),
    )
    .join('\r\n');

/// Quiet Markdown table card; native `ui` tables have their own renderer.
class MarkdownAnswerTable extends ConsumerStatefulWidget {
  const MarkdownAnswerTable({
    super.key,
    required this.rows,
    required this.config,
    this.expanded = false,
  });
  final List<CustomTableRow> rows;
  final GptMarkdownConfig config;
  final bool expanded;
  @override
  ConsumerState<MarkdownAnswerTable> createState() =>
      _MarkdownAnswerTableState();
}

class _MarkdownAnswerTableState extends ConsumerState<MarkdownAnswerTable> {
  final _scroll = ScrollController();
  bool _fadeStart = false;
  bool _fadeEnd = false;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_edges);
    WidgetsBinding.instance.addPostFrameCallback((_) => _edges());
  }

  void _edges() {
    if (!mounted || !_scroll.hasClients) return;
    final start = _scroll.position.pixels > .5;
    final end = _scroll.position.extentAfter > .5;
    if (start != _fadeStart || end != _fadeEnd) {
      setState(() {
        _fadeStart = start;
        _fadeEnd = end;
      });
    }
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _copy() async {
    final l10n = AppLocalizations.of(context)!;
    try {
      await ref
          .read(chatClipboardControllerProvider)
          .copyPlainText(markdownTableCsv(widget.rows));
      if (mounted) AppFeedback.success(context, l10n.copiedToClipboard);
    } catch (error) {
      if (mounted) AppFeedback.error(context, l10n.unknownError);
    }
  }

  void _expand() {
    unawaited(
      showAppSheet<void>(
        context: context,
        isScrollControlled: true,
        constraints: BoxConstraints(
          maxWidth: MediaQuery.sizeOf(context).width,
          maxHeight: MediaQuery.sizeOf(context).height - AppSpacing.xxl,
        ),
        builder: (context) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(AppSpacing.l),
            child: SizedBox(
              height: MediaQuery.sizeOf(context).height - AppSpacing.xxl,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Align(
                    alignment: AlignmentDirectional.centerEnd,
                    child: CloseButton(),
                  ),
                  Flexible(
                    child: SingleChildScrollView(
                      child: MarkdownAnswerTable(
                        rows: widget.rows,
                        config: widget.config,
                        expanded: true,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    final l10n = AppLocalizations.of(context)!;
    final rows = widget.rows;
    final columns = rows.first.fields.length;
    final numeric = [
      for (var c = 0; c < columns; c++)
        markdownNumericColumn(
          rows.where((row) => !row.isHeader).map((row) => row.fields[c].data),
        ),
    ];
    return Container(
      margin: const EdgeInsets.symmetric(vertical: AppSpacing.s),
      decoration: BoxDecoration(
        color: chroma.surface,
        border: Border.all(color: chroma.borderSubtle),
        borderRadius: AppRadius.rM,
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          LayoutBuilder(
            builder: (context, constraints) => Stack(
              children: [
                NotificationListener<ScrollMetricsNotification>(
                  onNotification: (_) {
                    WidgetsBinding.instance.addPostFrameCallback(
                      (_) => _edges(),
                    );
                    return false;
                  },
                  child: AnswerHorizontalScroll(
                    controller: _scroll,
                    overflows: _fadeStart || _fadeEnd,
                    child: ConstrainedBox(
                      constraints: BoxConstraints(
                        minWidth: constraints.maxWidth,
                      ),
                      child: Table(
                        defaultColumnWidth: const IntrinsicColumnWidth(),
                        defaultVerticalAlignment:
                            TableCellVerticalAlignment.middle,
                        border: TableBorder(
                          horizontalInside: BorderSide(
                            color: chroma.borderSubtle,
                          ),
                        ),
                        children: [
                          for (final row in rows)
                            TableRow(
                              decoration: row.isHeader
                                  ? BoxDecoration(color: chroma.surfaceRaised)
                                  : null,
                              children: [
                                for (var c = 0; c < columns; c++)
                                  Padding(
                                    padding: EdgeInsets.fromLTRB(
                                      AppSpacing.m,
                                      row.isHeader ? 11 : 10,
                                      AppSpacing.m,
                                      row.isHeader ? 9 : 10,
                                    ),
                                    child: _cell(
                                      context,
                                      row.fields[c],
                                      header: row.isHeader,
                                      first: c == 0,
                                      numeric: numeric[c],
                                    ),
                                  ),
                              ],
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
                if (_fadeStart) _fade(context, start: true),
                if (_fadeEnd) _fade(context, start: false),
              ],
            ),
          ),
          Container(
            padding: const EdgeInsetsDirectional.only(
              start: AppSpacing.m,
              end: AppSpacing.xs,
            ),
            decoration: BoxDecoration(
              border: Border(top: BorderSide(color: chroma.borderSubtle)),
            ),
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  MaterialLocalizations.of(context).pageRowsInfoTitle(
                    rows.length > 1 ? 1 : 0,
                    rows.length - 1,
                    rows.length - 1,
                    false,
                  ),
                  style: AppTypography.supporting.copyWith(
                    color: chroma.textTertiary,
                  ),
                ),
                Wrap(
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (!widget.expanded)
                      TextButton.icon(
                        style: TextButton.styleFrom(
                          foregroundColor: chroma.accentInk,
                          textStyle: AppTypography.compactLabel,
                        ),
                        onPressed: _expand,
                        icon: const Icon(AppIcons.openInNew, size: 14),
                        label: Text(l10n.agentRunPaneExpand),
                      ),
                    TextButton.icon(
                      style: TextButton.styleFrom(
                        foregroundColor: chroma.accentInk,
                        textStyle: AppTypography.compactLabel,
                      ),
                      onPressed: _copy,
                      icon: const Icon(AppIcons.copy, size: 14),
                      label: Text(l10n.copy),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _cell(
    BuildContext context,
    CustomTableField field, {
    required bool header,
    required bool first,
    required bool numeric,
  }) {
    final style = header
        ? AppTypography.mono.copyWith(
            fontSize: 10.5,
            fontWeight: FontWeight.w500,
            letterSpacing: .7,
            height: 1,
            color: context.chroma.textTertiary,
          )
        : AppTypography.chatBody.copyWith(
            fontSize: 13.5,
            fontWeight: first ? FontWeight.w600 : FontWeight.w400,
            color: first
                ? context.chroma.textPrimary
                : context.chroma.textSecondary,
            fontFeatures: numeric ? const [FontFeature.tabularFigures()] : null,
          );
    final baseConfig = widget.config.copyWith(
      style: style,
      textAlign: numeric ? TextAlign.right : field.alignment,
      inlineComponents: linearMarkdownComponents(
        widget.config.inlineComponents ?? MarkdownComponent.inlineComponents,
        tableCell: true,
      ),
    );
    final config = header ? uppercaseMarkdownLabels(baseConfig) : baseConfig;
    return config.getRich(
      TextSpan(
        children:
            MarkdownComponent.generate(
                  context,
                  field.data.trim(),
                  config,
                  false,
                )
                .map(
                  (span) => markdownSpanForLayout(
                    header ? uppercaseMarkdownSpan(span) : span,
                  ),
                )
                .toList(),
      ),
    );
  }

  Widget _fade(BuildContext context, {required bool start}) =>
      PositionedDirectional(
        start: start ? 0 : null,
        end: start ? null : 0,
        top: 0,
        bottom: 0,
        width: AppSpacing.xl,
        child: IgnorePointer(
          child: DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: start
                    ? AlignmentDirectional.centerStart
                    : AlignmentDirectional.centerEnd,
                end: start
                    ? AlignmentDirectional.centerEnd
                    : AlignmentDirectional.centerStart,
                colors: [
                  context.chroma.surface,
                  context.chroma.surface.withValues(alpha: 0),
                ],
              ),
            ),
          ),
        ),
      );
}
