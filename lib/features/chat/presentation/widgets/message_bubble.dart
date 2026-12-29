// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'chat_message_time.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/platform_ui.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/database/database.dart';
import '../../../../core/database/tables.dart';
import '../../../../core/scenario_keys.dart';
import '../../../../core/utils/log_ref.dart';
import '../../../../core/utils/utf16_sanitizer.dart';
import '../../../../core/utils/markdown_normalizer.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/widgets/async_value_view.dart';
import '../../../../shared/widgets/provider_logo.dart';
import '../../../agent/data/providers/agent_run_state_provider.dart';
import '../../../agent/domain/agent_live_trace.dart';
import '../../../agent/presentation/widgets/agent_failure_report_action.dart';
import '../../data/providers/web_search_settings_provider.dart';
import '../../data/repositories/attachment_repository.dart';
import '../../domain/message_content_text.dart' as message_content_text;
import '../../domain/message_sentinels.dart';
import '../../domain/ui_blocks/ui_message_segments.dart';
import '../../domain/provider_failover_notice.dart';
import '../../domain/repositories/message_repository.dart';
import '../../domain/runtime_v2_message_metadata.dart';
import '../providers/chat_providers.dart' show thinkingDurationCacheProvider;
import 'attachments_grid.dart';
import 'bubbles/image_bubble.dart';
import 'bubbles/message_actions.dart';
import 'bubbles/text_bubble.dart';
import 'citation_section.dart';
import 'chat_agent_run_card.dart';
import 'lightweight_markdown.dart';
import 'message_links_section.dart';
import 'message_geometry.dart';
import 'research_progress_section.dart';
import 'runtime_v2_streaming_answer.dart';
import '../../../agent/presentation/widgets/runtime_v2/runtime_budget_stop.dart';
import 'search_image_gallery.dart';
import 'thinking_section.dart';
import 'tool_call_bubble.dart';

/// Provider to watch attachments for a message (reactive - updates when DB changes)
final messageAttachmentsProvider = StreamProvider.autoDispose
    .family<List<Attachment>, int>((ref, messageId) {
      final repo = ref.watch(attachmentRepositoryProvider);
      return repo.watchAttachments(messageId);
    });

class MessageBubble extends ConsumerWidget {
  final Message message;
  final MessageGeometryRegistry? bubbleGeometry;
  final bool metaFade;
  final VoidCallback? onRetry;

  /// Replaces "Failed to send" in the failed line, read by screen readers as
  /// [failedSemanticsLabel] when one is given.
  final String? failedLabel;
  final String? failedSemanticsLabel;
  final VoidCallback? onRegenerate;
  final VoidCallback? onEdit;
  final VoidCallback? onDelete;
  final void Function(Attachment attachment)? onTapImage;

  /// Optional search query to highlight in the message text
  final String? highlightQuery;
  final SearchTextRange? highlightRange;
  final bool registerHighlightKey;

  /// Whether this message is the scroll target (from search navigation)
  final bool isScrollTarget;
  final bool isFreshArrival;

  /// Sends a reply from an enabled answer block.
  final Future<bool> Function(String text)? onUiBlockSend;

  /// Called when user wants to refine research results.
  final void Function(int messageId, String refinement)? onRefineResearch;
  final Future<void> Function(String parentRunSyncId, String task)?
  onResumeAgentRun;

  const MessageBubble({
    super.key,
    required this.message,
    this.bubbleGeometry,
    this.metaFade = false,
    this.onRetry,
    this.failedLabel,
    this.failedSemanticsLabel,
    this.onRegenerate,
    this.onEdit,
    this.onDelete,
    this.onTapImage,
    this.highlightQuery,
    this.highlightRange,
    this.registerHighlightKey = false,
    this.isScrollTarget = false,
    this.isFreshArrival = false,
    this.onRefineResearch,
    this.onUiBlockSend,
    this.onResumeAgentRun,
  });

  /// Check if message content is just an attachment placeholder
  static bool _isAttachmentOnlyMessage(
    String content, [
    Map<String, dynamic>? metadata,
  ]) {
    return metadata?['agentAttachmentOnly'] == true ||
        isAttachmentOnlyMessageContent(content);
  }

  /// Build the expandable research log section if this
  /// assistant message has research metadata.
  Widget _buildResearchSection(Message message, Map<String, dynamic>? meta) {
    if (meta == null) return const SizedBox.shrink();
    final log = meta['researchLog'] as String? ?? '';
    final isRecipeDriven =
        meta['recipeBuiltInKey'] == 'deep_research' &&
        _agentRunSyncId(meta) != null;
    if (log.isEmpty && !isRecipeDriven) {
      return const SizedBox.shrink();
    }
    final isV2 = meta['version'] == 2;
    return ResearchProgressSection(
      researchLog: log,
      stepCount: meta['stepCount'] as int? ?? 0,
      sourceCount: meta['sourceCount'] as int? ?? 0,
      agentRunSyncId: meta['agentRunSyncId'] as String?,
      roundCount: isV2 ? meta['roundCount'] as int? : null,
      confidence: isV2 ? meta['confidence'] as int? : null,
      remainingGaps: isV2
          ? (meta['remainingGaps'] as List<dynamic>?)
                ?.map((e) => e.toString())
                .toList()
          : null,
      earlyExit: isV2 ? meta['earlyExit'] as bool? : null,
      onRefineResearch:
          (isV2 || isRecipeDriven) &&
              onRefineResearch != null &&
              (meta['agentRunSyncId'] as String?)?.isNotEmpty == true
          ? (refinement) => onRefineResearch!(message.id, refinement)
          : null,
    );
  }

  Map<String, dynamic>? _metadataMap(Message message) {
    final raw = message.requestMetadata;
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) return decoded;
      if (decoded is Map) {
        return decoded.map((key, value) => MapEntry(key.toString(), value));
      }
      throw const FormatException('Expected message metadata object');
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.chatMessageMetadataParseDegraded,
        fields: {'message': LogValue.ref(LogRef.rowId(message.id))},
        error: error,
        stackTrace: stackTrace,
      );
    }
    return null;
  }

  String? _agentRunSyncId(Map<String, dynamic>? metadata) {
    final raw = metadata?['agentRunSyncId'];
    if (raw is! String || raw.trim().isEmpty) return null;
    return raw;
  }

  bool _hasResearchLog(Map<String, dynamic>? metadata) {
    final log = metadata?['researchLog'];
    return (log is String && log.isNotEmpty) ||
        (metadata?['recipeBuiltInKey'] == 'deep_research' &&
            _agentRunSyncId(metadata) != null);
  }

  String? _agentResultContent(AgentRunTimelineState state) {
    final raw = state.run?.resultMarkdown?.trim();
    if (raw == null || raw.isEmpty) return null;
    if (state.status == AgentRunFeatureStatus.completed ||
        state.status == AgentRunFeatureStatus.failed ||
        state.status == AgentRunFeatureStatus.cancelled ||
        state.status == AgentRunFeatureStatus.interruptedRecoverable) {
      return raw;
    }
    return null;
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isUser = message.role == MessageRole.user;
    final colorScheme = Theme.of(context).colorScheme;
    final attachmentsAsync = ref.watch(messageAttachmentsProvider(message.id));
    // Cache web search settings once per build (not twice in conditionals)
    final webSearchSettings = ref.watch(webSearchSettingsProvider);
    final metadata = _metadataMap(message);
    final agentRunSyncId = _agentRunSyncId(metadata);
    final failoverNotice = isUser
        ? null
        : ProviderFailoverNotice.fromMetadata(metadata);
    final isResearchMessage = _hasResearchLog(metadata);
    final isAttachmentOnlyMessage = _isAttachmentOnlyMessage(
      message.content,
      metadata,
    );
    final isAgentRunCardMessage =
        !isUser && agentRunSyncId != null && !isResearchMessage;
    // A runtime v2 answer lives on the row itself (streamed live from the
    // turn state until the final text lands), not in the run's result.
    final isRuntimeV2 =
        !isUser && isRuntimeV2MessageRequestMetadata(message.requestMetadata);
    final showsRunResult = isAgentRunCardMessage && !isRuntimeV2;
    final runtimeV2Streaming =
        isRuntimeV2 && message.status == MessageStatus.streaming;
    final agentTimeline = !isUser && agentRunSyncId != null
        ? ref.watch(agentRunTimelineProvider(agentRunSyncId))
        : null;
    final agentLiveTrace = !isUser && agentRunSyncId != null && !isRuntimeV2
        ? ref.watch(agentRunLiveTraceProvider(agentRunSyncId))
        : null;
    final agentTimelineState = agentTimeline?.maybeWhen(
      data: (state) => state,
      orElse: () => null,
    );
    final failureOwnedByRun =
        isRuntimeV2 &&
        agentTimelineState?.status == AgentRunFeatureStatus.failed &&
        message.status == MessageStatus.failed;
    final agentResultContent = isRuntimeV2 || agentTimelineState == null
        ? null
        : _agentResultContent(agentTimelineState);
    final agentStreamingContent =
        !isRuntimeV2 &&
            agentResultContent == null &&
            agentTimelineState?.canCancel == true
        ? agentLiveTrace?.maybeWhen(
            data: (snapshot) {
              final content = snapshot.modelTextForLatestTurn(
                AgentModelStreamDeltaKind.finalAnswerDelta,
              );
              return content.trim().isEmpty ? null : content;
            },
            orElse: () => null,
          )
        : null;
    final agentDisplayContent = agentResultContent ?? agentStreamingContent;
    final displayContent =
        agentDisplayContent ??
        _visibleAnswer(failureOwnedByRun) ??
        message.content;
    // While an attached agent/research run is still working, an empty
    // message body is expected (the answer arrives when the run finishes) —
    // the "No response" placeholder must not show mid-run.
    final attachedRunIsLive =
        agentTimelineState != null &&
        switch (agentTimelineState.status) {
          AgentRunFeatureStatus.completed ||
          AgentRunFeatureStatus.failed ||
          AgentRunFeatureStatus.cancelled ||
          AgentRunFeatureStatus.interruptedRecoverable => false,
          AgentRunFeatureStatus.missing => false,
          _ => true,
        };

    // Build the main message widget
    Widget messageWidget = RepaintBoundary(
      child: GestureDetector(
        // Translucent ensures gesture detection works even on child widgets
        behavior: HitTestBehavior.translucent,
        // Context menus are now handled per-widget:
        // - Text: native Flutter context menu via contextMenuBuilder
        // - Images: _showImageContextMenu via onSecondaryTapUp
        // - Search highlights: _showContextMenu via _RightClickHandler
        child: Align(
          alignment: isUser
              ? AlignmentDirectional.centerEnd
              : AlignmentDirectional.centerStart,
          child: Container(
            constraints: BoxConstraints(
              // Classic user-bubble geometry: proportional on mobile and
              // capped at 720px on wide desktop panes.
              maxWidth: isUser
                  ? (PlatformUI.isDesktop
                        ? math.min(
                            MediaQuery.of(context).size.width * 0.86,
                            720,
                          )
                        : MediaQuery.of(context).size.width * 0.86)
                  : double.infinity,
            ),
            margin: EdgeInsetsDirectional.only(
              start: isUser ? 48 : 0,
              end: AppSpacing.s,
              top: isUser ? 14 : AppSpacing.s,
              bottom: isUser ? 4 : 6,
            ),
            child: Column(
              crossAxisAlignment: isUser
                  ? CrossAxisAlignment.end
                  : CrossAxisAlignment.start,
              children: [
                // Attachments preview (for user messages with images)
                attachmentsAsync.view(
                  data: (attachments) {
                    if (attachments.isEmpty) return const SizedBox.shrink();
                    return AttachmentsGrid(
                      attachments: attachments,
                      isUser: isUser,
                      onTapImage: onTapImage,
                    );
                  },
                  loading: () => const SizedBox.shrink(),
                  event: LogEvents.uiSectionUnavailable,
                  style: AsyncErrorStyle.inline,
                  fields: {
                    'section': LogValue.token('chat_message_attachments'),
                  },
                ),
                // Deep research log (for assistant messages)
                if (!isUser) _buildResearchSection(message, metadata),
                // Sender row (provider tile + model name) — assistant only.
                if (!isUser && message.modelId != null)
                  AssistantSenderRow(modelId: message.modelId),
                if (failoverNotice != null)
                  _ProviderFailoverNoticeRow(notice: failoverNotice),
                if (isAgentRunCardMessage)
                  ChatAgentRunCard(
                    runSyncId: agentRunSyncId,
                    onResume: onResumeAgentRun,
                  ),
                // Thinking/reasoning section (for assistant messages)
                if (!isUser &&
                    message.thinkingContent != null &&
                    message.thinkingContent!.isNotEmpty)
                  ThinkingSection(
                    thinkingContent: message.thinkingContent!,
                    isStreaming: message.status == MessageStatus.streaming,
                    duration: ref.watch(
                      thinkingDurationCacheProvider,
                    )[message.id],
                  ),
                // Tool call indicators (for assistant messages with tool calls)
                if (!isUser && message.toolCalls != null)
                  ToolCallBubble(
                    toolCallsJson: message.toolCalls!,
                    messageStatus: message.status,
                  ),
                if (isResearchMessage && agentDisplayContent != null)
                  if (agentResultContent != null)
                    TextBubble(
                      onUiBlockSend: onUiBlockSend,
                      message: message,
                      isUser: false,
                      freshArrival: isFreshArrival,
                      highlightQuery: highlightQuery,
                      highlightRange: highlightRange,
                      registerHighlightKey: registerHighlightKey,
                      onDelete: onDelete,
                      contentOverride: agentResultContent,
                    )
                  else
                    Semantics(
                      key: const ValueKey(ScenarioKeys.agentStreamingAnswer),
                      liveRegion: true,
                      child: LightweightMarkdown(
                        content: Utf16Sanitizer.prepareForTextLayout(
                          agentStreamingContent!,
                        ),
                        style: TextStyle(
                          color: context.chroma.textPrimary,
                          fontSize: 15,
                          height: 1.55,
                        ),
                      ),
                    ),
                if (runtimeV2Streaming)
                  RuntimeV2StreamingAnswer(
                    conversationId: message.conversationId,
                    runSyncId: agentRunSyncId,
                  )
                // Message content (hide for attachment-only messages)
                else if (!isAttachmentOnlyMessage &&
                    !showsRunResult &&
                    !(isResearchMessage && agentDisplayContent != null))
                  isUser
                      ? MessageGeometry(
                          registry: bubbleGeometry,
                          id: message.id,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 12,
                            ),
                            decoration: BoxDecoration(
                              gradient:
                                  message.status == MessageStatus.cancelled
                                  ? null
                                  : context.chroma.bubbleGradient,
                              color: message.status == MessageStatus.cancelled
                                  ? context.chroma.surface
                                  : null,
                              borderRadius: const BorderRadiusDirectional.only(
                                topStart: Radius.circular(20),
                                topEnd: Radius.circular(20),
                                bottomStart: Radius.circular(20),
                                bottomEnd: Radius.circular(8),
                              ),
                              border: Border.all(
                                color: message.status == MessageStatus.cancelled
                                    ? context.chroma.borderSubtle
                                    : context.chroma.bubbleBorder,
                                width: 1,
                              ),
                            ),
                            child: _buildContent(
                              context,
                              ref,
                              isUser,
                              colorScheme,
                              isAttachmentOnlyMessage,
                              attachedRunIsLive,
                            ),
                          ),
                        )
                      : _buildContent(
                          context,
                          ref,
                          isUser,
                          colorScheme,
                          isAttachmentOnlyMessage,
                          attachedRunIsLive,
                        ),
                if (!isAttachmentOnlyMessage &&
                    showsRunResult &&
                    agentDisplayContent != null)
                  if (agentResultContent != null)
                    TextBubble(
                      onUiBlockSend: onUiBlockSend,
                      message: message,
                      isUser: false,
                      freshArrival: isFreshArrival,
                      highlightQuery: highlightQuery,
                      highlightRange: highlightRange,
                      registerHighlightKey: registerHighlightKey,
                      onDelete: onDelete,
                      contentOverride: agentResultContent,
                    )
                  else
                    Semantics(
                      key: const ValueKey(ScenarioKeys.agentStreamingAnswer),
                      liveRegion: true,
                      child: LightweightMarkdown(
                        content: Utf16Sanitizer.prepareForTextLayout(
                          agentStreamingContent!,
                        ),
                        style: TextStyle(
                          color: context.chroma.textPrimary,
                          fontSize: 15,
                          height: 1.55,
                        ),
                      ),
                    ),
                if (!isAttachmentOnlyMessage &&
                    showsRunResult &&
                    agentTimelineState?.status == AgentRunFeatureStatus.missing)
                  Text(
                    AppLocalizations.of(context)!.agentRunUnavailable,
                    style: TextStyle(
                      color: colorScheme.onSurfaceVariant.withValues(
                        alpha: 0.5,
                      ),
                      fontStyle: FontStyle.italic,
                    ),
                  ),
                if (isRuntimeV2 && agentRunSyncId != null)
                  RuntimeBudgetStopFooter(runSyncId: agentRunSyncId),
                // Web search citations (optional - controlled by settings)
                if (!isUser &&
                    message.webSearchUsed &&
                    webSearchSettings.showCitations)
                  CitationSection(
                    messageId: message.id,
                    webSearchUsed: message.webSearchUsed,
                    messageContent: displayContent,
                  ),
                // Search images gallery (optional - controlled by settings)
                if (!isUser &&
                    message.webSearchUsed &&
                    webSearchSettings.showSearchImages)
                  SearchImageGallery(messageId: message.id),
                // Link explorer - always shows links found in message content
                MessageLinksSection(messageContent: displayContent),
                // Timestamp (model name already rendered in the assistant
                // sender row above).
                _ArrivalFade(
                  fresh: isFreshArrival || metaFade,
                  child: Padding(
                    padding: EdgeInsetsDirectional.only(
                      top: 4,
                      start: isUser ? 0 : 4,
                      end: isUser ? 4 : 0,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (isUser &&
                            message.status == MessageStatus.cancelled) ...[
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: context.chroma.surfaceRaised,
                              border: Border.all(
                                color: context.chroma.borderSubtle,
                              ),
                              borderRadius: BorderRadius.circular(
                                AppRadius.badge,
                              ),
                            ),
                            child: Text(
                              AppLocalizations.of(
                                context,
                              )!.agentChatRunStatusCancelled,
                              style: AppTypography.mono.copyWith(
                                fontSize: 11,
                                color: context.chroma.textSecondary,
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                        ],
                        Text(
                          formatChatMessageTime(context, message.createdAt),
                          style: AppTypography.mono.copyWith(
                            fontSize: 11,
                            color: context.chroma.textSecondary,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                // Empty stopped replies and attachment-only rows still need
                // a way to delete the message without copying placeholders.
                // A stopped or failed assistant reply with no text or
                // attachments deliberately has no Report action: it holds
                // no generated content to report.
                if ((displayContent.isNotEmpty && !isAttachmentOnlyMessage) ||
                    (!isUser && isAttachmentOnlyMessage) ||
                    (PlatformUI.isMobile && onDelete != null))
                  _ArrivalFade(
                    fresh: isFreshArrival || metaFade,
                    child: MessageActions(
                      message: message,
                      colorScheme: colorScheme,
                      isUser: isUser,
                      contentOverride:
                          agentDisplayContent ??
                          _visibleAnswer(failureOwnedByRun),
                      onEdit: onEdit,
                      onRegenerate: onRegenerate,
                      onDelete: onDelete,
                      showContentActions:
                          displayContent.isNotEmpty && !isAttachmentOnlyMessage,
                      showReport: !isUser && isAttachmentOnlyMessage,
                    ),
                  ),
                if (message.status == MessageStatus.failed) ...[
                  const SizedBox(height: 4),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (!failureOwnedByRun) ...[
                        Icon(
                          AppIcons.errorOutline,
                          size: 14,
                          color: colorScheme.error,
                        ),
                        const SizedBox(width: 4),
                        Flexible(
                          child: Semantics(
                            container: failedSemanticsLabel != null,
                            label: failedSemanticsLabel,
                            excludeSemantics: failedSemanticsLabel != null,
                            child: Text(
                              failedLabel ??
                                  AppLocalizations.of(context)!.failedToSend,
                              // A named reason uses the AA-derived danger ink.
                              style: Theme.of(context).textTheme.bodySmall
                                  ?.copyWith(
                                    color: failedLabel != null
                                        ? context.chroma.danger
                                        : colorScheme.error,
                                  ),
                            ),
                          ),
                        ),
                      ],
                      if (onRetry != null) ...[
                        const SizedBox(width: 8),
                        Flexible(
                          child: Wrap(
                            spacing: AppSpacing.xs,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              TextButton(
                                onPressed: onRetry,
                                style: TextButton.styleFrom(
                                  minimumSize: const Size(
                                    AppLayout.hitTarget,
                                    AppLayout.hitTarget,
                                  ),
                                  visualDensity: VisualDensity.standard,
                                ),
                                child: Text(
                                  AppLocalizations.of(context)!.retry,
                                  style: Theme.of(context).textTheme.bodySmall
                                      ?.copyWith(
                                        color: colorScheme.primary,
                                        fontWeight: FontWeight.bold,
                                      ),
                                ),
                              ),
                              if (isRuntimeV2)
                                const AgentFailureReportAction.quiet(),
                            ],
                          ),
                        ),
                      ],
                    ],
                  ),
                ],
                if (message.status == MessageStatus.cancelled) ...[
                  const SizedBox(height: 4),
                  // Show different indicator based on whether there's content
                  if (message.content.trim().isEmpty) ...[
                    // No content case - show "no response"
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          AppIcons.cancelOutlined,
                          size: 14,
                          color: colorScheme.outline,
                        ),
                        const SizedBox(width: 4),
                        Flexible(
                          child: Text(
                            AppLocalizations.of(
                              context,
                            )!.requestCancelledNoResponse,
                            style: Theme.of(context).textTheme.bodySmall
                                ?.copyWith(
                                  color: colorScheme.outline,
                                  fontStyle: FontStyle.italic,
                                ),
                          ),
                        ),
                      ],
                    ),
                  ] else ...[
                    // Has content case - show separator and "stopped"
                    _CancelledContentIndicator(colorScheme: colorScheme),
                  ],
                ],
                if (message.status == MessageStatus.interrupted) ...[
                  const SizedBox(height: AppSpacing.xs),
                  _InterruptedContentIndicator(
                    remote: metadata?['hermesInterrupted'] == true,
                  ),
                ],
                if (message.status == MessageStatus.sending) ...[
                  const SizedBox(height: 4),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      SizedBox(
                        width: 12,
                        height: 12,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: colorScheme.primary,
                        ),
                      ),
                      const SizedBox(width: 4),
                      Text(
                        AppLocalizations.of(context)!.sending,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );

    return messageWidget;
  }

  Widget _buildContent(
    BuildContext context,
    WidgetRef ref,
    bool isUser,
    ColorScheme colorScheme,
    bool isAttachmentOnlyMessage,
    bool attachedRunIsLive,
  ) {
    final runSyncId = _agentRunSyncId(_metadataMap(message));
    final failureOwnedByRun =
        message.status == MessageStatus.failed &&
        isRuntimeV2MessageRequestMetadata(message.requestMetadata) &&
        runSyncId != null &&
        ref.watch(agentRunTimelineProvider(runSyncId)).value?.status ==
            AgentRunFeatureStatus.failed;
    final visibleAnswer = _visibleAnswer(failureOwnedByRun);
    if (visibleAnswer != null && visibleAnswer.trim().isEmpty) {
      return const SizedBox.shrink();
    }

    // Don't show attachment placeholders (container is hidden by parent)
    if (isAttachmentOnlyMessage) {
      return const SizedBox.shrink();
    }

    // An attached run is still producing the answer: render nothing here —
    // the run card / research section communicates progress.
    if (!isUser && attachedRunIsLive && message.content.trim().isEmpty) {
      return const SizedBox.shrink();
    }

    if (!isUser &&
        message.content.trim().isEmpty &&
        (message.status == MessageStatus.failed ||
            message.status == MessageStatus.cancelled)) {
      return const SizedBox.shrink();
    }

    // Handle empty content for assistant messages
    if (!isUser && message.content.trim().isEmpty) {
      return Text(
        AppLocalizations.of(context)!.noResponse,
        style: TextStyle(
          color: colorScheme.onSurfaceVariant.withValues(alpha: 0.5),
          fontStyle: FontStyle.italic,
        ),
      );
    }

    // Check if content contains an image URL from image generation
    final imageUrl = extractGeneratedImageUrl(message.content);
    if (!isUser && imageUrl != null) {
      return GeneratedImageBubble(
        message: message,
        imageUrl: imageUrl,
        freshArrival: isFreshArrival,
        onDelete: onDelete,
      );
    }

    // All other content paths (user text, assistant markdown,
    // search-highlighted text) are owned by TextBubble.
    return TextBubble(
      onUiBlockSend: onUiBlockSend,
      message: message,
      contentOverride: visibleAnswer,
      isUser: isUser,
      freshArrival: isFreshArrival,
      highlightQuery: highlightQuery,
      highlightRange: highlightRange,
      registerHighlightKey: registerHighlightKey,
      onDelete: onDelete,
    );
  }

  String? _visibleAnswer([bool failureOwnedByRun = false]) {
    if ((message.status != MessageStatus.cancelled && !failureOwnedByRun) ||
        !isRuntimeV2MessageRequestMetadata(message.requestMetadata)) {
      return null;
    }
    // Old rows saved the translated stop notice as answer text. Strip only
    // that exact terminal suffix, including when the app language changed.
    final text = message.content.trimRight();
    for (final locale in AppLocalizations.supportedLocales) {
      final l10n = lookupAppLocalizations(locale);
      final notices = failureOwnedByRun
          ? [l10n.agentRuntimeTurnFailed, l10n.agentFailureCategoryNetwork]
          : [l10n.agentRuntimeTurnCancelled];
      for (final notice in notices) {
        if (text == notice) return '';
        if (text.endsWith('\n\n$notice')) {
          return text.substring(0, text.length - notice.length - 2);
        }
      }
    }
    return text;
  }

  /// Removes image payloads while preserving prose and citation destinations.
  static String getCleanTextContent(String content) =>
      message_content_text.getCleanTextContent(content);

  /// Only explicit generated payloads own the image-generation surface.
  /// Remote illustrations in ordinary answers stay in the markdown renderer.
  static String? extractGeneratedImageUrl(String content) {
    if (splitUiSegments(content).any((part) => part is! UiMarkdownSegment)) {
      return null;
    }
    String? image;
    replaceOutsideMarkdownCode(
      content,
      RegExp(
        r'!\[Generated Image\]\((https?://[^\s\)]+)\)|'
        r'(data:image/[a-zA-Z]+;base64,[A-Za-z0-9+/=]+)',
      ),
      (match) {
        image ??= match.group(1) ?? match.group(2);
        return match.group(0)!;
      },
    );
    return image;
  }

  /// Extracts the image URL from a generated image response.
  static String? extractImageUrl(String content) =>
      message_content_text.extractImageUrl(content);
}

/// Visual indicator for cancelled messages that had partial content.
///
/// Shows a dashed separator line with "Generation stopped" text to clearly
/// indicate where the AI's response was interrupted.
class _CancelledContentIndicator extends StatelessWidget {
  final ColorScheme colorScheme;

  const _CancelledContentIndicator({required this.colorScheme});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 8),
        // Dashed separator line
        Row(
          children: [
            Expanded(
              child: CustomPaint(
                size: const Size(double.infinity, 1),
                painter: _DashedLinePainter(
                  color: colorScheme.outline.withValues(alpha: 0.5),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        // "Generation stopped" indicator
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              AppIcons.stopCircleOutlined,
              size: 14,
              color: colorScheme.outline,
            ),
            const SizedBox(width: 4),
            Text(
              l10n.generationStopped,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: colorScheme.outline,
                fontStyle: FontStyle.italic,
              ),
            ),
          ],
        ),
      ],
    );
  }
}

/// Calmly distinguishes an OS-terminated answer from user cancellation or a
/// provider failure while keeping the partial response as the primary content.
class _InterruptedContentIndicator extends StatelessWidget {
  const _InterruptedContentIndicator({this.remote = false});
  final bool remote;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 2),
          child: Icon(
            AppIcons.history,
            size: 14,
            color: context.chroma.textTertiary,
          ),
        ),
        const SizedBox(width: AppSpacing.xs),
        Flexible(
          child: Text(
            remote ? l10n.agentRunInterrupted : l10n.responseInterrupted,
            style: Theme.of(
              context,
            ).textTheme.bodySmall?.copyWith(color: context.chroma.textTertiary),
          ),
        ),
      ],
    );
  }
}

/// Painter for dashed line separator
class _DashedLinePainter extends CustomPainter {
  final Color color;

  _DashedLinePainter({required this.color});

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1;

    const dashWidth = 4.0;
    const dashSpace = 3.0;
    double startX = 0;

    while (startX < size.width) {
      canvas.drawLine(Offset(startX, 0), Offset(startX + dashWidth, 0), paint);
      startX += dashWidth + dashSpace;
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

/// Sender row above an assistant message: provider tile + model name. The
/// design also calls for an optional duration suffix (e.g. "· 2.4s") which is
/// omitted until the Message schema exposes a completedAt / durationMs field.
class AssistantSenderRow extends StatelessWidget {
  final String? modelId;

  const AssistantSenderRow({super.key, this.modelId});

  /// Substring-match the model id to pick a provider tint. Defaults to
  /// OpenRouter (the navy family) since OR is the dominant route in this app.
  Color _providerColor(BuildContext context) {
    final chroma = context.chroma;
    final id = (modelId ?? '').toLowerCase();
    if (id.startsWith('openai/') || id.contains('gpt-')) {
      return chroma.pOpenAI;
    }
    if (id.startsWith('google/') || id.contains('gemini')) {
      return chroma.pGoogle;
    }
    if (id.startsWith('self/') || id.contains('local')) {
      return chroma.pSelf;
    }
    return chroma.pRouter;
  }

  String _shortName(String id) {
    final slash = id.lastIndexOf('/');
    final raw = slash >= 0 ? id.substring(slash + 1) : id;
    return MessageActions.formatModelName(raw);
  }

  @override
  Widget build(BuildContext context) {
    final color = _providerColor(context);
    final name = modelId != null ? _shortName(modelId!) : '';

    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.s),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 22,
            height: 22,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: color.withValues(alpha: 0.18),
              borderRadius: AppRadius.rS,
            ),
            child: ProviderLogo(modelId: modelId, size: 14, color: color),
          ),
          const SizedBox(width: AppSpacing.s),
          Flexible(
            child: Text(
              name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                color: context.chroma.textTertiary,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Quiet note that another provider answered the selected model, so the
/// reply's route and cost are never a surprise.
class _ProviderFailoverNoticeRow extends StatelessWidget {
  final ProviderFailoverNotice notice;

  const _ProviderFailoverNoticeRow({required this.notice});

  @override
  Widget build(BuildContext context) {
    final color = context.chroma.textTertiary;
    final text = AppLocalizations.of(context)!.providerFailoverNotice(
      providerFailoverBrandName(notice.toProvider),
      providerFailoverBrandName(notice.fromProvider),
    );
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.s),
      child: Semantics(
        container: true,
        label: text,
        excludeSemantics: true,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(AppIcons.infoOutline, size: 13, color: color),
            const SizedBox(width: AppSpacing.xs),
            Flexible(
              child: Text(text, style: TextStyle(fontSize: 12, color: color)),
            ),
          ],
        ),
      ),
    );
  }
}

class _ArrivalFade extends StatelessWidget {
  const _ArrivalFade({required this.fresh, required this.child});

  final bool fresh;
  final Widget child;

  @override
  Widget build(BuildContext context) => TweenAnimationBuilder<double>(
    key: ValueKey(fresh),
    tween: Tween(begin: fresh ? 0 : 1, end: 1),
    duration: AppMotion.accessible(context, AppMotion.med),
    curve: AppMotion.easeOut,
    builder: (context, opacity, child) =>
        Opacity(opacity: opacity, child: child),
    child: child,
  );
}
