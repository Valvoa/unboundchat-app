// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';

import '../../../agent/data/providers/agent_runtime_provider.dart';
import '../../../../core/config/platform_ui.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/database/database.dart';
import '../../../../core/database/tables.dart' as tables;
import '../../domain/agent_message_metadata.dart';
import '../../domain/repositories/message_repository.dart';
import '../../domain/runtime_v2_message_metadata.dart';
import '../../domain/voice_send_metadata.dart';
import '../controllers/chat_scroll_controller.dart';
import '../providers/chat_streaming_controller.dart';
import '../../../../l10n/app_localizations.dart';
import 'animated_message_bubble.dart';
import 'bubbles/processed_markdown_cache.dart';
import 'search_highlight_text.dart';
import 'chat_history_cache_extent.dart';
import 'transcript_row_scope.dart';
import 'chat_content_frame.dart';
import 'chat_reading_column.dart';
import 'hermes_message_day.dart';
import 'hermes_unread_divider.dart';
import 'message_arrival_animation.dart';
import 'message_geometry.dart';
import 'message_bubble.dart' show messageAttachmentsProvider;
import 'streaming_indicator.dart';
import 'system_prompt_display.dart';
import '../../../../shared/widgets/open_rail/pixel_fx.dart';

/// The rows the transcript renders, in order.
///
/// Hidden: tool rows, legacy streaming placeholders (their text shows in the
/// separate streaming bubble), and intermediate tool-call assistants. An
/// intermediate assistant+toolCalls message is followed by a tool message
/// (originating device) or another assistant message (synced device - tool
/// messages aren't synced); the final assistant in the chain carries the
/// accumulated `toolCalls` for `ToolCallBubble`. A runtime v2 answer streams
/// from the turn state inside its own row, so that row stays visible.
List<Message> chatDisplayMessages(List<Message> messages) {
  final intermediateIds = <int>{};
  for (int i = 0; i < messages.length - 1; i++) {
    final next = messages[i + 1].role;
    if (messages[i].role == tables.MessageRole.assistant &&
        messages[i].toolCalls != null &&
        messages[i].content.isEmpty &&
        (next == tables.MessageRole.tool ||
            next == tables.MessageRole.assistant)) {
      intermediateIds.add(messages[i].id);
    }
  }
  return messages
      .where(
        (m) =>
            (m.status != tables.MessageStatus.streaming ||
                isRuntimeV2MessageRequestMetadata(m.requestMetadata)) &&
            m.role != tables.MessageRole.tool &&
            !intermediateIds.contains(m.id),
      )
      .toList();
}

/// Reversed list of message bubbles plus the in-flight streaming bubble.
///
/// Filters input `messages` to drop intermediate tool-call assistants
/// (the orchestrator may emit several across an agentic loop; only the
/// final one carries the accumulated `toolCalls` payload), prepends
/// date separators between day boundaries, and renders the streaming
/// bubble at the bottom (index 0 in the reversed list) when a session
/// is active.
///
/// Owns the `ScrollablePositionedList.builder` configuration, including padding
/// for the floating composer, the scrollbar theme, and the alignment
/// math for the reversed list. Read-only by design — message
/// mutations flow back to the host via the callbacks.
///
/// `onMessagesComputed` reports the filtered display list back to the
/// host so callbacks that need positional context (scroll-to-message,
/// scroll-to-response-start) can index into the same list the widget
/// rendered.
class ChatMessageList extends ConsumerStatefulWidget {
  const ChatMessageList({
    super.key,
    required this.messages,
    this.composerHeight = 0,
    required this.conversationId,
    required this.scroll,
    required this.highlightQuery,
    required this.searchNavigationTarget,
    required this.onMessagesComputed,
    this.hasMoreMessages = false,
    this.isLoadingMore = false,
    this.onLoadMore,
    required this.onTapImage,
    required this.onRetryFailedAssistant,
    required this.onDeleteMessage,
    required this.onRegenerateAssistant,
    required this.onEditUserMessage,
    required this.historyActionsEnabled,
    required this.onRefineResearch,
    this.onUiBlockSend,
    required this.onResumeAgentRun,
  });

  final List<Message> messages;

  /// Height of the composer overlay measured by the chat screen.
  final double composerHeight;
  final int? conversationId;
  final ChatScrollController scroll;
  final String? highlightQuery;
  final SearchNavigationTarget? searchNavigationTarget;

  /// Fires once per history build with the cached filtered display list.
  /// The snapshot is reused until the input list instance or conversation
  /// changes. A new host callback still receives it on a parent rebuild;
  /// content-only streaming bubble builds do not call this callback.
  final ValueChanged<List<Message>> onMessagesComputed;
  final bool hasMoreMessages;
  final bool isLoadingMore;
  final VoidCallback? onLoadMore;

  final ValueChanged<Attachment> onTapImage;
  final ValueChanged<Message> onRetryFailedAssistant;

  /// Owns the confirm-delete dialog + repository delete call. The
  /// widget just wires the bubble's `onDelete` to this.
  final Future<void> Function(Message) onDeleteMessage;

  final ValueChanged<Message> onRegenerateAssistant;
  final ValueChanged<Message> onEditUserMessage;
  final bool historyActionsEnabled;
  final Future<bool> Function(String text)? onUiBlockSend;
  final void Function(int messageId, String refinement) onRefineResearch;
  final Future<void> Function(String parentRunSyncId, String task)
  onResumeAgentRun;

  @override
  ConsumerState<ChatMessageList> createState() => _ChatMessageListState();
}

class _ChatMessageListState extends ConsumerState<ChatMessageList> {
  // Metadata belongs to the loaded history, rather than the lifetime of a
  // lazily mounted row. A returning row must not collapse while its attachment
  // query restarts. Bubbles still own rendering and subscribe independently,
  // so attachment changes do not rebuild the entire transcript.
  final _attachmentSubscriptions =
      <int, ProviderSubscription<AsyncValue<List<Attachment>>>>{};
  late List<Message> _displayMessages;
  late ({Set<int> pending, Set<int> latest}) _deleteExchanges;
  late Map<int, int> _displayIndexes;
  late Set<int> _replayableIds;
  late MessageArrivalTracker _arrivals;
  final _userBubbles = MessageGeometryRegistry();
  final Set<int> _streamHandoffIds = {};
  final Set<int> _streamingIds = {};
  String? _lastStreamContent;
  String? _completedStreamContent;
  final GlobalKey _waitTrailKey = GlobalKey();
  final _markdownWarmer = MarkdownPageWarmer();
  final _rows = TranscriptRows();
  late ({
    bool isStreaming,
    Set<int> deleteBlockedIds,
    bool turnActive,
    bool hasPendingMessages,
  })
  _rowState;
  final _messages = MessageGeometryRegistry();
  final _unread = MessageGeometryRegistry();
  final GlobalKey _viewportKey = GlobalKey();
  int? _lastUserTrailId;
  int? _trailedUserId;
  Timer? _sendTrailTimer;

  @override
  void initState() {
    super.initState();
    _computeDisplaySnapshot();
    _arrivals = MessageArrivalTracker(_displayMessages.map((m) => m.id));
    widget.scroll.itemPositionsListener.itemPositions.addListener(
      _requestOlderIfNeeded,
    );
  }

  @override
  void dispose() {
    for (final subscription in _attachmentSubscriptions.values) {
      subscription.close();
    }
    _sendTrailTimer?.cancel();
    _markdownWarmer.dispose();
    _rows.dispose();
    widget.scroll.itemPositionsListener.itemPositions.removeListener(
      _requestOlderIfNeeded,
    );
    super.dispose();
  }

  void _requestOlderIfNeeded() {
    if (widget.scroll.hasPendingTarget ||
        widget.scroll.messageAnchor.value ||
        !widget.hasMoreMessages ||
        widget.isLoadingMore ||
        _displayMessages.isEmpty) {
      return;
    }
    final positions = widget.scroll.itemPositionsListener.itemPositions.value;
    if (positions.any(
      (position) => position.index >= _displayMessages.length - 8,
    )) {
      widget.onLoadMore?.call();
    }
  }

  @override
  void didUpdateWidget(covariant ChatMessageList oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Repository emissions replace lists, including edits with unchanged IDs.
    // Identity avoids scanning history merely to validate the cache.
    if (!identical(oldWidget.messages, widget.messages) ||
        oldWidget.conversationId != widget.conversationId) {
      if (oldWidget.conversationId != widget.conversationId) {
        for (final subscription in _attachmentSubscriptions.values) {
          subscription.close();
        }
        _attachmentSubscriptions.clear();
        _streamingIds.clear();
        _streamHandoffIds.clear();
        _lastStreamContent = null;
        _completedStreamContent = null;
      }
      _computeDisplaySnapshot();
      if (oldWidget.conversationId != widget.conversationId) {
        _arrivals = MessageArrivalTracker(_displayMessages.map((m) => m.id));
        _trailedUserId = null;
        _sendTrailTimer?.cancel();
      } else {
        // A fast stream can finish before its streaming-status row is emitted.
        // Match the actual body only during the completion frame so a later
        // unrelated assistant (for example, sync) keeps its entrance.
        if (_completedStreamContent case final content?) {
          for (final message in _displayMessages) {
            if (message.role == tables.MessageRole.assistant &&
                message.status == tables.MessageStatus.sent &&
                message.content == content &&
                !_arrivals.hasSeen(message.id)) {
              _streamHandoffIds.add(message.id);
              _completedStreamContent = null;
              break;
            }
          }
        }
        _arrivals.update(_displayMessages.map((m) => m.id));
        _scheduleSendTrail();
      }
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _requestOlderIfNeeded();
    });
  }

  void _scheduleSendTrail() {
    final id = _lastUserTrailId;
    if (id == null || id == _trailedUserId || !_arrivals.shouldAnimate(id)) {
      return;
    }
    _trailedUserId = id;
    _sendTrailTimer?.cancel();
    _sendTrailTimer = Timer(AppMotionFx.sendTrailDelay, _emitSendTrail);
  }

  void _emitSendTrail() {
    if (!mounted || AppMotion.reduce(context)) return;
    Rect? rectOf(GlobalKey key) {
      final box = key.currentContext?.findRenderObject();
      if (box is! RenderBox || !box.hasSize) return null;
      return box.localToGlobal(Offset.zero) & box.size;
    }

    final source = _userBubbles.rectOf(_lastUserTrailId);
    final wait = rectOf(_waitTrailKey);
    if (source != null && wait != null) {
      PixelFx.trail(context, source, wait, PixelTrail.send);
    }
  }

  void _computeDisplaySnapshot() {
    final messages = widget.messages;
    _deleteExchanges = _deleteExchangeIds(messages);
    final replayStarts = <int, int>{};
    var precedingUserIndex = -1;
    var lastReplayBlocker = -1;
    for (var index = 0; index < messages.length; index++) {
      final message = messages[index];
      replayStarts[message.id] = message.role == tables.MessageRole.assistant
          ? precedingUserIndex
          : index;
      if (message.role == tables.MessageRole.user) precedingUserIndex = index;
      if (message.role == tables.MessageRole.tool ||
          message.toolCalls != null ||
          (!isRuntimeV2MessageRequestMetadata(message.requestMetadata) &&
              isAgentMessageRequestMetadata(message.requestMetadata))) {
        lastReplayBlocker = index;
      }
    }
    // A suffix is safe exactly when it starts after the last excluded row.
    // Use source rows here: hidden tool/agent rows still prohibit replay.
    _replayableIds = {
      for (final entry in replayStarts.entries)
        if (entry.value > lastReplayBlocker) entry.key,
    };
    _displayMessages = chatDisplayMessages(messages);
    _displayIndexes = {
      for (var i = 0; i < _displayMessages.length; i++)
        _displayMessages[i].id: i,
    };
    _markdownWarmer.replace(
      _displayMessages.reversed
          .where(
            (m) =>
                m.role == tables.MessageRole.assistant &&
                m.status != tables.MessageStatus.streaming,
          )
          .map((m) => (m.id, m.content)),
    );
    final displayIds = _displayMessages.map((message) => message.id).toSet();
    for (final id in _attachmentSubscriptions.keys.toList()) {
      if (!displayIds.contains(id)) {
        _attachmentSubscriptions.remove(id)!.close();
      }
    }
    final currentIds = messages.map((message) => message.id).toSet();
    _streamingIds.removeWhere((id) => !currentIds.contains(id));
    _streamHandoffIds.removeWhere((id) => !currentIds.contains(id));
    for (final message in messages) {
      if (message.role != tables.MessageRole.assistant) continue;
      if (message.status == tables.MessageStatus.streaming) {
        _streamingIds.add(message.id);
      } else if (_streamingIds.remove(message.id)) {
        _streamHandoffIds.add(message.id);
      }
    }
    int? newestUserId;
    for (final message in _displayMessages.reversed) {
      if (message.role == tables.MessageRole.user) {
        newestUserId = message.id;
        break;
      }
    }
    if (newestUserId != _lastUserTrailId) {
      _lastUserTrailId = newestUserId;
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(
      chatStreamingControllerProvider.select((state) => state.streamingContent),
      (previous, content) {
        if (content.isNotEmpty) _lastStreamContent = content;
      },
    );
    ref.listen(
      chatStreamingControllerProvider.select((state) => state.isStreaming),
      (previous, streaming) {
        if (previous != true || streaming) return;
        _completedStreamContent = _lastStreamContent;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _completedStreamContent = null;
          _lastStreamContent = null;
        });
      },
    );
    final isStreaming = ref.watch(
      chatStreamingControllerProvider.select((state) => state.isStreaming),
    );
    if (isStreaming) {
      _lastStreamContent ??= ref
          .read(chatStreamingControllerProvider)
          .streamingContent;
    }
    final turnActive =
        widget.onUiBlockSend != null &&
        widget.conversationId != null &&
        ref.watch(
              runtimeTurnStateProvider(
                widget.conversationId!,
              ).select((s) => s.value?.active),
            ) !=
            false;
    final messages = widget.messages;
    final deleteBlockedIds = isStreaming
        ? {..._deleteExchanges.pending, ..._deleteExchanges.latest}
        : _deleteExchanges.pending;
    final hasPendingMessages =
        widget.onUiBlockSend != null &&
        messages.any(
          (row) =>
              row.status == tables.MessageStatus.streaming ||
              row.status == tables.MessageStatus.sending,
        );
    final displayMessages = _displayMessages;
    _rowState = (
      isStreaming: isStreaming,
      deleteBlockedIds: deleteBlockedIds,
      turnActive: turnActive,
      hasPendingMessages: hasPendingMessages,
    );
    _rows.retain(displayMessages.map((message) => message.id));
    final scroll = widget.scroll;
    final searchNavigationTarget = widget.searchNavigationTarget;

    widget.onMessagesComputed(displayMessages);
    scroll.updateMessages(displayMessages, isStreaming: isStreaming);
    double? topOf(GlobalKey? key) {
      final box = key?.currentContext?.findRenderObject();
      return box is RenderBox && box.hasSize
          ? box.localToGlobal(Offset.zero).dy
          : null;
    }

    scroll.setMessageGeometry(
      messageTop: () =>
          (searchNavigationTarget?.messageId == scroll.messageGeometryId
              ? SearchHighlightKey.rectForMessage(scroll.messageGeometryId)?.top
              : null) ??
          (scroll.messageGeometryId == scroll.unreadMessageId
                  ? _unread.rectOf(scroll.messageGeometryId)
                  : _messages.rectOf(scroll.messageGeometryId))
              ?.top,
      viewportTop: () => topOf(_viewportKey),
      topInset: AppSpacing.m,
    );

    // If we landed on this screen with a scroll target (search nav),
    // schedule the scroll once the list has mounted.
    if (scroll.scrollTargetMessageId != null && !scroll.hasScrolledToTarget) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          scroll.scrollToTargetMessage(
            displayMessages,
            isStreaming: isStreaming,
          );
        }
      });
    }

    // Rows reach the scroll owner through the scope: to reveal a card on a
    // tap, and to ask whether the reader scrolled away from the newest edge.
    return ChatScrollScope(
      controller: scroll,
      child: Column(
        children: [
          ChatReadingColumn.measure(
            child: SystemPromptDisplay(conversationId: widget.conversationId),
          ),
          Expanded(
            child: ScrollbarTheme(
              // Auto-hide scrollbar: shows on scroll/hover, fades when
              // idle. Hover-visible covers users with trackpads or no
              // wheel.
              data: ScrollbarThemeData(
                thumbVisibility: WidgetStateProperty.resolveWith((states) {
                  if (states.contains(WidgetState.hovered)) return true;
                  return false;
                }),
                thickness: WidgetStateProperty.all(6.0),
                radius: const Radius.circular(3),
                thumbColor: WidgetStateProperty.resolveWith((states) {
                  final color = Theme.of(context).colorScheme.onSurface;
                  if (states.contains(WidgetState.hovered)) {
                    return color.withValues(alpha: 0.5);
                  }
                  return color.withValues(alpha: 0.3);
                }),
              ),
              child: LayoutBuilder(
                builder: (context, constraints) {
                  scroll.setViewportExtent(constraints.maxHeight);
                  scroll.bottomInset = widget.composerHeight > 0
                      ? widget.composerHeight + AppSpacing.s
                      : PlatformUI.isDesktop
                      ? 100
                      : 140 + MediaQuery.of(context).viewPadding.bottom;
                  return NotificationListener<ScrollMetricsNotification>(
                    onNotification: scroll.onScrollMetricsNotification,
                    child: NotificationListener<ScrollNotification>(
                      onNotification: scroll.onScrollNotification,
                      child: Listener(
                        key: _viewportKey,
                        onPointerSignal: (_) => scroll.cancelMessageAnchor(),
                        onPointerDown: (_) => scroll.pointerDown(),
                        onPointerUp: (_) => scroll.pointerUp(),
                        onPointerCancel: (_) => scroll.pointerUp(),
                        child: ScrollablePositionedList.builder(
                          minCacheExtent: chatHistoryCacheExtent(
                            constraints.maxHeight,
                          ),
                          itemScrollController: scroll.itemScrollController,
                          itemPositionsListener: scroll.itemPositionsListener,
                          scrollOffsetController: scroll.scrollOffsetController,
                          reverse: true,
                          // The overlay grows with text scale, attachments, and banners.
                          padding: EdgeInsets.only(
                            top: 12,
                            left: AppLayout.chatTranscriptGutter,
                            right: AppLayout.chatTranscriptGutter,
                            bottom: scroll.bottomInset,
                          ),
                          itemCount:
                              displayMessages.length + (isStreaming ? 1 : 0),
                          itemBuilder: (context, index) {
                            // reverse: true → index 0 is the visual bottom. The
                            // streaming bubble (if any) lives there.
                            if (index == 0 && isStreaming) {
                              // Stable, type-distinct key so toggling the streaming
                              // indicator at the visual bottom never shifts the
                              // element/State identity of the real message items that
                              // follow it in the reversed list. `String` keys can never
                              // equal the `int`-typed `ValueKey(message.id)` below.
                              return ChatReadingColumn.transcript(
                                key: const ValueKey('chat-streaming-indicator'),
                                child: _StreamingBubbleHost(
                                  scroll: scroll,
                                  waitIndicatorKey: _waitTrailKey,
                                ),
                              );
                            }
                            final messageIndex = isStreaming
                                ? displayMessages.length - index
                                : displayMessages.length - 1 - index;
                            final message = displayMessages[messageIndex];
                            _attachmentSubscriptions.putIfAbsent(
                              message.id,
                              () => ref.listenManual(
                                messageAttachmentsProvider(message.id),
                                (_, _) {},
                              ),
                            );
                            final replayableSuffix =
                                widget.historyActionsEnabled &&
                                !isStreaming &&
                                _replayableIds.contains(message.id);

                            final isScrollTarget =
                                message.id == scroll.scrollTargetMessageId;
                            final isSearchTarget =
                                searchNavigationTarget?.messageId == message.id;

                            final showDateSeparator =
                                messageIndex == 0 ||
                                !_isSameDay(
                                  message.createdAt,
                                  displayMessages[messageIndex - 1].createdAt,
                                );

                            final rowId = message.id;
                            return _rows.item(rowId, [
                              message,
                              showDateSeparator,
                              message.id == scroll.unreadMessageId,
                              isScrollTarget && !scroll.hasScrolledToTarget,
                              isSearchTarget,
                              widget.highlightQuery,
                              if (isSearchTarget) searchNavigationTarget,
                              widget.conversationId,
                              scroll,
                              _streamHandoffIds.contains(message.id),
                              _arrivals.shouldAnimate(message.id),
                              deleteBlockedIds.contains(message.id),
                              replayableSuffix,
                              isStreaming,
                              turnActive,
                              hasPendingMessages,
                              message.id == displayMessages.last.id,
                              widget.onUiBlockSend,
                              widget.onTapImage,
                              widget.onRetryFailedAssistant,
                              widget.onDeleteMessage,
                              widget.onRegenerateAssistant,
                              widget.onEditUserMessage,
                              widget.onRefineResearch,
                              widget.onResumeAgentRun,
                            ], _renderMessageRow);
                          },
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _renderMessageRow(BuildContext context, int id) {
    final displayMessages = _displayMessages;
    final messageIndex = _displayIndexes[id]!;
    final message = displayMessages[messageIndex];
    final scroll = widget.scroll;
    final isStreaming = _rowState.isStreaming;
    final deleteBlockedIds = _rowState.deleteBlockedIds;
    final turnActive = _rowState.turnActive;
    final hasPendingMessages = _rowState.hasPendingMessages;
    final replayableSuffix =
        widget.historyActionsEnabled &&
        !isStreaming &&
        _replayableIds.contains(id);
    final isScrollTarget = id == scroll.scrollTargetMessageId;
    final searchNavigationTarget = widget.searchNavigationTarget;
    final isSearchTarget = searchNavigationTarget?.messageId == id;
    final showDateSeparator =
        messageIndex == 0 ||
        !_isSameDay(
          message.createdAt,
          displayMessages[messageIndex - 1].createdAt,
        );
    final l10n = AppLocalizations.of(context)!;
    final voiceFailure =
        message.role == tables.MessageRole.user &&
            message.status == tables.MessageStatus.failed
        ? voiceSendFailureFromRequestMetadata(message.requestMetadata)
        : null;
    final messageChild = Column(
      children: [
        if (showDateSeparator) HermesMessageDay(date: message.createdAt),
        if (message.id == scroll.unreadMessageId)
          MessageGeometry(
            registry: _unread,
            id: message.id,
            child: const HermesUnreadDivider(),
          ),
        MessageGeometry(
          // Keeps the bubble's state when the unread
          // divider above it leaves the row.
          key: const ValueKey<String>('message-body'),
          registry: _messages,
          id: message.id,
          child: AnimatedMessageBubble(
            message: message,
            bubbleGeometry: _userBubbles,
            metaFade: _streamHandoffIds.contains(message.id),
            index: messageIndex,
            isNewMessage:
                _arrivals.shouldAnimate(message.id) &&
                !_streamHandoffIds.contains(message.id),
            onAnimationComplete: () => _arrivals.complete(message.id),
            highlightQuery: widget.highlightQuery,
            highlightRange: isSearchTarget
                ? searchNavigationTarget?.contentRange
                : null,
            registerHighlightKey: isSearchTarget,
            isScrollTarget: isScrollTarget && !scroll.hasScrolledToTarget,
            onTapImage: widget.onTapImage,
            onRetry:
                message.status == tables.MessageStatus.failed &&
                    message.role == tables.MessageRole.assistant
                ? () => widget.onRetryFailedAssistant(message)
                : null,
            // A voice message that was not sent names why; it has no Retry.
            failedLabel: switch (voiceFailure) {
              VoiceSendFailure.transcriptionFailed =>
                l10n.voiceNotSentTranscription,
              VoiceSendFailure.noSpeech => l10n.voiceNotSentNoSpeech,
              null => null,
            },
            failedSemanticsLabel: switch (voiceFailure) {
              VoiceSendFailure.transcriptionFailed =>
                l10n.voiceNotSentSemantics,
              VoiceSendFailure.noSpeech => l10n.voiceNotSentNoSpeechSemantics,
              null => null,
            },
            onDelete: deleteBlockedIds.contains(message.id)
                ? null
                : () => widget.onDeleteMessage(message),
            onRegenerate:
                replayableSuffix &&
                    message.role == tables.MessageRole.assistant &&
                    (message.status == tables.MessageStatus.sent ||
                        message.status == tables.MessageStatus.cancelled ||
                        message.status == tables.MessageStatus.interrupted)
                ? () => widget.onRegenerateAssistant(message)
                : null,
            onEdit:
                replayableSuffix &&
                    message.role == tables.MessageRole.user &&
                    (message.status == tables.MessageStatus.sent ||
                        message.status == tables.MessageStatus.cancelled)
                ? () => widget.onEditUserMessage(message)
                : null,
            onUiBlockSend:
                message.role == tables.MessageRole.assistant &&
                    message.id == displayMessages.last.id &&
                    message.status == tables.MessageStatus.sent &&
                    !isStreaming &&
                    !turnActive &&
                    !hasPendingMessages
                ? widget.onUiBlockSend
                : null,
            onRefineResearch:
                message.role == tables.MessageRole.assistant && !isStreaming
                ? widget.onRefineResearch
                : null,
            onResumeAgentRun: message.role == tables.MessageRole.assistant
                ? widget.onResumeAgentRun
                : null,
          ),
        ),
      ],
    );

    // Agent workbench rows keep their separate 920px frame.
    if (_hasAgentRun(message)) {
      return ChatContentFrame(
        key: ValueKey(message.id),
        frameKey: ValueKey('chat-message-frame-${message.id}'),
        child: messageChild,
      );
    }
    // The outer key preserves row identity in the reversed list.
    return ChatReadingColumn.transcript(
      key: ValueKey(message.id),
      frameKey: ValueKey('chat-message-frame-${message.id}'),
      child: messageChild,
    );
  }

  bool _isSameDay(DateTime a, DateTime b) {
    return a.year == b.year && a.month == b.month && a.day == b.day;
  }

  ({Set<int> pending, Set<int> latest}) _deleteExchangeIds(
    List<Message> messages,
  ) {
    final blocked = <int>{};
    var exchange = <int>{};
    var pending = false;
    for (final message in messages) {
      if (message.role == tables.MessageRole.user) {
        if (pending) blocked.addAll(exchange);
        exchange = <int>{};
        pending = false;
      }
      exchange.add(message.id);
      pending =
          pending ||
          message.status == tables.MessageStatus.sending ||
          message.status == tables.MessageStatus.streaming;
    }
    if (pending) blocked.addAll(exchange);
    // Legacy replies stream outside stored rows, so cache the newest exchange
    // too. Host-only rebuilds must not reread the source message list.
    return (pending: blocked, latest: exchange);
  }

  bool _hasAgentRun(Message message) {
    return agentRunSyncIdFromRequestMetadata(message.requestMetadata) != null;
  }
}

// This leaf stays subscribed while the row count is unchanged. Timestamp-only
// updates belong to the host's completion bookkeeping, not bubble rendering.
class _StreamingBubbleHost extends ConsumerStatefulWidget {
  const _StreamingBubbleHost({
    required this.scroll,
    required this.waitIndicatorKey,
  });

  final ChatScrollController scroll;
  final GlobalKey waitIndicatorKey;

  @override
  ConsumerState<_StreamingBubbleHost> createState() =>
      _StreamingBubbleHostState();
}

class _StreamingBubbleHostState extends ConsumerState<_StreamingBubbleHost> {
  String? _waitLabel;
  DateTime? _thinkingEndedAt;
  DateTime? _thinkingStartedAt;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _waitLabel ??= _captureWaitLabel();
  }

  String _captureWaitLabel() {
    final l10n = AppLocalizations.of(context)!;
    return l10n.thinking;
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(
      chatStreamingControllerProvider.select((state) => state.streamingContent),
      (previous, content) {
        if (content.isEmpty || content == previous) return;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) widget.scroll.followStreamingGrowth();
        });
      },
    );
    final bubble = ref.watch(
      chatStreamingControllerProvider.select(
        (state) => (
          content: state.streamingContent,
          thinking: state.streamingThinkingContent,
          modelId: state.streamingModelId,
          label: state.preprocessingLabel,
        ),
      ),
    );

    if (bubble.thinking.isNotEmpty && _thinkingStartedAt == null) {
      _thinkingStartedAt = ref
          .read(chatStreamingControllerProvider)
          .thinkingStartedAt;
    }

    if (bubble.content.isNotEmpty && _thinkingEndedAt == null) {
      _thinkingEndedAt = DateTime.now();
    }
    return StreamingIndicator(
      waitLabel: _waitLabel,
      thinkingStartedAt: _thinkingStartedAt,
      thinkingEndedAt: _thinkingEndedAt,
      streamingContent: bubble.content,
      streamingThinkingContent: bubble.thinking,
      streamingModelId: bubble.modelId,
      preprocessingLabel: bubble.label,
      waitIndicatorKey: widget.waitIndicatorKey,
    );
  }
}
