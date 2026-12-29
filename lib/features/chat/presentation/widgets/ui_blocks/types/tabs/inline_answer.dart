// SPDX-License-Identifier: MIT
import '../../../marker_emoji_markdown.dart';
import 'package:flutter/material.dart';
import 'package:gpt_markdown/gpt_markdown.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/typography.dart';
import '../../../message_link_opener.dart';

/// The shipped inline Markdown parser, with no block or image components.
class UiInlineAnswer extends StatelessWidget {
  const UiInlineAnswer(this.text, {super.key, this.style});
  final String text;
  final TextStyle? style;
  @override
  Widget build(BuildContext context) => GptMarkdown(
    text,
    components: [NewLines()],
    inlineComponents: [
      MarkerEmojiMd(),
      ATagMd(),
      StrikeMd(),
      BoldMd(),
      ItalicMd(),
      UnderLineMd(),
      HighlightedText(),
    ],
    style:
        style ??
        AppTypography.settingsTitle.copyWith(
          color: context.chroma.textSecondary,
        ),
    onLinkTap: (url, title) => openMessageLink(url, context: context),
  );
}
