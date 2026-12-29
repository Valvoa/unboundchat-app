// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:gpt_markdown/gpt_markdown.dart';

import '../../../core/config/app_chroma.dart';
import '../../../core/config/spacing.dart';
import '../../../core/config/typography.dart';
import '../../../core/utils/markdown_normalizer.dart';
import '../../../core/utils/utf16_sanitizer.dart';
import '../linear_markdown_components.dart';
import '../markdown_image.dart';

/// One Markdown file, rendered the way the transcript renders Markdown.
///
/// Same renderer and same normaliser as an assistant message body
/// (`normalizeMarkdownForRendering` then [GptMarkdown]), so a heading, a table
/// or a fence looks identical whether it arrived as a message or as a file.
///
/// Links open only through [onLinkTap]. Opening one is the app's
/// link-handling path, which lives with the chat feature and carries its own
/// logging; this shared widget must not grow a second, unaudited way to launch
/// a URL, so without a handler a tap does nothing.
class MediaPreviewMarkdownBody extends StatelessWidget {
  const MediaPreviewMarkdownBody({
    super.key,
    required this.source,
    this.onLinkTap,
  });

  final String source;

  /// The app's existing link handler, or null to leave links inert.
  final void Function(String url)? onLinkTap;

  @override
  Widget build(BuildContext context) {
    final handler = onLinkTap;
    final normalized = normalizeMarkdownForRendering(
      Utf16Sanitizer.prepareForTextLayout(source),
    );
    return SelectionArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(AppSpacing.l),
        child: MediaQuery.removePadding(
          context: context,
          removeTop: true,
          removeBottom: true,
          removeLeft: true,
          removeRight: true,
          child: GptMarkdown(
            normalized,
            imageBuilder: buildMarkdownImage,
            components: linearMarkdownComponents(
              MarkdownComponent.globalComponents,
            ),
            inlineComponents: linearMarkdownComponents(
              MarkdownComponent.inlineComponents,
            ),
            style: AppTypography.chatBody.copyWith(
              color: context.chroma.textPrimary,
            ),
            onLinkTap: handler == null ? null : (url, _) => handler(url),
          ),
        ),
      ),
    );
  }
}
