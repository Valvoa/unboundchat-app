// SPDX-License-Identifier: MIT
import 'marker_emoji.dart';
import 'marker_emoji_markdown.dart';
import 'package:flutter/material.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/utils/utf16_sanitizer.dart';
import '../../../../core/database/tables.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../hermes/hermes_rich_message.dart';
import '../../../hermes/hermes_conversation_address.dart';
import '../../domain/hermes_tool_activity.dart';
import '../../domain/ui_blocks/ui_message_segments.dart';
import '../../domain/repositories/message_repository.dart';
import 'bubbles/text_bubble.dart';
import 'search_highlight_text.dart' show SearchHighlightText;
import 'hermes_prompt_card.dart';
import 'hermes_tool_activity_bubble.dart';

/// How a Hermes message body was classified for display.
///
/// Computed once per bubble, in the transcript, and handed to
/// [HermesRichMessageContent]: the surrounding chrome (the `Hermes` header
/// row, the `Reply / Copy / Share` action row) and the body must never
/// disagree about what a message is.
sealed class HermesBodyPresentation {
  const HermesBodyPresentation();
}

/// An ordinary answer: renders exactly as it did before this classification
/// existed. This is the default for anything not PROVABLY stock machinery.
final class HermesAnswerPresentation extends HermesBodyPresentation {
  const HermesAnswerPresentation();
}

final class HermesActivityPresentation extends HermesBodyPresentation {
  const HermesActivityPresentation(this.activity);

  final HermesToolActivity activity;
}

final class HermesLifecycleAckPresentation extends HermesBodyPresentation {
  const HermesLifecycleAckPresentation(this.ack);

  final HermesLifecycleAck ack;
}

/// Classifies one Hermes message body.
///
/// A structured prompt always wins, then a lifecycle acknowledgement, then
/// tool activity. Only assistant messages are ever reshaped: a user message
/// that happens to look like tool output stays a user message.
///
/// [continuesTerminal] is the transcript's answer to "did this turn's previous
/// progress bubble end in a terminal fence" (see [parseHermesToolActivity]).
HermesBodyPresentation hermesBodyPresentation(
  HermesConversationMessage message, {
  List<String> nearbyPromptOptionLabels = const [],
  bool continuesTerminal = false,
  String? contentOverride,
}) {
  if (message.prompt != null) return const HermesAnswerPresentation();
  if (message.message.role != MessageRole.assistant) {
    return const HermesAnswerPresentation();
  }
  final content = contentOverride ?? message.message.content;
  final ack = parseHermesLifecycleAck(
    content,
    nearbyPromptOptionLabels: nearbyPromptOptionLabels,
  );
  if (ack != null) return HermesLifecycleAckPresentation(ack);
  final activity = parseHermesToolActivity(
    content,
    continuesTerminal: continuesTerminal,
  );
  if (activity != null) return HermesActivityPresentation(activity);
  return const HermesAnswerPresentation();
}

/// Renders authenticated Hermes text without ordinary chat media surfaces.
class HermesRichMessageContent extends StatefulWidget {
  const HermesRichMessageContent({
    super.key,
    required this.message,
    required this.promptOwner,
    this.conversationAddress,
    this.searchTarget,
    this.highlightQuery,
    this.onAnswerPrompt,
    this.onPromptOtherSubmitted,
    this.onPromptSendSelectionText,
    this.presentation,
    this.contentOverride,
    this.onUiBlockSend,
  });

  final HermesConversationMessage message;
  final Object promptOwner;
  final HermesConversationAddress? conversationAddress;
  final Future<bool> Function(String)? onUiBlockSend;
  final String? contentOverride;
  final SearchNavigationTarget? searchTarget;
  final String? highlightQuery;
  final HermesPromptAnswerCallback? onAnswerPrompt;
  final HermesPromptOtherCallback? onPromptOtherSubmitted;
  final HermesPromptSendTextCallback? onPromptSendSelectionText;

  /// The classification the transcript already computed for this bubble.
  /// Null means "classify here" — the fallback for standalone call sites.
  final HermesBodyPresentation? presentation;

  @override
  State<HermesRichMessageContent> createState() =>
      _HermesRichMessageContentState();
}

class _HermesRichMessageContentState extends State<HermesRichMessageContent> {
  Object? _markdownInputs;
  Widget? _markdownWidget;
  String? _markdownSource;
  bool _hasUiFence = false;

  @override
  void didUpdateWidget(covariant HermesRichMessageContent oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.message, widget.message)) {
      _markdownInputs = null;
      _markdownWidget = null;
    }
  }

  // Interaction owners can change on a socket status tick. Their controls
  // update above this cache; unchanged prose keeps its existing renderer.
  Widget _markdownBody(
    HermesConversationMessage message,
    String content,
    SearchNavigationTarget? target,
  ) {
    if (_markdownSource != content) {
      _markdownSource = content;
      _hasUiFence = mayContainUiBlocks(Utf16Sanitizer.repair(content));
    }
    final onSend = _hasUiFence && message.message.role == MessageRole.assistant
        ? widget.onUiBlockSend
        : null;
    final inputs = (
      message.message,
      content,
      target,
      widget.highlightQuery,
      onSend,
    );
    if (inputs != _markdownInputs) {
      _markdownInputs = inputs;
      _markdownWidget = TextBubble(
        key: target == null || target.query.isEmpty
            ? null
            : ValueKey('hermes-search-highlight-${target.messageId}'),
        message: message.message,
        contentOverride: content,
        isUser: false,
        highlightQuery: widget.highlightQuery ?? target?.query,
        highlightRange: target?.contentRange,
        registerHighlightKey: target != null,
        selectionOwnedByAncestor: true,
        richContentPolicy: message.message.role == MessageRole.assistant
            ? MessageTextRichContentPolicy.nativeUi
            : MessageTextRichContentPolicy.textOnly,
        onUiBlockSend: onSend,
        surfaceRole: message.message.role == MessageRole.user
            ? MessageTextSurfaceRole.outgoingBubbleGradient
            : MessageTextSurfaceRole.standard,
      );
    }
    return _markdownWidget!;
  }

  @override
  Widget build(BuildContext context) {
    final message = widget.message;
    final promptOwner = widget.promptOwner;
    final conversationAddress = widget.conversationAddress;
    final contentOverride = widget.contentOverride;
    final searchTarget = widget.searchTarget;
    final highlightQuery = widget.highlightQuery;
    final onAnswerPrompt = widget.onAnswerPrompt;
    final onPromptOtherSubmitted = widget.onPromptOtherSubmitted;
    final onPromptSendSelectionText = widget.onPromptSendSelectionText;
    final presentation = widget.presentation;
    final target = searchTarget;
    final prompt = message.prompt;
    final content = contentOverride ?? message.message.content;
    final resolved =
        presentation ??
        hermesBodyPresentation(message, contentOverride: content);
    return MarkerEmojiScope(
      enabled: message.message.role == MessageRole.assistant,
      child: KeyedSubtree(
        key: ValueKey('hermes-rich-content-${message.message.id}'),
        child: switch (resolved) {
          HermesLifecycleAckPresentation(:final ack) => HermesLifecycleAckLine(
            ack: ack,
          ),
          HermesActivityPresentation(:final activity) =>
            HermesToolActivityBubble(
              activity: activity,
              messageId: message.message.id,
              // Text stock interleaved with the steps renders exactly as an
              // answer would. No search highlight: its offsets index the whole
              // message, not a segment of it.
              proseBuilder: (context, text) => switch (message.textFormat) {
                HermesTextFormat.plain => _HermesLiteralText(content: text),
                HermesTextFormat.markdown => TextBubble(
                  message: message.message,
                  contentOverride: text,
                  isUser: false,
                  selectionOwnedByAncestor: true,
                  richContentPolicy: MessageTextRichContentPolicy.textOnly,
                  surfaceRole: MessageTextSurfaceRole.standard,
                ),
              },
            ),
          HermesAnswerPresentation() =>
            prompt != null
                ? HermesPromptCard(
                    promptLocalMessageId: message.message.id,
                    prompt: prompt,
                    promptOwner: promptOwner,
                    conversationAddress: conversationAddress,
                    body: _HermesLiteralText(
                      content: prompt.body,
                      searchTarget: target,
                      highlightQuery: highlightQuery,
                      messageId: message.message.id,
                      questionIcon: true,
                      drawQuestionIcon: false,
                    ),
                    onAnswer: onAnswerPrompt,
                    onOtherSubmitted: onPromptOtherSubmitted,
                    onSendSelectionText: onPromptSendSelectionText,
                  )
                : switch (message.textFormat) {
                    HermesTextFormat.plain =>
                      (message.message.role == MessageRole.assistant &&
                              content.trimLeft().startsWith('❓'))
                          ? Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                _HermesLiteralText(
                                  content: content,
                                  searchTarget: target,
                                  highlightQuery: highlightQuery,
                                  messageId: message.message.id,
                                  questionIcon: true,
                                ),
                                const SizedBox(height: AppSpacing.s),
                                Text(
                                  AppLocalizations.of(
                                    context,
                                  )!.hermesQuestionReplyHint,
                                  key: const ValueKey(
                                    'hermes-question-reply-hint',
                                  ),
                                  style: Theme.of(context).textTheme.bodySmall
                                      ?.copyWith(
                                        color: Theme.of(
                                          context,
                                        ).colorScheme.onSurfaceVariant,
                                      ),
                                ),
                              ],
                            )
                          : _HermesLiteralText(
                              content: content,
                              searchTarget: target,
                              highlightQuery: highlightQuery,
                              messageId: message.message.id,
                              questionIcon:
                                  message.message.role == MessageRole.assistant,
                            ),
                    HermesTextFormat.markdown => _markdownBody(
                      message,
                      content,
                      target,
                    ),
                  },
        },
      ),
    );
  }
}

/// Stock marks a question with a leading `❓`. The app owns its icon language,
/// so the glyph is replaced by [AppIcons.helpOutline] at render time only: the
/// stored text and the search offsets still see the glyph.
final RegExp _hermesQuestionGlyph = RegExp('^\u{2753} ?');

class _HermesLiteralText extends StatelessWidget {
  const _HermesLiteralText({
    required this.content,
    this.searchTarget,
    this.questionIcon = false,
    this.drawQuestionIcon = true,
    this.highlightQuery,
    this.messageId,
  });

  final String content;
  final SearchNavigationTarget? searchTarget;
  final String? highlightQuery;
  final int? messageId;

  /// Whether a leading `❓` becomes the app's question icon.
  final bool questionIcon;

  /// Whether that icon is drawn inline. A prompt card already shows the
  /// question icon in its own tile, so its body only drops the glyph.
  final bool drawQuestionIcon;

  /// The icon that replaces the glyph, sized to the text it precedes so it
  /// keeps up with the user's text scale.
  InlineSpan _questionIconSpan(BuildContext context) {
    final style = DefaultTextStyle.of(context).style;
    final size = MediaQuery.textScalerOf(context).scale(style.fontSize ?? 16);
    return WidgetSpan(
      alignment: PlaceholderAlignment.middle,
      child: ExcludeSemantics(
        child: Padding(
          padding: const EdgeInsetsDirectional.only(end: AppSpacing.xs),
          child: Icon(AppIcons.helpOutline, size: size, color: style.color),
        ),
      ),
    );
  }

  /// The text with no search highlight, minus the glyph [bodyStart] skips.
  Widget _unhighlighted(
    BuildContext context,
    String safeContent,
    int bodyStart,
  ) {
    if (bodyStart == 0) {
      final span = TextSpan(text: safeContent);
      return Text.rich(
        questionIcon
            ? renderMarkerEmoji(
                context,
                span,
                DefaultTextStyle.of(context).style,
              )
            : span,
      );
    }
    return Text.rich(
      TextSpan(
        children: [
          if (drawQuestionIcon) _questionIconSpan(context),
          TextSpan(text: safeContent.substring(bodyStart)),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final safeContent = Utf16Sanitizer.prepareForTextLayout(content);
    final glyph = questionIcon
        ? _hermesQuestionGlyph.matchAsPrefix(safeContent)
        : null;
    final bodyStart = glyph?.end ?? 0;
    final target = searchTarget;
    final query = highlightQuery ?? target?.query ?? '';
    if (query.isEmpty) return _unhighlighted(context, safeContent, bodyStart);
    // Search shows the literal glyph too, keeping offsets and text in one run.
    return SearchHighlightText(
      textKey: ValueKey(
        'hermes-search-highlight-${target?.messageId ?? messageId}',
      ),
      text: safeContent,
      query: query,
      textColor:
          DefaultTextStyle.of(context).style.color ??
          context.chroma.textPrimary,
      messageId: messageId ?? target?.messageId,
      highlightRange: target?.contentRange,
      registerHighlightKey: target != null,
    );
  }
}
