// SPDX-License-Identifier: MIT
import '../../../marker_emoji_markdown.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:gpt_markdown/custom_widgets/markdown_config.dart';
import 'package:gpt_markdown/gpt_markdown.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/typography.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import '../../../../../domain/ui_blocks/types/callout/callout.dart';
import '../../../message_link_opener.dart';
import '../../../markdown_inline_html.dart' show ChatLinkMd;
import '../../ui_block_render_args.dart';
import '../../ui_block_shell.dart';

/// A practical note with a compact tone tile and inline-only Markdown.
class UiCallout extends StatefulWidget {
  const UiCallout({super.key, required this.block});
  final UiCalloutBlock block;

  @override
  State<UiCallout> createState() => _UiCalloutState();
}

class _UiCalloutState extends State<UiCallout> {
  final _links = <String, TapGestureRecognizer>{};
  UiCalloutBlock get block => widget.block;

  TapGestureRecognizer _link(String url) => _links.putIfAbsent(
    url,
    () =>
        TapGestureRecognizer()
          ..onTap = () => openMessageLink(url, context: context),
  );

  void _disposeLinks() {
    for (final link in _links.values) {
      link.dispose();
    }
    _links.clear();
  }

  @override
  void didUpdateWidget(UiCallout oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.block.text != block.text) _disposeLinks();
  }

  @override
  void dispose() {
    _disposeLinks();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    final l10n = AppLocalizations.of(context)!;
    final (label, icon, ink, fill, border) = switch (block.kind) {
      UiCalloutKind.tip => (
        l10n.uiBlockCalloutTip,
        AppIcons.lightbulb,
        c.onAccent,
        c.accentContainer,
        c.accentBorder,
      ),
      UiCalloutKind.note => (
        l10n.uiBlockCalloutNote,
        AppIcons.info,
        c.textPrimary,
        c.surface,
        c.borderSubtle,
      ),
      UiCalloutKind.warning => (
        l10n.uiBlockCalloutWarning,
        AppIcons.warning,
        c.canvas,
        c.warningContainer,
        c.warning,
      ),
      UiCalloutKind.important => (
        l10n.importantWarning,
        AppIcons.warning,
        c.canvas,
        c.dangerContainer,
        c.danger,
      ),
      UiCalloutKind.success => (
        l10n.uiBlockCalloutSuccess,
        AppIcons.check,
        c.canvas,
        c.successContainer,
        c.success,
      ),
    };
    final tile = switch (block.kind) {
      UiCalloutKind.tip => c.accent,
      UiCalloutKind.note => c.surfaceRaised,
      UiCalloutKind.warning => c.warning,
      UiCalloutKind.important => c.danger,
      UiCalloutKind.success => c.success,
    };
    return Semantics(
      label: label,
      container: true,
      child: UiBlockShell(
        backgroundColor: fill,
        borderRadius: BorderRadius.circular(AppRadius.button),
        borderColor:
            block.kind == UiCalloutKind.tip || block.kind == UiCalloutKind.note
            ? border
            : border.withValues(alpha: .35),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ExcludeSemantics(
              child: Container(
                width: 22,
                height: 22,
                decoration: BoxDecoration(
                  color: tile,
                  borderRadius: AppRadius.rS,
                ),
                child: Icon(icon, size: 14, color: ink),
              ),
            ),
            const SizedBox(width: AppSpacing.m),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (block.title != null) ...[
                    Text(block.title!, style: AppTypography.rowTitle),
                    const SizedBox(height: AppSpacing.xs),
                  ],
                  GptMarkdown(
                    block.text,
                    // A note is inline prose. Images and block Markdown do not
                    // gain a second renderer or bypass the image privacy gate.
                    components: [
                      MarkerEmojiMd(),
                      _CalloutLinkMd(_link),
                      BoldMd(),
                      ItalicMd(),
                    ],
                    inlineComponents: [
                      MarkerEmojiMd(),
                      _CalloutLinkMd(_link),
                      BoldMd(),
                      ItalicMd(),
                    ],
                    style: AppTypography.stubBody.copyWith(
                      color: c.textPrimary,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Registry entry for a semantic note surface.
Widget buildUiBlock(UiBlockRenderArgs args) =>
    UiCallout(block: args.block as UiCalloutBlock);

// Callout links stay in the paragraph, so their words can wrap at the same
// baseline and line height as the surrounding prose. The widget owns and
// disposes their recognizers; no placeholder or button enters the text flow.
class _CalloutLinkMd extends ChatLinkMd {
  _CalloutLinkMd(this.recognizer);
  final TapGestureRecognizer Function(String url) recognizer;

  @override
  InlineSpan span(BuildContext context, String text, GptMarkdownConfig config) {
    final style = (config.style ?? const TextStyle()).copyWith(
      color: context.chroma.accentInk,
      decoration: TextDecoration.underline,
      decorationColor: context.chroma.accentInk,
    );
    return TextSpan(
      children: [
        for (final node in md.Document().parseInline(text))
          if (node is md.Element &&
              node.tag == 'a' &&
              node.attributes['href'] != null)
            ..._labelSpans(
              node.children ?? [],
              style,
              recognizer(node.attributes['href']!),
            )
          else
            TextSpan(text: node.textContent, style: config.style),
      ],
    );
  }

  Iterable<TextSpan> _labelSpans(
    List<md.Node> nodes,
    TextStyle style,
    TapGestureRecognizer link,
  ) sync* {
    for (final node in nodes) {
      if (node is md.Element) {
        final nestedStyle = switch (node.tag) {
          'strong' => style.copyWith(fontWeight: FontWeight.bold),
          'em' => style.copyWith(fontStyle: FontStyle.italic),
          _ => style,
        };
        yield* _labelSpans(node.children ?? [], nestedStyle, link);
      } else {
        yield TextSpan(
          text: node.textContent,
          style: style,
          recognizer: link,
          mouseCursor: SystemMouseCursors.click,
        );
      }
    }
  }
}
