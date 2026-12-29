// SPDX-License-Identifier: MIT
import '../../../../e2e/presentation/widgets/agent_identity_scope.dart';
import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:gpt_markdown/gpt_markdown.dart';
import 'package:share_plus/share_plus.dart';

import 'message_actions.dart' show readablePlainUiAnswer, readableUiAnswer;
import '../ui_aware_markdown.dart';
import '../answer_math.dart';
import '../../../../../core/config/app_chroma.dart';
import '../../../../../core/config/app_icons.dart';
import '../../../../../core/config/platform_ui.dart';
import '../../../../../core/config/spacing.dart';
import '../../../../../core/config/typography.dart';
import '../../../../../core/database/database.dart';
import '../../../../../core/database/tables.dart' show MessageStatus;
import '../../../../../core/utils/haptic_helper.dart';
import '../../../../../core/utils/markdown_complexity_analyzer.dart';
import '../../../../../core/utils/markdown_details.dart';
import '../../../../../core/utils/markdown_plain_text.dart';
import '../markdown_details_section.dart';
import '../../../../../core/utils/utf16_sanitizer.dart';
import '../../../../../l10n/app_localizations.dart';
import '../../../../../services/logging/app_logger.dart';
import '../../../../../services/logging/log_events.dart';
import '../../../../../shared/utils/app_overlays.dart';
import '../../../../../shared/utils/guarded_action.dart';
import '../../../../../shared/widgets/app_feedback.dart';
import '../../../../../shared/widgets/linear_markdown_components.dart';
import '../../../data/providers/chat_utility_providers.dart';
import '../../../domain/markdown_citation_sources.dart';
import '../../../domain/repositories/message_repository.dart';
import '../../../../workspace/presentation/providers/workspace_browser_providers.dart';
import '../../../../../shared/widgets/markdown_image.dart';
import '../diagram_block.dart';
import '../lightweight_markdown.dart';
import '../markdown_inline_html.dart';
import '../message_bubble.dart' show MessageBubble;
import '../search_display_text.dart';
import '../search_highlight_text.dart';
import '../search_occurrence.dart';

export '../search_highlight_text.dart' show SearchHighlightKey;
import 'generated_workspace_image.dart';
import 'processed_markdown_cache.dart';
import '../markdown_answer_builders.dart';
import '../markdown_answer_table.dart';
import 'code_bubble.dart';
import '../markdown_code_highlight.dart';
import '../markdown_raw_source.dart';
import '../markdown_source_chips.dart';
import 'text_only_code_block.dart';
import '../message_link_opener.dart';
import '../message_text_direction.dart';

part 'text_bubble_images.dart';
part 'text_bubble_tap_targets.dart';

/// Controls which rich blocks a text bubble may create.
enum MessageTextRichContentPolicy {
  /// Ordinary chat behavior, including deferred remote images and diagrams.
  full,

  /// Text, links, and code only. Images and executable diagrams stay inert.
  textOnly,

  /// Native UI blocks, with remote images and diagrams still inert.
  nativeUi,
}

/// Semantic surface behind message text that can contain links.
enum MessageTextSurfaceRole {
  standard,
  outgoingPrimaryContainer,
  outgoingBubbleGradient,
}

/// Renders the textual body of a message bubble.
///
/// Picks between three rendering paths based on content shape:
///
/// 1. **User**: plain [SelectableText] (no markdown). Desktop gets a styled
///    context menu (Copy / Select All / Delete) via [contextMenuBuilder];
///    mobile uses Flutter defaults.
/// 2. **Simple assistant**: [LightweightMarkdown] — the fast inline-only
///    path picked when [MarkdownComplexityAnalyzer] reports
///    `MarkdownComplexity.simple`. ~2-5ms render budget.
/// 3. **Complex assistant**: [GptMarkdown], wrapped in a [SelectionArea] on
///    desktop — full pipeline with image/code/link builders. Code fences
///    delegate to [CodeBubble]; `mermaid`/`svg` fences delegate to
///    [DiagramBlockWidget]. ~50-75ms.
///
/// When [highlightQuery] is non-empty, both user and assistant paths
/// short-circuit to styled rendered text with inline search backgrounds.
///
/// Processed markdown is memoised on a bounded shared cache keyed by
/// message and source so a stable conversation doesn't pay
/// the preprocess cost on every rebuild.
class TextBubble extends ConsumerWidget {
  final Message? message;
  final String? content;
  final bool isUser;
  final String? highlightQuery;
  final SearchTextRange? highlightRange;
  final bool registerHighlightKey;
  final VoidCallback? onDelete;
  final String? contentOverride;
  final bool selectionOwnedByAncestor;
  final MessageTextRichContentPolicy richContentPolicy;
  final MessageTextSurfaceRole surfaceRole;
  final bool freshArrival;
  final Future<bool> Function(String text)? onUiBlockSend;

  const TextBubble({
    super.key,
    required this.message,
    this.content,
    required this.isUser,
    this.highlightQuery,
    this.highlightRange,
    this.registerHighlightKey = false,
    this.onDelete,
    this.contentOverride,
    this.selectionOwnedByAncestor = false,
    this.richContentPolicy = MessageTextRichContentPolicy.full,
    this.surfaceRole = MessageTextSurfaceRole.standard,
    this.freshArrival = false,
    this.onUiBlockSend,
  }) : assert(content == null);

  /// Renders text without creating a render-only database message.
  const TextBubble.content({
    super.key,
    required this.content,
    required this.isUser,
    this.highlightQuery,
    this.highlightRange,
    this.registerHighlightKey = false,
    this.onDelete,
    this.selectionOwnedByAncestor = false,
    this.richContentPolicy = MessageTextRichContentPolicy.full,
    this.surfaceRole = MessageTextSurfaceRole.standard,
    this.freshArrival = false,
    this.onUiBlockSend,
  }) : message = null,
       contentOverride = null;

  String _getProcessedMarkdown([String? segment]) {
    final source = segment ?? _effectiveContent;
    final prepared = ProcessedMarkdownCache.shared.get(message?.id, source);
    if (!prepared.contains('\u200b')) return prepared;
    // Reuse offscreen warming. If the source has no such character, every
    // break in the display cache was added for layout and can be removed.
    // Authored breaks need the raw preparation path so copy stays faithful.
    return source.contains('\u200b')
        ? rawAnswerMarkdownCache.get(message?.id, source)
        : prepared.replaceAll('\u200b', '');
  }

  String get _effectiveContent =>
      contentOverride ?? content ?? message!.content;

  String _readableContent(BuildContext context) => isUser
      ? _effectiveContent
      : readableUiAnswer(
          context,
          _effectiveContent,
          isStreaming: message?.status == MessageStatus.streaming,
        );

  void _openLinkHandled(BuildContext context, WidgetRef ref, String url) {
    final original = message;
    if (original == null) {
      openMessageLink(url, context: context);
      return;
    }
    openConversationMessageLink(
      url,
      context: context,
      ref: ref,
      conversationId: original.conversationId,
    );
  }

  /// Copy the entire message content to clipboard (whole message, not selection).
  Future<void> _copyWholeMessage(BuildContext context, WidgetRef ref) async {
    HapticHelper.selection();
    final clipboardService = ref.read(chatClipboardControllerProvider);
    final content = markdownDetailsCopyText(
      _readableContent(context),
      defaultSummary: AppLocalizations.of(
        context,
      )!.markdownDetailsDefaultSummary,
    );
    final imageUrl = MessageBubble.extractImageUrl(_effectiveContent);
    final l10n = AppLocalizations.of(context)!;

    final copied = await (() async {
      if (imageUrl != null) {
        final cleanText = MessageBubble.getCleanTextContent(content);
        await clipboardService.copyPlainText(
          cleanText.isNotEmpty ? cleanText : l10n.generatedImage,
        );
        return true;
      }
      if (isUser) {
        await clipboardService.copyPlainText(content);
        return true;
      }
      return clipboardService.copyAsRichText(content);
    })();
    if (!copied || !context.mounted) return;
    AppFeedback.success(
      context,
      l10n.copiedToClipboard,
      placement: ToastPlacement.aboveComposer,
    );
  }

  /// Show context menu on right-click (desktop only).
  /// Used only for search-highlighted text paths (non-selectable).
  Future<void> _showContextMenu(
    BuildContext context,
    WidgetRef ref,
    Offset position,
  ) async {
    if (!PlatformUI.isDesktop) return;

    final l10n = AppLocalizations.of(context)!;
    final colorScheme = Theme.of(context).colorScheme;

    final value = await showAppMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(
        position.dx,
        position.dy,
        position.dx + 1,
        position.dy + 1,
      ),
      items: [
        PopupMenuItem(
          value: 'copy',
          child: Row(
            children: [
              Icon(AppIcons.copy, size: 20, color: colorScheme.onSurface),
              const SizedBox(width: 12),
              Text(l10n.copy),
            ],
          ),
        ),
        if (onDelete != null) ...[
          const PopupMenuDivider(),
          PopupMenuItem(
            value: 'delete',
            child: Row(
              children: [
                Icon(AppIcons.delete, size: 20, color: colorScheme.error),
                const SizedBox(width: 12),
                Text(l10n.delete, style: TextStyle(color: colorScheme.error)),
              ],
            ),
          ),
        ],
      ],
    );
    if (value == null || !context.mounted) return;
    HapticHelper.selection();
    switch (value) {
      case 'copy':
        final copied = await runGuardedAction<bool>(
          context,
          event: LogEvents.chatMessageContextActionFailed,
          action: () async {
            final clipboardService = ref.read(chatClipboardControllerProvider);
            // Strip image data from content before copying
            final content = markdownDetailsCopyText(
              _readableContent(context),
              defaultSummary: AppLocalizations.of(
                context,
              )!.markdownDetailsDefaultSummary,
            );
            final imageUrl = MessageBubble.extractImageUrl(_effectiveContent);
            if (imageUrl != null) {
              final cleanText = MessageBubble.getCleanTextContent(content);
              await clipboardService.copyPlainText(
                cleanText.isNotEmpty ? cleanText : l10n.generatedImage,
              );
              return true;
            }
            if (isUser) {
              await clipboardService.copyPlainText(content);
              return true;
            }
            return clipboardService.copyAsRichText(content);
          },
          failureMessage: (l10n) => l10n.unknownError,
        );
        if (copied == true && context.mounted) {
          AppFeedback.success(
            context,
            l10n.copiedToClipboard,
            placement: ToastPlacement.aboveComposer,
          );
        }
        break;
      case 'delete':
        onDelete?.call();
        break;
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final colorScheme = Theme.of(context).colorScheme;
    final safeContent = isUser || (highlightQuery?.isNotEmpty ?? false)
        ? Utf16Sanitizer.prepareForTextLayout(_effectiveContent)
        : _effectiveContent;

    // User messages use simple SelectableText (no markdown rendering)
    if (isUser) {
      // Use highlighted text if search query is provided
      if (highlightQuery != null && highlightQuery!.isNotEmpty) {
        final highlightedWidget = SearchHighlightText(
          text: safeContent,
          query: highlightQuery!,
          textColor: colorScheme.onSurface,
          highlightRange: highlightRange,
          registerHighlightKey: registerHighlightKey,
          messageId: message?.id,
        );

        if (PlatformUI.isDesktop) {
          return _RightClickHandler(
            onRightClick: (position) async {
              await _showContextMenu(context, ref, position);
            },
            child: highlightedWidget,
          );
        }
        final directional = Directionality(
          textDirection: messageTextDirection(safeContent),
          child: highlightedWidget,
        );
        return selectionOwnedByAncestor
            ? directional
            : _AdaptiveSelectionArea(child: directional);
      }

      return SelectableText(
        safeContent,
        textDirection: messageTextDirection(safeContent),
        style: TextStyle(color: colorScheme.onSurface),
        // Desktop keeps the styled menu; mobile must receive a non-null
        // adaptive builder or SelectableText suppresses its toolbar.
        contextMenuBuilder: PlatformUI.isDesktop
            ? (context, editableTextState) {
                final l10n = AppLocalizations.of(context)!;
                final hasSelection =
                    !editableTextState.textEditingValue.selection.isCollapsed;
                return _styledContextMenu(
                  context,
                  editableTextState.contextMenuAnchors.primaryAnchor,
                  [
                    _contextMenuItem(
                      context,
                      icon: AppIcons.copy,
                      label: l10n.copy,
                      onPressed: () {
                        if (hasSelection) {
                          editableTextState.copySelection(
                            SelectionChangedCause.toolbar,
                          );
                        } else {
                          _copyWholeMessage(context, ref);
                        }
                      },
                    ),
                    _contextMenuItem(
                      context,
                      icon: AppIcons.selectAll,
                      label: l10n.selectAll,
                      onPressed: () {
                        editableTextState.selectAll(
                          SelectionChangedCause.toolbar,
                        );
                      },
                    ),
                    if (onDelete != null) ...[
                      Divider(height: 1, color: colorScheme.outlineVariant),
                      _contextMenuItem(
                        context,
                        icon: AppIcons.delete,
                        label: l10n.delete,
                        color: colorScheme.error,
                        onPressed: () => onDelete?.call(),
                      ),
                    ],
                  ],
                );
              }
            : _adaptiveEditableTextContextMenu,
      );
    }

    // Use memoized markdown processing to avoid recomputation on rebuilds

    // A search query draws its highlights over one flat text, which markdown
    // and selection make brittle. The Markdown is laid out as styled text
    // instead, so the message still reads as itself, not as its source.
    // Disclosures open as their summary and body, as Copy flattens them, so a
    // match inside one is never folded away.
    if (highlightQuery != null && highlightQuery!.isNotEmpty) {
      final display = SearchDisplayText.markdown(
        markdownDetailsCopyText(
          readablePlainUiAnswer(context, safeContent),
          defaultSummary: AppLocalizations.of(
            context,
          )!.markdownDetailsDefaultSummary,
        ),
        query: highlightQuery!,
      );
      final highlightedWidget = SearchHighlightText(
        text: display.text,
        query: highlightQuery!,
        textColor: colorScheme.onSurfaceVariant,
        display: display,
        linkColor: _linkColor(context),
        highlightRange: highlightRange is RenderedSearchTextRange
            ? highlightRange
            : display.rangeFrom(safeContent, highlightRange),
        registerHighlightKey: registerHighlightKey,
        messageId: message?.id,
      );

      if (PlatformUI.isDesktop) {
        return _RightClickHandler(
          onRightClick: (position) async {
            await _showContextMenu(context, ref, position);
          },
          child: highlightedWidget,
        );
      }
      return selectionOwnedByAncestor
          ? highlightedWidget
          : _AdaptiveSelectionArea(child: highlightedWidget);
    }

    if (!isUser && richContentPolicy != MessageTextRichContentPolicy.textOnly) {
      return UiAwareMarkdown(
        messageId: message?.id,
        isStreaming: message?.status == MessageStatus.streaming,
        // Visual blocks are JSON: layout soft breaks inside a long line make
        // them unparseable. Prose segments get the layout preparation in
        // _getProcessedMarkdown, and block sources where they are displayed.
        text: Utf16Sanitizer.repair(_effectiveContent),
        onUiBlockSend: onUiBlockSend,
        selectionOwnedByAncestor: selectionOwnedByAncestor,
        markdownBuilder: (text) => _renderMarkdown(
          context,
          ref,
          _inlineGeneratedImages(_getProcessedMarkdown(text)),
        ),
      );
    }
    return _renderMarkdown(context, ref, _getProcessedMarkdown());
  }

  Widget _renderMarkdown(
    BuildContext context,
    WidgetRef ref,
    String cleanedContent, {
    int depth = 0,
    bool selectionInDetails = false,
  }) {
    final selectionOwnedByAncestor =
        this.selectionOwnedByAncestor || selectionInDetails;
    final colorScheme = Theme.of(context).colorScheme;
    // Desktop wraps the whole segmented message in one selection area, so its
    // parts must not add their own. On mobile each part keeps the ordinary
    // per-part selectable path, which is what keeps link taps reliable.
    final desktopSelection = PlatformUI.isDesktop && !selectionOwnedByAncestor;
    final partsOwnSelection = selectionOwnedByAncestor || desktopSelection;
    if (depth < 3) {
      final segments = splitMarkdownDetails(cleanedContent, depth: depth);
      if (segments.any((s) => s is MarkdownDetailsSegment)) {
        final segmented = Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            for (var i = 0; i < segments.length; i++)
              switch (segments[i]) {
                MarkdownTextSegment(:final text) => _renderMarkdown(
                  context,
                  ref,
                  text,
                  depth: 3,
                  selectionInDetails: partsOwnSelection,
                ),
                MarkdownDetailsSegment(
                  :final summary,
                  :final body,
                  :final initiallyOpen,
                  :final isClosed,
                ) =>
                  MarkdownDetailsSection(
                    key: ValueKey(i),
                    summary: summary.isEmpty
                        ? AppLocalizations.of(
                            context,
                          )!.markdownDetailsDefaultSummary
                        : summary,
                    initiallyOpen: initiallyOpen,
                    isClosed: isClosed,
                    onLinkTap: (url) => _openLinkHandled(context, ref, url),
                    bodyBuilder: (context) => _renderMarkdown(
                      context,
                      ref,
                      body,
                      depth: depth + 1,
                      selectionInDetails: partsOwnSelection,
                    ),
                  ),
              },
          ],
        );
        return desktopSelection
            ? _desktopSelectionArea(context, ref, segmented)
            : segmented;
      }
      cleanedContent = segments
          .whereType<MarkdownTextSegment>()
          .map((s) => s.text)
          .join();
    }
    // For assistant messages, render markdown
    // On desktop: Wrap in SelectionArea for text selection + right-click menu
    // On mobile: Skip SelectionArea due to Flutter bug (null check in _showToolbar)
    //            Users can use Copy button below message instead

    // Analyze content complexity to choose optimal renderer
    final complexity = MarkdownComplexityAnalyzer.analyze(cleanedContent);

    // Fast path: Use lightweight renderer for simple inline-only content (~2-5ms)
    if (complexity == MarkdownComplexity.simple &&
        !hasAnswerInlineCode(cleanedContent) &&
        Utf16Sanitizer.prepareForTextLayout(cleanedContent) == cleanedContent &&
        !_needsRichInline(cleanedContent)) {
      return Theme(
        data: Theme.of(context).copyWith(
          colorScheme: colorScheme.copyWith(primary: context.chroma.accentInk),
        ),
        child: Directionality(
          textDirection: messageTextDirection(cleanedContent),
          child: Align(
            alignment: AlignmentDirectional.topStart,
            child: LightweightMarkdown(
              markerEmoji: !isUser,
              content: cleanedContent,
              textAlign: TextAlign.start,
              selectionOwnedByAncestor: selectionOwnedByAncestor,
              linkInk: switch (surfaceRole) {
                MessageTextSurfaceRole.standard => MarkdownLinkInk.accent,
                MessageTextSurfaceRole.outgoingPrimaryContainer =>
                  MarkdownLinkInk.onPrimaryContainer,
                MessageTextSurfaceRole.outgoingBubbleGradient =>
                  MarkdownLinkInk.inheritedForeground,
              },
              style:
                  (isUser ? AppTypography.userBubble : AppTypography.chatBody)
                      .copyWith(color: context.chroma.textPrimary),
              onLinkTap: (url, _) => _openLinkHandled(context, ref, url),
              // On desktop: styled context menu with Copy, Select All, Delete
              contextMenuBuilder: PlatformUI.isDesktop
                  ? (context, editableTextState) {
                      final l10n = AppLocalizations.of(context)!;
                      final hasSelection = !editableTextState
                          .textEditingValue
                          .selection
                          .isCollapsed;
                      return _styledContextMenu(
                        context,
                        editableTextState.contextMenuAnchors.primaryAnchor,
                        [
                          _contextMenuItem(
                            context,
                            icon: AppIcons.copy,
                            label: l10n.copy,
                            onPressed: () {
                              if (hasSelection) {
                                editableTextState.copySelection(
                                  SelectionChangedCause.toolbar,
                                );
                              } else {
                                _copyWholeMessage(context, ref);
                              }
                            },
                          ),
                          _contextMenuItem(
                            context,
                            icon: AppIcons.selectAll,
                            label: l10n.selectAll,
                            onPressed: () {
                              editableTextState.selectAll(
                                SelectionChangedCause.toolbar,
                              );
                            },
                          ),
                          if (onDelete != null) ...[
                            Divider(
                              height: 1,
                              color: colorScheme.outlineVariant,
                            ),
                            _contextMenuItem(
                              context,
                              icon: AppIcons.delete,
                              label: l10n.delete,
                              color: colorScheme.error,
                              onPressed: () => onDelete?.call(),
                            ),
                          ],
                        ],
                      );
                    }
                  : _adaptiveEditableTextContextMenu,
            ),
          ),
        ),
      );
    }

    // Slow path: Full GptMarkdown for complex content (~50-75ms).
    final optOutOfSelection = PlatformUI.isDesktop && !selectionOwnedByAncestor;
    Widget buildMarkdown({_MarkdownTapTargets? tapTargets}) => Directionality(
      textDirection: messageTextDirection(cleanedContent),
      child: MediaQuery.removePadding(
        context: context,
        removeTop: true,
        removeBottom: true,
        removeLeft: true,
        removeRight: true,
        child: _CitationScope(
          content: _effectiveContent,
          child: GptMarkdown(
            cleanedContent,
            components: [
              MarkdownSourceListMd(),
              ...answerMathComponents(
                linearMarkdownComponents(
                  MarkdownComponent.globalComponents,
                  answerStyle: true,
                ),
              ),
            ],
            inlineComponents: answerMathComponents(
              chatInlineMarkdownComponents(),
            ),
            highlightBuilder: MarkdownBlockBuilders.inlineCode,
            tableBuilder: (context, rows, style, config) =>
                MarkdownAnswerTable(rows: rows, config: config),
            style: (isUser ? AppTypography.userBubble : AppTypography.chatBody)
                .copyWith(color: context.chroma.textPrimary),
            onLinkTap: (url, title) {
              // A mobile finger tap was already opened by the raw-pointer
              // targets; what reaches the renderer's recognizer after it is
              // that same tap, while a screen reader's tap has no pointer.
              if (tapTargets?.consumePointerEcho() ?? false) return;
              _openLinkHandled(context, ref, url);
            },
            sourceTagBuilder: (_, number, _) => _CitationBadge(
              number: number,
              onOpen: (url) => _openLinkHandled(context, ref, url),
              targets: tapTargets,
              optOutOfSelection: optOutOfSelection,
            ),
            imageBuilder: (_, imageUrl, _, _) {
              if (richContentPolicy != MessageTextRichContentPolicy.full) {
                return const _TextOnlyImagePlaceholder();
              }
              final generated = _generatedImage(
                context,
                ref,
                imageUrl,
                markdown: cleanedContent,
                tapTargets: tapTargets,
                optOutOfSelection: optOutOfSelection,
              );
              if (generated != null) return generated;
              return buildMarkdownImage(context, imageUrl, null, null);
            },
            codeBuilder: (_, language, code, closed) {
              final lang = language.trim().toLowerCase();
              if (richContentPolicy != MessageTextRichContentPolicy.full) {
                return MarkdownCodeFence(
                  isStreaming: !closed,
                  child: TextOnlyCodeBlock(language: language, code: code),
                );
              }
              if (closed && (lang == 'mermaid' || lang == 'svg')) {
                return DiagramBlockWidget(
                  code: code,
                  type: lang == 'mermaid'
                      ? DiagramType.mermaid
                      : DiagramType.svg,
                  colorScheme: colorScheme,
                );
              }
              return MarkdownCodeFence(
                isStreaming: !closed,
                child: CodeBubble(
                  language: language,
                  code: code,
                  freshArrival: freshArrival && !isUser,
                ),
              );
            },
            linkBuilder: (context, textSpan, url, style) {
              final linkText = MouseRegion(
                cursor: SystemMouseCursors.click,
                child: Builder(
                  builder: (context) {
                    final linkColor = _linkColor(context);
                    return Text.rich(
                      TextSpan(
                        children: [
                          markdownLinkWithInk(
                            textSpan,
                            linkColor,
                            context.chroma.accentBorder,
                          ),
                        ],
                        style: style.copyWith(
                          color: linkColor,
                          decoration: TextDecoration.underline,
                          decorationColor: context.chroma.accentBorder,
                          decorationThickness: 1,
                        ),
                      ),
                    );
                  },
                ),
              );
              // Desktop links opt out of the surrounding SelectionArea. On mobile,
              // the outer raw-pointer wrapper distinguishes taps from selection.
              if (optOutOfSelection) {
                return SelectionContainer.disabled(child: linkText);
              }
              return tapTargets == null
                  ? linkText
                  : _MarkdownTapTarget(
                      targets: tapTargets,
                      url: url,
                      child: linkText,
                    );
            },
          ),
        ),
      ),
    );

    if (!PlatformUI.isDesktop && !selectionOwnedByAncestor) {
      return _SelectableMarkdown(
        builder: (targets) => buildMarkdown(tapTargets: targets),
        onLinkTap: (url) => _openLinkHandled(context, ref, url),
      );
    }

    final markdownWidget = buildMarkdown();

    if (selectionOwnedByAncestor) return markdownWidget;

    return _desktopSelectionArea(context, ref, markdownWidget);
  }

  /// Link ink that stays readable on the surface behind this text.
  Color _linkColor(BuildContext context) => switch (surfaceRole) {
    MessageTextSurfaceRole.standard => context.chroma.accentInk,
    MessageTextSurfaceRole.outgoingPrimaryContainer => Theme.of(
      context,
    ).colorScheme.onPrimaryContainer,
    MessageTextSurfaceRole.outgoingBubbleGradient => context.chroma.textPrimary,
  };

  /// Desktop selection with the styled Copy / Select all / Delete menu.
  ///
  /// Mobile never gets a raw [SelectionArea] here: it competes with link
  /// taps, which is why the mobile path uses [_SelectableMarkdown].
  Widget _desktopSelectionArea(
    BuildContext context,
    WidgetRef ref,
    Widget child,
  ) {
    final colorScheme = Theme.of(context).colorScheme;
    return SelectionArea(
      contextMenuBuilder: (context, selectableRegionState) {
        final l10n = AppLocalizations.of(context)!;
        // Check if text is selected by looking for a Copy item
        final nativeItems = selectableRegionState.contextMenuButtonItems;
        final hasSelection = nativeItems.any(
          (item) => item.type == ContextMenuButtonType.copy,
        );
        return _styledContextMenu(
          context,
          selectableRegionState.contextMenuAnchors.primaryAnchor,
          [
            _contextMenuItem(
              context,
              icon: AppIcons.copy,
              label: l10n.copy,
              onPressed: () {
                if (hasSelection) {
                  // Use native copy action (avoids deprecated API)
                  nativeItems
                      .firstWhere((i) => i.type == ContextMenuButtonType.copy)
                      .onPressed
                      ?.call();
                } else {
                  _copyWholeMessage(context, ref);
                }
              },
            ),
            _contextMenuItem(
              context,
              icon: AppIcons.selectAll,
              label: l10n.selectAll,
              onPressed: () {
                // Use native selectAll action
                final selectAllItems = nativeItems.where(
                  (i) => i.type == ContextMenuButtonType.selectAll,
                );
                if (selectAllItems.isNotEmpty) {
                  selectAllItems.first.onPressed?.call();
                }
              },
            ),
            if (onDelete != null) ...[
              Divider(height: 1, color: colorScheme.outlineVariant),
              _contextMenuItem(
                context,
                icon: AppIcons.delete,
                label: l10n.delete,
                color: colorScheme.error,
                onPressed: () => onDelete?.call(),
              ),
            ],
          ],
        );
      },
      child: child,
    );
  }
}

Widget _adaptiveEditableTextContextMenu(
  BuildContext context,
  EditableTextState editableTextState,
) {
  final items = List<ContextMenuButtonItem>.of(
    editableTextState.contextMenuButtonItems,
  );
  final value = editableTextState.textEditingValue;
  final selection = value.selection;
  final selectedText = selection.isValid && !selection.isCollapsed
      ? selection.textInside(value.text)
      : '';
  _addShareFallback(context, items, selectedText);

  return AdaptiveTextSelectionToolbar.buttonItems(
    anchors: editableTextState.contextMenuAnchors,
    buttonItems: items,
  );
}

void _addShareFallback(
  BuildContext context,
  List<ContextMenuButtonItem> items,
  String selectedText,
) {
  if (selectedText.trim().isEmpty ||
      items.any((item) => item.type == ContextMenuButtonType.share)) {
    return;
  }

  final shareItem = ContextMenuButtonItem(
    label: AppLocalizations.of(context)!.share,
    type: ContextMenuButtonType.custom,
    onPressed: () {
      ContextMenuController.removeAny();
      unawaited(
        runGuardedAction<void>(
          context,
          event: LogEvents.chatSelectionShareFailed,
          action: () async {
            await SharePlus.instance.share(ShareParams(text: selectedText));
          },
          failureMessage: (l10n) => l10n.failedToShare(l10n.unknownError),
        ).catchError((Object error, StackTrace stackTrace) {
          AppLogger.instance.event(
            LogEvents.chatSelectionShareFailed,
            error: error,
            stackTrace: stackTrace,
          );
        }),
      );
    },
  );
  final selectAllIndex = items.indexWhere(
    (item) => item.type == ContextMenuButtonType.selectAll,
  );
  items.insert(selectAllIndex < 0 ? items.length : selectAllIndex, shareItem);
}

/// SelectionArea with a guaranteed adaptive toolbar and a share fallback for
/// platforms where Flutter does not provide one for selectable regions.
class _AdaptiveSelectionArea extends StatefulWidget {
  const _AdaptiveSelectionArea({required this.child});

  final Widget child;

  @override
  State<_AdaptiveSelectionArea> createState() => _AdaptiveSelectionAreaState();
}

class _AdaptiveSelectionAreaState extends State<_AdaptiveSelectionArea> {
  String _selectedText = '';

  @override
  Widget build(BuildContext context) {
    return SelectionArea(
      onSelectionChanged: (content) {
        _selectedText = content?.plainText ?? '';
      },
      contextMenuBuilder: (context, selectableRegionState) {
        final items = List<ContextMenuButtonItem>.of(
          selectableRegionState.contextMenuButtonItems,
        );
        _addShareFallback(context, items, _selectedText);
        return AdaptiveTextSelectionToolbar.buttonItems(
          anchors: selectableRegionState.contextMenuAnchors,
          buttonItems: items,
        );
      },
      child: widget.child,
    );
  }
}

/// Build a styled semantic context-menu surface anchored at [anchor].
///
/// Used by [TextBubble]'s right-click and selection menus. The menu auto-clamps
/// inside the viewport via [_ContextMenuPositionDelegate].
Widget _styledContextMenu(
  BuildContext context,
  Offset anchor,
  List<Widget> children,
) {
  return CustomSingleChildLayout(
    delegate: _ContextMenuPositionDelegate(anchor),
    child: TapRegion(
      onTapOutside: (_) => ContextMenuController.removeAny(),
      child: ClipRRect(
        borderRadius: AppRadius.rM,
        child: Material(
          type: MaterialType.transparency,
          child: Container(
            decoration: BoxDecoration(
              color: context.chroma.surface,
              borderRadius: AppRadius.rM,
              border: Border.all(color: context.chroma.borderSubtle),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.35),
                  blurRadius: 24,
                  offset: const Offset(0, 8),
                ),
              ],
            ),
            child: IntrinsicWidth(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: children,
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

/// One row inside a [_styledContextMenu] — icon + label, hover-tinted.
Widget _contextMenuItem(
  BuildContext context, {
  required IconData icon,
  required String label,
  required VoidCallback onPressed,
  Color? color,
}) {
  return InkWell(
    onTap: () {
      ContextMenuController.removeAny();
      onPressed();
    },
    hoverColor: context.chroma.surfaceRaised,
    highlightColor: context.chroma.surfaceInteractive,
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: Row(
        children: [
          Icon(icon, size: 20, color: color ?? context.chroma.textPrimary),
          const SizedBox(width: 12),
          Text(
            label,
            style: TextStyle(color: color ?? context.chroma.textPrimary),
          ),
        ],
      ),
    ),
  );
}

/// Layout delegate that positions a context menu at the given anchor point,
/// clamped within the available screen bounds.
class _ContextMenuPositionDelegate extends SingleChildLayoutDelegate {
  final Offset anchor;

  _ContextMenuPositionDelegate(this.anchor);

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) {
    return BoxConstraints.loose(constraints.biggest);
  }

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    double x = anchor.dx;
    double y = anchor.dy;
    // Keep menu within screen bounds
    if (x + childSize.width > size.width) {
      x = size.width - childSize.width;
    }
    if (y + childSize.height > size.height) {
      y = size.height - childSize.height;
    }
    return Offset(
      x.clamp(0.0, size.width - childSize.width),
      y.clamp(0.0, size.height - childSize.height),
    );
  }

  @override
  bool shouldRelayout(_ContextMenuPositionDelegate oldDelegate) =>
      anchor != oldDelegate.anchor;
}

/// Intercepts right-clicks before they reach SelectableText/SelectionArea.
///
/// Uses [Listener] with `onPointerDown` to capture pointer events at the raw
/// level — necessary because Flutter's gesture recognizers swallow secondary
/// clicks on selectable text widgets, preventing the custom context menu
/// from firing on the search-highlighted (non-selectable) path.
class _RightClickHandler extends StatelessWidget {
  final Widget child;
  final void Function(Offset position) onRightClick;

  const _RightClickHandler({required this.child, required this.onRightClick});

  @override
  Widget build(BuildContext context) {
    // Only intercept on desktop platforms - on mobile, just return child
    if (!PlatformUI.isDesktop) {
      return child;
    }

    return Listener(
      // Use onPointerDown to intercept BEFORE gesture recognizers
      onPointerDown: (event) {
        // Check for secondary button (right-click)
        if (event.buttons == kSecondaryMouseButton) {
          onRightClick(event.position);
        }
      },
      // Let all other events pass through normally
      behavior: HitTestBehavior.translucent,
      child: child,
    );
  }
}
