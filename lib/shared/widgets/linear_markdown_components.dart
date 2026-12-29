// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:gpt_markdown/custom_widgets/markdown_config.dart';
import 'package:gpt_markdown/gpt_markdown.dart';

import '../../core/config/app_chroma.dart';
import '../../core/config/spacing.dart';
import '../../core/config/typography.dart';

/// Blocks inside WidgetSpans inherit the outer scale exactly once.
List<MarkdownComponent> linearMarkdownComponents(
  List<MarkdownComponent> components, {
  bool answerStyle = false,
  bool tableCell = false,
}) => [
  for (final component in components)
    switch (component) {
      LatexMath() => _SingleLineMathMd(tableCell: tableCell),
      LatexMathMultiLine() => TableBoundedDisplayMathMd(tableCell: tableCell),
      CodeBlockMd() when answerStyle => _AnswerCodeMd(),
      TableMd() => _LinearTableMd(),
      HTag() when answerStyle => _AnswerHeadingMd(),
      HTag() => _LinearHeadingMd(),
      BlockQuote() when answerStyle => _AnswerQuoteMd(),
      NewLines() when answerStyle => _AnswerParagraphBreak(),
      UnOrderedList() when answerStyle => _AnswerUnorderedMd(),
      OrderedList() when answerStyle => _AnswerOrderedMd(),
      _ => component,
    },
];

class _SingleLineMathMd extends LatexMath {
  _SingleLineMathMd({this.tableCell = false});
  final bool tableCell;

  // The package combines component patterns with dotAll, so a negated class
  // must enforce the boundary even when the caller changes regex flags.
  @override
  RegExp get exp => _tableBoundedMath(r'\\\(', r'\\\)', r'[^\r\n]*?');

  @override
  InlineSpan span(
    BuildContext context,
    String text,
    GptMarkdownConfig config,
  ) => _mathSpan(super.span(context, text, config), tableCell: tableCell);
}

/// Display equations may be multiline in prose, but cannot consume table rows.
/// Public so the chat display wrapper can preserve this parsing contract.
class TableBoundedDisplayMathMd extends LatexMathMultiLine {
  TableBoundedDisplayMathMd({this.tableCell = false});
  final bool tableCell;

  @override
  RegExp get exp => _tableBoundedMath(
    r'\\\[',
    r'\\\]',
    r'(?:(?!\r?\n[ \t]*(?:\||:?-{3,}:?[ \t]*\|[ :|\-\t]*\r?$)).)*?',
  );

  @override
  InlineSpan span(
    BuildContext context,
    String text,
    GptMarkdownConfig config,
  ) => _mathSpan(super.span(context, text, config), tableCell: tableCell);
}

InlineSpan _mathSpan(InlineSpan span, {required bool tableCell}) {
  if (!tableCell || span is! WidgetSpan) return span;
  // Math and scroll view render objects cannot supply a dry baseline during
  // intrinsic table sizing. Match the table's existing middle alignment.
  return WidgetSpan(alignment: PlaceholderAlignment.middle, child: span.child);
}

RegExp _tableBoundedMath(String open, String close, String body) => RegExp(
  // In a row, a closer must precede the next pipe/newline. The lookbehind
  // checks the original line even when the combined package regex uses dotAll.
  '$open'
  r'(?:(?<!^[ \t]*\|[^\r\n]*)|(?=[^|\r\n]*'
  '$close))'
  r'(?!\s*'
  '$close)($body)$close',
  multiLine: true,
  dotAll: true,
);

/// Capitalize visible labels after parsing, leaving URLs, code and math intact.
InlineSpan uppercaseMarkdownSpan(InlineSpan span) {
  if (span is! TextSpan) return span;
  return TextSpan(
    text: span.text?.toUpperCase(),
    style: span.style,
    children: span.children?.map(uppercaseMarkdownSpan).toList(),
    recognizer: span.recognizer,
    mouseCursor: span.mouseCursor,
    onEnter: span.onEnter,
    onExit: span.onExit,
    semanticsLabel: span.semanticsLabel,
    semanticsIdentifier: span.semanticsIdentifier,
    locale: span.locale,
    spellOut: span.spellOut,
  );
}

/// Gives link builders uppercase labels while preserving their destinations.
GptMarkdownConfig uppercaseMarkdownLabels(GptMarkdownConfig config) =>
    config.copyWith(
      linkBuilder: (context, span, url, style) {
        final label = uppercaseMarkdownSpan(span);
        return config.linkBuilder?.call(context, label, url, style) ??
            Text.rich(label, style: style);
      },
    );

class _LinearTableMd extends TableMd {
  @override
  Widget build(BuildContext context, String text, GptMarkdownConfig config) =>
      MediaQuery.withNoTextScaling(
        child: super.build(
          context,
          text,
          config.copyWith(
            textScaler: TextScaler.noScaling,
            inlineComponents: linearMarkdownComponents(
              config.inlineComponents ?? MarkdownComponent.inlineComponents,
              tableCell: true,
            ),
          ),
        ),
      );
}

class _AnswerHeadingMd extends HTag {
  @override
  Widget build(BuildContext context, String text, GptMarkdownConfig config) {
    final match = exp.firstMatch(text.trim())!;
    final level = match.namedGroup('hash')!.length;
    final style = switch (level) {
      1 => AppTypography.screenTitle.copyWith(
        fontVariations: const [FontVariation('wght', 650)],
        height: 1.3,
      ),
      2 => AppTypography.sectionTitle.copyWith(fontSize: 16.5, height: 1.35),
      _ => AppTypography.mono.copyWith(
        fontSize: 10.5,
        fontWeight: FontWeight.w500,
        letterSpacing: .9,
        height: 1,
      ),
    };
    final headingStyle = config.copyWith(
      textScaler: TextScaler.noScaling,
      style: style.copyWith(
        color: level < 3
            ? context.chroma.textPrimary
            : context.chroma.textTertiary,
      ),
    );
    final heading = level >= 3
        ? uppercaseMarkdownLabels(headingStyle)
        : headingStyle;
    final data = match.namedGroup('data')!;
    final spans = MarkdownComponent.generate(context, data, heading, false);
    return MediaQuery.withNoTextScaling(
      child: Padding(
        padding: EdgeInsets.only(
          top: level == 1 ? AppSpacing.xs : AppSpacing.s,
        ),
        child: heading.getRich(
          TextSpan(
            children: level >= 3
                ? spans.map(uppercaseMarkdownSpan).toList()
                : spans,
          ),
        ),
      ),
    );
  }
}

class _AnswerQuoteMd extends BlockQuote {
  @override
  InlineSpan span(BuildContext context, String text, GptMarkdownConfig config) {
    final data = text
        .split('\n')
        .map((line) => line.replaceFirst(RegExp(r'^\s*> ?'), ''))
        .join('\n');
    // MdWidget caches spans. A mounted builder reads the current theme without
    // remounting neighbouring code blocks and losing their wrap state.
    return WidgetSpan(
      child: Builder(
        builder: (context) {
          final quote = config.copyWith(
            textScaler: TextScaler.noScaling,
            style: config.style?.copyWith(color: context.chroma.textSecondary),
          );
          return MediaQuery.withNoTextScaling(
            child: Container(
              width: double.infinity,
              margin: const EdgeInsets.symmetric(vertical: 2),
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.m,
                vertical: AppSpacing.s,
              ),
              decoration: BoxDecoration(
                border: BorderDirectional(
                  start: BorderSide(
                    color: context.chroma.accentBorder,
                    width: 3,
                  ),
                ),
                borderRadius: const BorderRadiusDirectional.only(
                  topEnd: Radius.circular(AppRadius.tile),
                  bottomEnd: Radius.circular(AppRadius.tile),
                ),
                gradient: LinearGradient(
                  begin: AlignmentDirectional.centerStart,
                  end: AlignmentDirectional.centerEnd,
                  stops: const [0, .7],
                  colors: [
                    context.chroma.accentContainer,
                    context.chroma.accentContainer.withValues(alpha: 0),
                  ],
                ),
              ),
              child: quote.getRich(
                TextSpan(
                  children: MarkdownComponent.generate(
                    context,
                    data,
                    quote,
                    true,
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

/// A square list marker. Kept separate so task rows never acquire a second mark.
class MarkdownListMarker extends StatelessWidget {
  const MarkdownListMarker({super.key, this.nested = false, this.number});
  final bool nested;
  final String? number;

  @override
  Widget build(BuildContext context) => ExcludeSemantics(
    excluding: number == null,
    child: Container(
      width: number == null ? 6 : 18,
      height: number == null ? 6 : 18,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: number != null
            ? context.chroma.accentContainer
            : nested
            ? null
            : context.chroma.accentInk,
        border: nested && number == null
            ? Border.all(color: context.chroma.textTertiary, width: 1.5)
            : null,
        borderRadius: BorderRadius.circular(
          number == null ? 2 : AppRadius.badge,
        ),
      ),
      child: number == null
          ? null
          : Text(
              number!,
              style: AppTypography.mono.copyWith(
                fontSize: 11,
                height: 1,
                fontWeight: FontWeight.w600,
                color: context.chroma.accentInk,
              ),
            ),
    ),
  );
}

InlineSpan _listSpan(
  BuildContext context,
  String text,
  GptMarkdownConfig config, {
  required bool ordered,
}) {
  final match = RegExp(
    ordered ? r'^(\s*)(\d+)\.\s+(.*)$' : r'^(\s*)[-*+•◦]\s+(.*)$',
  ).firstMatch(text)!;
  final indent = match[1]!.length;
  final data = match[ordered ? 3 : 2]!;
  final task = !ordered && RegExp(r'^\[[ xX]\] ').hasMatch(data);
  final linear = config.copyWith(textScaler: TextScaler.noScaling);
  final child = linear.getRich(
    TextSpan(children: MarkdownComponent.generate(context, data, linear, true)),
  );
  return WidgetSpan(
    alignment: PlaceholderAlignment.baseline,
    baseline: TextBaseline.alphabetic,
    child: MediaQuery.withNoTextScaling(
      child: Padding(
        padding: EdgeInsetsDirectional.only(
          start: indent > 0
              ? 20 * (indent / 4).ceil().clamp(1, 6).toDouble()
              : 0,
          bottom: 5,
        ),
        child: task
            ? child
            : Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(
                    width: ordered ? 26 : 20,
                    child: Padding(
                      padding: EdgeInsetsDirectional.only(
                        top: ordered ? 3 : 9,
                        start: ordered ? 0 : 5,
                      ),
                      child: Align(
                        alignment: AlignmentDirectional.topStart,
                        child: MarkdownListMarker(
                          nested: indent > 0,
                          number: ordered ? match[2] : null,
                        ),
                      ),
                    ),
                  ),
                  Flexible(child: child),
                ],
              ),
      ),
    ),
  );
}

class _AnswerUnorderedMd extends UnOrderedList {
  @override
  RegExp get exp => RegExp(r'^[ \u00a0]*[-*+•◦] ([^\n]+)$', multiLine: true);
  @override
  InlineSpan span(
    BuildContext context,
    String text,
    GptMarkdownConfig config,
  ) => _listSpan(context, text, config, ordered: false);
}

class _AnswerOrderedMd extends OrderedList {
  @override
  RegExp get exp => RegExp(r'^[ \u00a0]*[0-9]+\. ([^\n]+)$', multiLine: true);
  @override
  InlineSpan span(
    BuildContext context,
    String text,
    GptMarkdownConfig config,
  ) => _listSpan(context, text, config, ordered: true);
}

// Source blank lines supply the gap between blocks; heading padding only adds
// the extra space above a heading, so those two sources never double the gap.
class _AnswerParagraphBreak extends NewLines {
  @override
  InlineSpan span(
    BuildContext context,
    String text,
    GptMarkdownConfig config,
  ) => TextSpan(
    text: '\n\n',
    style: AppTypography.chatBody.copyWith(fontSize: AppSpacing.s, height: 1),
  );
}

/// The package removes every triple backtick from the body, including literal
/// delimiters inside a program. Remove only the actual closing fence.
class _AnswerCodeMd extends CodeBlockMd {
  @override
  Widget build(BuildContext context, String text, GptMarkdownConfig config) {
    if (config.codeBuilder == null) return super.build(context, text, config);
    final firstLine = text.indexOf('\n');
    final marker = text.indexOf('```');
    final closing = RegExp(r'\n[ \t]*```[ \t]*$').firstMatch(text);
    final language = text.substring(marker + 3, firstLine);
    final body = text.substring(
      firstLine + 1,
      closing == null ? text.length : closing.start + 1,
    );
    return MediaQuery.withNoTextScaling(
      child: config.codeBuilder!(context, language, body, closing != null),
    );
  }
}

class _LinearHeadingMd extends HTag {
  @override
  Widget build(BuildContext context, String text, GptMarkdownConfig config) =>
      MediaQuery.withNoTextScaling(
        child: super.build(
          context,
          text,
          config.copyWith(textScaler: TextScaler.noScaling),
        ),
      );
}
