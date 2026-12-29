// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:gpt_markdown/custom_widgets/markdown_config.dart';
import 'package:gpt_markdown/gpt_markdown.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/utils/markdown_plain_text.dart';
import '../../../../core/utils/markdown_normalizer.dart';
import '../../domain/markdown_citation_sources.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../l10n/app_localizations.dart';

/// Source-only Markdown lists become one row of chips. In-prose citations keep
/// their small badge and their sentence remains selectable.
class MarkdownSourceListMd extends BlockMd {
  static const _line =
      r'[ \t]*(?:[-*][ \t]+)?\[\d{1,3}\][ \t]*\[(?:[^\[\]\n]|\[[^\]\n]*\])*\]\(https?://[^\s)]+\)[ \t]*';
  @override
  String get expString => _line;
  @override
  RegExp get exp =>
      RegExp('^$_line(?:\\n(?:[ \\t]*\\n)*$_line)*\$', multiLine: true);

  @override
  Widget build(BuildContext context, String text, GptMarkdownConfig config) {
    final sources = <({String url, String title, String number})>[];
    final seen = <String>{};
    for (final line in text.split('\n')) {
      final match = RegExp(
        r'\[((?:[^\[\]]|\[[^\]]*\])*)\]\((https?://[^\s)]+)\)',
      ).firstMatch(line);
      if (match == null || !seen.add(match[2]!)) continue;
      final marker = RegExp(r'\[(\d{1,3})\]|^\s*(\d{1,3})\.').firstMatch(line);
      final label = markdownInlineText(match[1]!);
      final labelled = RegExp(
        r'^\s*(?:\[(\d{1,3})\]|(\d{1,3})(?=\s*$|\s*[—–:)]|\s+-|\.(?:\s|$)))',
      ).firstMatch(label);
      sources.add((
        url: match[2]!,
        title: label,
        number:
            marker?[1] ??
            marker?[2] ??
            labelled?[1] ??
            labelled?[2] ??
            '${sources.length + 1}',
      ));
    }
    return MediaQuery.withNoTextScaling(
      child: SelectionContainer.disabled(
        child: Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final source in sources)
              Builder(
                builder: (context) => Semantics(
                  link: true,
                  linkUrl: Uri.tryParse(source.url),
                  child: Interactive(
                    style: InteractiveStyle.action,
                    padding: EdgeInsets.zero,
                    borderRadius: AppRadius.rPill,
                    semanticLabel:
                        '${AppLocalizations.of(context)!.openSourceUrl(source.url)}, ${source.title}',
                    onTap: () =>
                        config.onLinkTap?.call(source.url, source.title),
                    child: Container(
                      padding: const EdgeInsetsDirectional.fromSTEB(
                        4,
                        4,
                        10,
                        4,
                      ),
                      decoration: BoxDecoration(
                        color: context.chroma.surface,
                        border: Border.all(color: context.chroma.borderSubtle),
                        borderRadius: AppRadius.rPill,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: 18,
                            height: 18,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: context.chroma.accentContainer,
                              shape: BoxShape.circle,
                            ),
                            child: Text(
                              source.number,
                              style: AppTypography.mono.copyWith(
                                fontSize: 10,
                                height: 1,
                                fontWeight: FontWeight.w500,
                                color: context.chroma.accentInk,
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          Flexible(
                            child: Text(
                              _sourceDomain(source.url, source.title),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: AppTypography.compactLabel.copyWith(
                                fontWeight: FontWeight.w400,
                                color: context.chroma.textSecondary,
                              ),
                            ),
                          ),
                        ],
                      ),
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

String _sourceDomain(String url, String title) {
  final host = Uri.tryParse(url)?.host ?? '';
  return host.isEmpty ? title : host.replaceFirst(RegExp(r'^www\.'), '');
}

/// Code URLs are examples, not duplicate interactive source controls.
String markdownSourceProse(String source) {
  final ranges = findMarkdownCodeRanges(source);
  if (ranges.isEmpty) return source;
  final prose = StringBuffer();
  var cursor = 0;
  for (final range in ranges) {
    prose.write(source.substring(cursor, range.start));
    prose.write(
      source
          .substring(range.start, range.end)
          .replaceAll(RegExp(r'[^\n]'), ' '),
    );
    cursor = range.end;
  }
  prose.write(source.substring(cursor));
  return prose.toString();
}

/// Destinations already offered by the rendered Markdown, excluding code.
Set<String> markdownVisibleSourceUrls(String source) =>
    messageLinkUrls(markdownSourceProse(source)).toSet();
