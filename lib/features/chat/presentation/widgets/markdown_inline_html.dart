// SPDX-License-Identifier: MIT
import 'marker_emoji_markdown.dart';
import 'package:flutter/material.dart';
import 'package:gpt_markdown/gpt_markdown.dart';
import 'package:gpt_markdown/custom_widgets/markdown_config.dart';

import '../../../../core/utils/markdown_plain_text.dart';
import '../../../../core/utils/utf16_sanitizer.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../shared/widgets/linear_markdown_components.dart';

/// The inline components of chat Markdown, with the stricter link grammar.
List<MarkdownComponent> chatInlineMarkdownComponents() => [
  MarkerEmojiMd(),
  ChatInlineHtml(),
  ChatCitedLinkMd(),
  ChatHtmlEntityMd(),
  for (final component in linearMarkdownComponents(
    MarkdownComponent.inlineComponents,
  ))
    switch (component) {
      ATagMd() => ChatLinkMd(),
      SourceTag() => ChatSourceTagMd(),
      _ => component,
    },
  ChatLayoutTextMd(),
];

/// A Markdown link whose label must close right before its destination.
///
/// The package pattern starts at any `[` and runs lazily to the next `](`, so
/// a citation marker such as `[1]` followed later in the paragraph by a real
/// link was taken as one link that renders as nothing, and the text between
/// them vanished. Here the label may nest one level of brackets
/// (`[[1] Title](…)`) but can never close before its `(`.
class ChatLinkMd extends ATagMd {
  @override
  RegExp get exp => RegExp(r'(?<!\!)\[(?:[^\[\]]|\[[^\[\]]*\])*\]\([^\s]*\)');

  @override
  InlineSpan span(BuildContext context, String text, GptMarkdownConfig config) {
    final link = _splitLink(text);
    if (link == null || config.linkBuilder == null) {
      return super.span(context, text, config);
    }
    return TextSpan(
      children: [
        WidgetSpan(
          alignment: PlaceholderAlignment.baseline,
          baseline: TextBaseline.alphabetic,
          child: _linkWidget(context, config, link),
        ),
        _readAloud(markdownToPlainText(link.label)),
        ...MarkdownComponent.generate(context, link.ending, config, false),
      ],
    );
  }
}

/// A citation badge, also named in its paragraph's text.
class ChatSourceTagMd extends SourceTag {
  @override
  InlineSpan span(BuildContext context, String text, GptMarkdownConfig config) {
    final number = exp.firstMatch(text.trim())?[1];
    return TextSpan(
      children: [
        super.span(context, text, config),
        if (number != null) _readAloud(_sourceName(context, number)),
      ],
    );
  }
}

/// A character reference the renderer would print raw, such as `&amp;`.
///
/// It becomes text, never Markdown source: `&lt;sub&gt;` reads "<sub>" rather
/// than turning into a subscript. Code spans and blocks are matched as a whole
/// before this can see them, so their references stay literal.
class ChatHtmlEntityMd extends InlineMd {
  @override
  RegExp get exp => htmlCharacterReference;

  @override
  InlineSpan span(
    BuildContext context,
    String text,
    GptMarkdownConfig config,
  ) => TextSpan(text: decodeHtmlEntities(text), style: config.style);
}

/// A citation marker written right before its source link: `[3] [Title](…)`.
///
/// Drawn apart, the badge and the link were two placeholders with a line
/// break allowed between them, so a long title wrapped below its lone number.
/// As one placeholder they move to a new line together, and a title too long
/// for one line wraps beside its badge.
class ChatCitedLinkMd extends InlineMd {
  @override
  RegExp get exp =>
      RegExp(r'\[\d{1,3}\][ \t]+\[(?:[^\[\]]|\[[^\[\]]*\])*\]\([^\s]*\)');

  @override
  InlineSpan span(BuildContext context, String text, GptMarkdownConfig config) {
    final marker = _citedMarker.firstMatch(text)!;
    final linkSource = text.substring(marker.end);
    final link = _splitLink(linkSource);
    final badgeBuilder = config.sourceTagBuilder;
    if (link == null || config.linkBuilder == null || badgeBuilder == null) {
      return TextSpan(
        children: [
          ChatSourceTagMd().span(context, marker[0]!.trimRight(), config),
          TextSpan(text: ' ', style: config.style),
          ChatLinkMd().span(context, linkSource, config),
        ],
      );
    }
    final number = marker[1]!;
    return TextSpan(
      children: [
        WidgetSpan(
          alignment: PlaceholderAlignment.baseline,
          baseline: TextBaseline.alphabetic,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              // A line in the paragraph's own style centres the badge as a
              // lone badge sits, and gives the row the text's baseline.
              Text.rich(
                WidgetSpan(
                  alignment: PlaceholderAlignment.middle,
                  child: Padding(
                    padding: const EdgeInsetsDirectional.fromSTEB(2, 2, 6, 2),
                    child: badgeBuilder(context, number, const TextStyle()),
                  ),
                ),
                style: config.style,
              ),
              Flexible(child: _linkWidget(context, config, link)),
            ],
          ),
        ),
        _readAloud(
          '${_sourceName(context, number)} ${markdownToPlainText(link.label)}',
        ),
        ...MarkdownComponent.generate(context, link.ending, config, false),
      ],
    );
  }
}

typedef _Link = ({String label, String url, String ending});

/// A link as the package draws it through [GptMarkdownConfig.linkBuilder],
/// but always its own semantics node.
///
/// Inside a paragraph, a lone link's tap and link flag merged into the whole
/// paragraph, so the sentence read as one link. On a phone the package's
/// gesture handed the screen reader's tap to a callback that was null there.
Widget _linkWidget(BuildContext context, GptMarkdownConfig config, _Link link) {
  final linkColor = GptMarkdownTheme.of(context).linkColor;
  final linkStyle = (config.style ?? const TextStyle()).copyWith(
    color: linkColor,
    decorationColor: linkColor,
    decoration: TextDecoration.underline,
  );
  final label = TextSpan(
    children: MarkdownComponent.generate(
      context,
      link.label,
      config.copyWith(style: linkStyle),
      false,
    ),
    style: linkStyle,
  );
  void open() => config.onLinkTap?.call(link.url, link.label);
  return Semantics(
    container: true,
    link: true,
    linkUrl: Uri.tryParse(link.url),
    onTap: open,
    child: GestureDetector(
      excludeFromSemantics: true,
      onTap: open,
      child: config.linkBuilder!(
        context,
        label,
        link.url,
        config.style ?? const TextStyle(),
      ),
    ),
  );
}

/// Names a link or badge inside its paragraph's own text.
///
/// Links and badges are separate semantics nodes, so the paragraph read
/// "Sources: · " with every link label missing. This zero-size placeholder
/// carries only a label, which Flutter merges into the paragraph text at this
/// position; span text stays untouched for selection and copy.
WidgetSpan _readAloud(String label) => WidgetSpan(
  alignment: PlaceholderAlignment.middle,
  child: Semantics(label: label, child: const SizedBox.shrink()),
);

/// "Source 1", in the reader's language.
String _sourceName(BuildContext context, String number) {
  final source = AppLocalizations.of(context)?.sourceLabel;
  return source == null ? number : '$source $number';
}

final _citedMarker = RegExp(r'^\[(\d{1,3})\][ \t]+');

/// The label, destination and trailing text of a link at the start of
/// [source], with the same bracket and parenthesis balancing as the package.
_Link? _splitLink(String source) {
  var depth = 0;
  int? close;
  for (var i = 0; i < source.length; i++) {
    if (source[i] == '[') {
      depth++;
    } else if (source[i] == ']' && --depth == 0) {
      close = i;
      break;
    }
  }
  if (close == null || close + 1 >= source.length || source[close + 1] != '(') {
    return null;
  }
  var parentheses = 0;
  for (var i = close + 2; i < source.length; i++) {
    if (source[i] == '(') {
      parentheses++;
    } else if (source[i] == ')') {
      if (parentheses-- > 0) continue;
      final url = source.substring(close + 2, i).trim();
      if (url.isEmpty) return null;
      return (
        label: source.substring(1, close),
        url: url,
        ending: source.substring(i + 1),
      );
    }
  }
  return null;
}

/// Renders the small inline HTML subset supported in chat messages.
class ChatInlineHtml extends InlineMd {
  @override
  RegExp get exp => RegExp(r'<(sub|sup|mark)>([^<\n]*?)</\1>');

  @override
  InlineSpan span(BuildContext context, String text, GptMarkdownConfig config) {
    final match = exp.firstMatch(text)!;
    final tag = match[1]!;
    final content = match[2]!;
    if (tag == 'mark') {
      final style = (config.style ?? const TextStyle()).copyWith(
        backgroundColor: Theme.of(context).colorScheme.secondaryContainer,
      );
      return TextSpan(
        children: MarkdownComponent.generate(
          context,
          content,
          config.copyWith(style: style),
          false,
        ),
        style: style,
      );
    }

    final baseStyle = config.style ?? const TextStyle();
    final fontSize = baseStyle.fontSize ?? 14;
    final style = baseStyle.copyWith(fontSize: fontSize * 0.75);
    return WidgetSpan(
      alignment: PlaceholderAlignment.middle,
      child: Transform.translate(
        offset: Offset(0, tag == 'sup' ? -fontSize * 0.25 : fontSize * 0.25),
        child: Text.rich(
          TextSpan(
            children: MarkdownComponent.generate(
              context,
              content,
              config.copyWith(style: style),
              false,
            ),
            style: style,
          ),
        ),
      ),
    );
  }
}

/// Plain text reaches layout after Markdown has been parsed. Syntax markers
/// stop the run so this final component cannot swallow an inline construct.
class ChatLayoutTextMd extends InlineMd {
  @override
  RegExp get exp => RegExp(r'[^\n\\`*_~$\[\]<!&]+');
  @override
  InlineSpan span(
    BuildContext context,
    String text,
    GptMarkdownConfig config,
  ) => TextSpan(
    text: Utf16Sanitizer.prepareForTextLayout(text),
    style: config.style,
  );
}
