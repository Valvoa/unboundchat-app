// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/typography.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import '../../../../../domain/ui_blocks/types/quote/quote.dart';
import '../../../message_link_opener.dart';
import '../../ui_block_render_args.dart';
import '../../ui_block_shell.dart';
import '../news/ui_news.dart' show newsDisplayDate;

/// A verbatim pull quote with a quiet accent rail and linked attribution.
class UiQuote extends StatelessWidget {
  const UiQuote({super.key, required this.block});
  final UiQuoteBlock block;
  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    final supporting = AppTypography.supporting.copyWith(
      color: c.textSecondary,
    );
    final source =
        block.source ??
        (block.url == null ? null : AppLocalizations.of(context)!.linkFallback);
    final sourceLabel = Text.rich(
      TextSpan(
        text: source,
        style: supporting.copyWith(
          decoration: block.url == null ? null : TextDecoration.underline,
        ),
        children: [
          if (block.date != null)
            TextSpan(
              text: '\u00a0·',
              style: supporting.copyWith(decoration: TextDecoration.none),
            ),
        ],
      ),
    );
    return UiBlockShell(
      child: Container(
        decoration: BoxDecoration(
          border: BorderDirectional(
            start: BorderSide(color: c.accentBorder, width: 3),
          ),
        ),
        padding: const EdgeInsetsDirectional.only(start: AppSpacing.m),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Stack(
              clipBehavior: Clip.none,
              children: [
                Padding(
                  padding: const EdgeInsetsDirectional.only(
                    start: AppSpacing.xl,
                  ),
                  child: Text(block.text, style: AppTypography.chatBody),
                ),
                PositionedDirectional(
                  top: 0,
                  start: 0,
                  width: AppSpacing.xl,
                  child: ExcludeSemantics(
                    child: Text(
                      '“',
                      style: AppTypography.proPriceSerif.copyWith(
                        color: c.accentInk,
                      ),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.m),
            Text.rich(
              TextSpan(
                style: supporting,
                children: [
                  TextSpan(
                    text: '— ${block.author}',
                    style: AppTypography.rowTitle.copyWith(
                      fontSize: AppTypography.chatBody.fontSize,
                      color: c.textPrimary,
                    ),
                  ),
                  if (block.role != null)
                    TextSpan(text: '\u00a0· ${block.role}'),
                ],
              ),
            ),
            Wrap(
              spacing: AppSpacing.xs,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (block.url != null)
                  Semantics(
                    link: true,
                    linkUrl: Uri.parse(block.url!),
                    child: TextButton(
                      key: const ValueKey('quote-source'),
                      style: TextButton.styleFrom(
                        foregroundColor: c.textSecondary,
                        padding: EdgeInsets.zero,
                        minimumSize: const Size(0, AppLayout.hitTarget),
                      ),
                      onPressed: () =>
                          openMessageLink(block.url!, context: context),
                      child: sourceLabel,
                    ),
                  )
                else if (source != null)
                  sourceLabel,
                if (block.date != null)
                  Text(
                    newsDisplayDate(context, block.date!),
                    style: supporting,
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

Widget buildUiBlock(UiBlockRenderArgs args) =>
    UiQuote(block: args.block as UiQuoteBlock);
