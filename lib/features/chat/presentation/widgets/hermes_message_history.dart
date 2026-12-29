// SPDX-License-Identifier: MIT
import '../../../e2e/presentation/widgets/agent_identity_scope.dart';
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/performance/ui_work_context.dart';
import '../../../../core/utils/utf16_sanitizer.dart';
import '../../domain/ui_blocks/ui_message_segments.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/platform_ui.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/database/database.dart' show Message;
import '../../../../core/database/tables.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../hermes/hermes_media_android_export_port.dart';
import '../../../hermes/hermes_messenger.dart';
import '../../../hermes/hermes_conversation_address.dart';
import '../../../hermes/hermes_rich_message.dart';
import '../../../hermes/hermes_stock_commands.dart';
import '../../domain/hermes_cron_delivery.dart';
import '../../domain/hermes_home_notice.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../domain/hermes_display_text.dart';
import '../../domain/hermes_message_buttons.dart';
import '../../domain/hermes_tool_activity.dart';
import '../../domain/hermes_message_projection_cache.dart';
import '../../domain/repositories/message_repository.dart';
import '../controllers/message_start_scroll.dart';
import '../controllers/latest_navigation.dart';
import 'jump_to_latest_button.dart';
import 'bubbles/processed_markdown_cache.dart';
import 'search_highlight_text.dart';
import 'search_occurrence.dart';
import 'transcript_row_scope.dart';
import '../helpers/hermes_body_presentation_cache.dart';
import '../helpers/hermes_message_revision.dart';
import 'chat_history_cache_extent.dart';
import 'chat_message_time.dart';
import 'chat_reading_column.dart';
import 'hermes_delivery_status.dart';
import 'hermes_media_bubble.dart';
import 'hermes_markdown_warm_sources.dart';
import 'hermes_message_actions.dart';
import 'hermes_message_buttons_bar.dart';
import 'hermes_message_day.dart';
import 'hermes_missed_messages_divider.dart';
import 'hermes_prompt_card.dart';
import 'hermes_recovery_notice.dart';
import 'hermes_rich_message_content.dart';
import 'hermes_sender_mark.dart';
import 'hermes_unread_divider.dart';
import 'message_arrival_animation.dart';

part 'hermes_message_bubble.dart';
part 'hermes_message_reaction_snapshot.dart';
part 'hermes_message_turn_glyph.dart';

/// Index-based navigation for the isolated Hermes transcript.
class HermesMessageHistoryController implements JumpToLatestSource {
  HermesMessageHistoryController() {
    _positions.itemPositions.addListener(_updateDistance);
  }

  @override
  final ValueNotifier<bool> showLatest = ValueNotifier(false);
  double? _extentTowardLatest;
  VoidCallback? _releaseOpeningNavigation;
  bool _disposed = false;

  void _resetLatest() {
    _extentTowardLatest = null;
    showLatest.value = false;
  }

  void _updateDistance() {
    if (_disposed || _releaseOpeningNavigation == null) return;
    if (_start.isScrolling) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _updateDistance());
      return;
    }
    final positions = _positions.itemPositions.value;
    if (positions.isEmpty || _start.viewportExtent <= 0) return;
    showLatest.value = showsLatest(
      latestDistance(
        positions: positions,
        targetIndex: _start.targetIndex,
        extentBefore: _extentTowardLatest,
        newestInset: AppSpacing.s,
        viewportExtent: _start.viewportExtent,
      ),
    );
  }

  bool _recordMetrics(ScrollMetrics metrics, int depth) {
    if (metrics.axis != Axis.vertical || depth != 0) return false;
    if (metrics.hasContentDimensions && metrics.hasPixels) {
      _extentTowardLatest = metrics.extentBefore;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => _updateDistance());
    return false;
  }

  @override
  void scrollToLatest() {
    _releaseOpeningNavigation?.call();
    cancelAnchor();
    if (_disposed || !_items.isAttached) return;
    if (_reduceMotion) {
      _items.jumpTo(index: 0, alignment: 0);
    } else {
      _items.scrollTo(
        index: 0,
        alignment: 0,
        duration: AppMotion.med,
        curve: AppMotion.easeOut,
      );
    }
  }

  final ItemScrollController _items = ItemScrollController();
  final ItemPositionsListener _positions = ItemPositionsListener.create();

  late final MessageStartScroll _start = MessageStartScroll(
    items: _items,
    positions: _positions,
  );
  int? _anchoredMessageId;
  int? _geometryMessageId;
  List<int> _messageIds = const [];
  bool _unread = false;
  bool _reduceMotion = false;
  bool _review = false;
  int? _pendingReviewId;

  void requestDelivery(int messageId) => _pendingReviewId = messageId;

  // Preserve Hermes live-follow's existing newest-row visibility boundary.
  // Explicit navigation is guarded separately from this auto-follow policy.
  bool get isAtBottom {
    final positions = _positions.itemPositions.value;
    return positions.isEmpty ||
        positions.any((position) => position.index == 0);
  }

  /// The screen owns this controller across transcript error/recovery mounts.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _positions.itemPositions.removeListener(_updateDistance);
    _start.dispose();
    showLatest.dispose();
  }

  void detach() {
    cancelAnchor();
    _releaseOpeningNavigation = null;
    if (!_disposed) _resetLatest();
    _start.messageTop = null;
    _start.viewportTop = null;
  }

  void scrollToBottom() {
    cancelAnchor();
    if (_items.isAttached) _items.jumpTo(index: 0);
  }

  void cancelAnchor() {
    _start.release();
    _geometryMessageId = null;
    _anchoredMessageId = null;
    _pendingReviewId = null;
  }

  void showUnreadAnchor({
    required int messageIndex,
    required int messageCount,
  }) {
    scrollToMessage(
      messageIndex: messageIndex,
      messageCount: messageCount,
      duration: Duration.zero,
    );
    _unread = true;
  }

  void scrollToMessage({
    required int messageIndex,
    required int messageCount,
    required Duration duration,
    bool revealDelivery = false,
  }) {
    if (messageIndex < 0 || messageIndex >= messageCount) return;
    if (messageIndex < _messageIds.length) {
      _anchoredMessageId = _messageIds[messageIndex];
      _geometryMessageId = _anchoredMessageId;
    }
    _unread = false;
    _review = revealDelivery;
    _pendingReviewId = revealDelivery ? _anchoredMessageId : null;
    _start.show(
      messageCount - 1 - messageIndex,
      duration: _reduceMotion ? Duration.zero : duration,
    );
  }
}

/// Isolated Hermes transcript with authenticated, text-only rich content.
class HermesMessageHistory extends StatefulWidget {
  /// Actual cache misses, for deterministic open and snapshot contracts.
  static int envelopeComputations = 0;
  const HermesMessageHistory({
    super.key,
    required this.messages,
    required this.controller,
    this.projectionCache,
    this.presentationCache,
    this.deliveryByMessageId = const {},
    this.onRetry,
    this.onCancel,
    this.onSendAgain,
    this.onDiscard,
    this.searchNavigationTarget,
    this.highlightQuery,
    this.statusNotice,
    this.richMessages,
    this.onReply,
    this.onSendButton,
    this.canReply = false,
    this.canReplyListenable,
    this.onOpenReplyTarget,
    this.onAnswerPrompt,
    this.onPromptOtherSubmitted,
    this.onPromptSendSelectionText,
    this.promptOwner,
    this.conversationAddress,
    this.mediaEnabled = false,
    this.mediaExportScope,
    this.onLoadOlder,
    this.hasMoreOlder = false,
    this.unreadSince,
    this.historyReady = true,
    this.catchingUp = false,
  });

  /// Partition-owned pure data, reusable across route visits.
  final HermesMessageProjectionCache? projectionCache;

  /// Pure body classifications; interactive ownership stays in this route.
  final HermesBodyPresentationCache? presentationCache;
  final List<Message> messages;
  final HermesMessageHistoryController controller;
  final Map<int, HermesMessageDelivery> deliveryByMessageId;
  final ValueChanged<int>? onRetry;
  final ValueChanged<int>? onCancel;
  final ValueChanged<int>? onSendAgain;
  final ValueChanged<int>? onDiscard;
  final SearchNavigationTarget? searchNavigationTarget;
  final String? highlightQuery;
  final String? statusNotice;
  final List<HermesConversationMessage>? richMessages;
  final ValueChanged<HermesConversationMessage>? onReply;
  final Future<bool> Function(int targetLocalMessageId, String text)?
  onSendButton;
  final bool canReply;

  /// Live send admission updates controls without rebuilding the transcript.
  final ValueListenable<bool>? canReplyListenable;
  final ValueChanged<int>? onOpenReplyTarget;
  final HermesPromptAnswerCallback? onAnswerPrompt;
  final HermesPromptOtherCallback? onPromptOtherSubmitted;
  final HermesPromptSendTextCallback? onPromptSendSelectionText;
  final Object? promptOwner;
  final HermesConversationAddress? conversationAddress;
  final bool mediaEnabled;
  final HermesMediaExportScope? mediaExportScope;

  /// Asks the owner to widen the transcript window towards older messages.
  final VoidCallback? onLoadOlder;

  /// Whether older messages exist outside the currently supplied window.
  final bool hasMoreOlder;

  /// The read mark as it stood when this visit began; null shows no divider.
  ///
  /// Held by the owner for the life of the visit, so the divider stays put
  /// while the reader is here: messages arriving now are newer than this and
  /// simply extend the unread run, they never move its start.
  final DateTime? unreadSince;

  /// False until the first saved transcript snapshot has arrived.
  final bool historyReady;

  /// True while the relay is applying messages missed during a disconnect.
  final bool catchingUp;

  @override
  State<HermesMessageHistory> createState() => _HermesMessageHistoryState();
}

class _HermesMessageHistoryState extends State<HermesMessageHistory> {
  /// How close to the oldest loaded entry a drag must get to page older.
  static const int _loadOlderLeadItems = 10;

  SearchNavigationTarget? _handledTarget;
  final Object _fallbackPromptOwner = Object();
  bool _loadOlderRequested = false;
  bool _loadOlderScheduled = false;
  final _markdownWarmer = MarkdownPageWarmer();
  final _rows = TranscriptRows();
  List<HermesConversationMessage> _renderVisible = const [];
  Map<int, Set<int>> _renderGapAnchors = const {};
  int? _renderUnreadAnchor;
  int? _renderLastAssistantId;
  String? _renderStatusNotice;
  String? _renderHistoryNotice;

  /// Whether the list still owes this visit its opening position.
  ///
  /// Spent on the first build that has anything to show, whether or not
  /// anything was unread, so a later arrival can never yank the reader back
  /// to a divider they have already scrolled past.
  bool _pendingInitialAnchor = true;
  final Map<int, Set<_HermesRowGeometryState>> _rowGeometry = {};
  int _unreadPages = 0;
  final GlobalKey _viewportKey = GlobalKey();
  late MessageArrivalTracker _arrivals;

  /// Per visit and painted row: whether it may open the unread run.
  Map<int, bool> _unreadVerdicts = const {};

  @override
  void initState() {
    super.initState();
    _arrivals = MessageArrivalTracker(
      _visibleRichMessages(widget).map((entry) => entry.message.id),
    );
    widget.controller._positions.itemPositions.addListener(
      _handlePositionsChanged,
    );
  }

  @override
  void dispose() {
    widget.controller._positions.itemPositions.removeListener(
      _handlePositionsChanged,
    );
    widget.controller.detach();
    _markdownWarmer.dispose();
    _rows.dispose();
    super.dispose();
  }

  // The list is `reverse: true`, so "older" is the high-index end.
  // Pagination reads item positions instead of adding another sentinel.
  // The flag
  // makes this an EDGE trigger: one approach to the old end fires one grow,
  // and it only re-arms once the view leaves the trigger zone again.
  void _handlePositionsChanged() {
    final onLoadOlder = widget.onLoadOlder;
    if (_pendingInitialAnchor ||
        (widget.controller._start.isAnchored && widget.controller._unread) ||
        _loadOlderScheduled ||
        !widget.hasMoreOlder ||
        onLoadOlder == null) {
      return;
    }
    final positions = widget.controller._positions.itemPositions.value;
    if (positions.isEmpty) return;
    final count = _visibleRichMessages(widget).length;
    final oldest = positions.map((position) => position.index).reduce(math.max);
    if (count == 0) return;
    if (oldest < count - 1 - _loadOlderLeadItems) {
      // Out of the zone: re-arm for the next approach. Re-arming here, and
      // not on every new list, is what stops a grow whose extra rows are all
      // filtered out of `visible` from firing again on the next emission —
      // zone and trigger are then measured on the same projection.
      _loadOlderRequested = false;
      return;
    }
    if (_loadOlderRequested) return;
    _loadOlderRequested = true;
    _loadOlderScheduled = true;
    // Item positions are published during layout, and a grow rebuilds the
    // owner, so the callback must not run inside that layout pass.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      try {
        if (mounted) onLoadOlder();
      } finally {
        _loadOlderScheduled = false;
      }
    });
  }

  List<Message> _visibleMessages(List<Message> messages) => messages
      .where(
        (message) =>
            !message.isDeleted &&
            (message.role == MessageRole.user ||
                message.role == MessageRole.assistant),
      )
      .toList(growable: false);

  // One-entry memo for the transcript filter, keyed on the identity of BOTH
  // source lists. Each update used to filter and copy the whole transcript
  // three times: `didUpdateWidget` calls this for `oldWidget` and for
  // `widget` just to compare lengths, and `build` calls it again.
  //
  // Two keys, not one, and not a length: the cache is filled by the previous
  // `build` (which ran with `oldWidget`'s lists), so the `oldWidget` call is a
  // hit, the `widget` call is the single miss, and `build` then reuses that
  // miss. Collapsing the check to one key would serve a stale list whenever
  // the other source changes, and keying on `length` would never invalidate
  // when a list is replaced by a different list of the same length (an edit,
  // a deletion plus an insert, or a scope swap).
  List<HermesConversationMessage>? _visibleSourceRich;
  List<Message>? _visibleSourceMessages;
  List<HermesConversationMessage>? _visibleCache;
  final _fallbackProjections = HermesMessageProjectionCache();

  HermesMessageProjection _envelope(Message message) {
    final cache = widget.projectionCache ?? _fallbackProjections;
    final before = cache.computations;
    final result = cache.get(message.id, message.content);
    HermesMessageHistory.envelopeComputations += cache.computations - before;
    return result;
  }

  final _presses = <int, Map<int, HermesButtonPress>>{};
  final _pressIds = <int>{};
  final _fallbackPresentations = HermesBodyPresentationCache();

  List<HermesConversationMessage> _visibleRichMessages(
    HermesMessageHistory widget,
  ) {
    final cached = _visibleCache;
    if (cached != null &&
        identical(_visibleSourceRich, widget.richMessages) &&
        identical(_visibleSourceMessages, widget.messages)) {
      return cached;
    }
    return UiWorkContext.measure(
      UiWorkKind.transcriptRowMapping,
      () {
        final rich = widget.richMessages;
        final computed = rich != null
            ? rich
                  .where(
                    (entry) =>
                        !entry.message.isDeleted &&
                        (entry.message.role == MessageRole.user ||
                            entry.message.role == MessageRole.assistant),
                  )
                  .toList(growable: false)
            : _visibleMessages(widget.messages)
                  .map(
                    (message) => HermesConversationMessage(
                      message: message,
                      textFormat: HermesTextFormat.plain,
                      reply: null,
                      reactions: const [],
                      relayBinding: null,
                    ),
                  )
                  .toList(growable: false);
        // A snapshot may reuse every source but one. Keep envelope work lazy;
        // silent replies only need their own joined target, not the whole page.
        _presses.clear();
        _pressIds.clear();
        final hidden = <int>{
          for (final entry in computed)
            if (entry.message.role == MessageRole.assistant &&
                entry.prompt == null &&
                isStockHermesHomeNotice(entry.message.content))
              entry.message.id,
        };
        if (hidden.isNotEmpty) {
          AppLogger.instance.event(
            LogEvents.uiHermesHomeNoticeSuppressed,
            fields: {'suppressedCount': LogValue.count(hidden.length)},
          );
        }
        for (final entry in computed) {
          if (entry.message.role != MessageRole.user) continue;
          final target = entry.reply?.targetMessage;
          final targetId = target?.id;
          final buttons = target?.role == MessageRole.assistant
              ? _envelope(target!).buttons
              : null;
          if (buttons == null) continue;
          for (final row in buttons.rows) {
            for (final button in row) {
              if (button.send != entry.message.content) continue;
              _pressIds.add(entry.message.id);
              (_presses[targetId!] ??= {})[button.row] = HermesButtonPress(
                column: button.column,
                messageId: entry.message.id,
              );
              if (button.silent) hidden.add(entry.message.id);
            }
          }
        }
        final visible = computed
            .where((entry) => !hidden.contains(entry.message.id))
            .toList(growable: false);
        _visibleSourceRich = widget.richMessages;
        _visibleSourceMessages = widget.messages;
        _visibleCache = visible;
        _markdownWarmer.replace(
          hermesMarkdownWarmSources(
            visible.reversed
                .where((entry) => entry.textFormat == HermesTextFormat.markdown)
                .map(
                  (entry) => (
                    entry.message.id,
                    entry.message.role == MessageRole.assistant &&
                            entry.prompt == null
                        ? _envelope(entry.message).body
                        : entry.message.content,
                  ),
                ),
          ),
        );
        return visible;
      },
      rowCount: widget.richMessages?.length ?? widget.messages.length,
    );
  }

  /// How far back a `✅ <label>` acknowledgement may look for its prompt.
  ///
  /// Stock sends the acknowledgement immediately after the answered prompt, so
  /// a short bounded scan is enough and keeps this O(1) per row. Out of range
  /// the list is empty, which makes the message render as a normal answer —
  /// the deliberate false-negative side of the trade.
  static const int _promptLookbackItems = 8;

  /// Whether the progress bubble at [index] may open with a headerless
  /// terminal fence.
  ///
  /// Stock drops the `💻 terminal` header after a terminal step and keeps
  /// that state for the whole turn, across a bubble roll-over and across a
  /// content bubble in between. So a bubble that OPENS with a bare fence is
  /// a terminal call exactly when this turn's previous progress bubble ended
  /// in one. Only such bubbles pay for the scan, which stops at the owner's
  /// message (a new turn) and uses the prompt scan's bound.
  bool _continuesTerminal(
    List<HermesConversationMessage> entries,
    int index,
    String Function(int) bodies,
  ) {
    if (!bodies(index).trimLeft().startsWith('```')) {
      return false;
    }
    final oldest = math.max(0, index - _promptLookbackItems);
    for (var scan = index - 1; scan >= oldest; scan--) {
      final older = entries[scan].message;
      if (older.role != MessageRole.assistant) return false;
      final ending = (widget.presentationCache ?? _fallbackPresentations)
          .terminalEnding(older.id, bodies(scan));
      if (ending != null) return ending;
    }
    return false;
  }

  List<String> _nearbyPromptOptionLabels(
    List<HermesConversationMessage> entries,
    int index,
    String Function(int) bodies,
  ) {
    final content = bodies(index);
    if (!content.trimLeft().startsWith('✅ ')) return const [];
    final oldest = math.max(0, index - _promptLookbackItems);
    for (var scan = index - 1; scan >= oldest; scan--) {
      final prompt = entries[scan].prompt;
      if (prompt == null) continue;
      return prompt.options
          .map((option) => option.label)
          .toList(growable: false);
    }
    return const [];
  }

  int? _newestId(List<HermesConversationMessage> entries) =>
      entries.isEmpty ? null : entries.last.message.id;

  /// Index in [entries] of the first message that opens the unread run.
  ///
  /// `Message.createdAt` is the relay event time: the same clock that updates
  /// the conversation and clamps its read marker. The unread dot's rule decides
  /// eligibility (null: the older rule); a row keeps the verdict it had when
  /// first seen this visit. Each pass keeps only assistant rows newer than the
  /// snapshot in the painted window, so the cache never outgrows that window.
  int? _unreadAnchorIndex(List<HermesConversationMessage> entries) {
    final since = widget.unreadSince;
    if (since == null) return null;
    final previous = _unreadVerdicts;
    _unreadVerdicts = {
      for (final entry in entries)
        if (entry.message.role == MessageRole.assistant &&
            entry.message.createdAt.isAfter(since))
          entry.message.id:
              previous[entry.message.id] ??
              entry.message.hermesUnreadEligible != false,
    };
    final index = entries.indexWhere(
      (entry) => _unreadVerdicts[entry.message.id] ?? false,
    );
    if (index < 0) return null;
    // The oldest loaded entry cannot be proven to be the FIRST unread one
    // while older messages are still outside the window — the real start of
    // the run may be one grow away. Claiming it here would plant the divider
    // at a spot that moves when the reader pages up, so the transcript keeps
    // its bottom positioning and waits for the grow to settle the question.
    if (index == 0 && widget.hasMoreOlder && _unreadPages < 10) return null;
    return index;
  }

  /// Opens saved unread content once its first message is known.
  bool _wantsUnreadOpening(List<HermesConversationMessage> entries) {
    // A recovery notice may mean the saved read boundary points into missing
    // history. Keep the newest saved message as the opening anchor in that case.
    if (!_pendingInitialAnchor || widget.statusNotice != null) return false;
    final anchor = _unreadAnchorIndex(entries);
    return anchor != null;
  }

  @override
  void didUpdateWidget(covariant HermesMessageHistory oldWidget) {
    final wasAtBottom = oldWidget.controller.isAtBottom;
    final previous = _visibleRichMessages(oldWidget);
    final next = _visibleRichMessages(widget);
    super.didUpdateWidget(oldWidget);
    if (oldWidget.unreadSince != widget.unreadSince) _unreadVerdicts = {};
    if (!identical(oldWidget.controller, widget.controller)) {
      _unreadVerdicts = {};
      _arrivals = MessageArrivalTracker(next.map((entry) => entry.message.id));
    } else {
      _arrivals.update(
        next.map((entry) => entry.message.id),
        allowAnimation:
            oldWidget.historyReady &&
            widget.historyReady &&
            !oldWidget.catchingUp &&
            !widget.catchingUp,
      );
    }
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller._positions.itemPositions.removeListener(
        _handlePositionsChanged,
      );
      oldWidget.controller.detach();
      widget.controller._positions.itemPositions.addListener(
        _handlePositionsChanged,
      );
    }
    // The newest id, not the count, is what says "a new message arrived":
    // once a bounded window is saturated a new message drops the oldest and
    // appends the newest, so the length does not change at all. `>=` keeps
    // the two non-arrival cases out: a window grow adds OLDER entries and
    // leaves the newest id alone, and deleting the newest message shrinks
    // the list, which must never scroll the user anywhere.
    // ...except on the arrival that first fills an unread transcript. That
    // one is not the reader following a live conversation, it is the screen
    // opening, and `build` is about to anchor it on the divider instead.
    if (next.length >= previous.length &&
        wasAtBottom &&
        !widget.controller._start.isAnchored &&
        !_pendingInitialAnchor &&
        (widget.searchNavigationTarget?.messageId == null ||
            widget.searchNavigationTarget?.sameNavigationAs(_handledTarget) ==
                true) &&
        !_wantsUnreadOpening(next) &&
        _newestId(next) != _newestId(previous) &&
        !_pressIds.contains(_newestId(next))) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) widget.controller.scrollToBottom();
      });
    }
  }

  void _releaseOpeningNavigation() {
    _pendingInitialAnchor = false;
    _handledTarget = widget.searchNavigationTarget;
    widget.controller.cancelAnchor();
  }

  @override
  Widget build(BuildContext context) => UiWorkContext.measure(
    UiWorkKind.transcriptConstruction,
    () => _buildTranscript(context),
    rowCount: widget.richMessages?.length ?? widget.messages.length,
  );

  Widget _buildTranscript(BuildContext context) {
    final visible = _visibleRichMessages(widget);
    widget.controller._reduceMotion = AppMotion.reduce(context);
    widget.controller._releaseOpeningNavigation = _releaseOpeningNavigation;
    widget.controller._messageIds = [
      for (final entry in visible) entry.message.id,
    ];
    final gapAnchors = hermesMissedMessageAnchors(
      (widget.richMessages?.map((entry) => entry.message) ?? widget.messages)
          .map((message) => message.id),
      widget.controller._messageIds,
    );
    HermesMessageProjection? envelope(int index) {
      final entry = visible[index];
      return entry.message.role == MessageRole.assistant && entry.prompt == null
          ? _envelope(entry.message)
          : null;
    }

    String bodies(int index) =>
        envelope(index)?.body ?? visible[index].message.content;
    final statusNotice = widget.statusNotice;
    // Recovery blocks current work. A history gap describes earlier activity,
    // and has no saved cursor, so place it at the oldest loaded boundary.
    final historyNotice =
        statusNotice != null &&
            statusNotice == AppLocalizations.of(context)!.hermesHistoryGapNotice
        ? statusNotice
        : null;
    // Until the first transcript page lands, an empty history means "not
    // loaded yet", not "nothing here": a notice would flash over a blank chat.
    if (!widget.historyReady || (visible.isEmpty && statusNotice == null)) {
      widget.controller.cancelAnchor();
      widget.controller._resetLatest();
      return const SizedBox.expand();
    }

    final unreadAnchor = _unreadAnchorIndex(visible);
    final target = widget.searchNavigationTarget;
    final targetIndex = target?.messageId == null
        ? -1
        : visible.indexWhere((entry) => entry.message.id == target!.messageId);
    if (_pendingInitialAnchor && widget.historyReady && visible.isNotEmpty) {
      final since = widget.unreadSince;
      final needsOlder =
          target == null &&
          widget.statusNotice == null &&
          _unreadPages < 10 &&
          since != null &&
          widget.hasMoreOlder &&
          visible.first.message.createdAt.isAfter(since);
      if (needsOlder) {
        // Ten window grows bound opening work. If the boundary is still older,
        // the divider marks the oldest loaded unread reply; manual paging works.
        _unreadPages++;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) widget.onLoadOlder?.call();
        });
      } else {
        final opensOnDivider = target == null && _wantsUnreadOpening(visible);
        _pendingInitialAnchor = false;
        if (opensOnDivider) {
          widget.controller._anchoredMessageId =
              visible[unreadAnchor!].message.id;
          widget.controller.showUnreadAnchor(
            messageIndex: unreadAnchor,
            messageCount: visible.length,
          );
        }
      }
    }

    if (targetIndex >= 0 && target?.sameNavigationAs(_handledTarget) != true) {
      _handledTarget = target;
      widget.controller._anchoredMessageId = target!.messageId;
      widget.controller._geometryMessageId = target.messageId;
      widget.controller.scrollToMessage(
        messageIndex: targetIndex,
        messageCount: visible.length,
        duration: AppMotion.instant,
        revealDelivery: widget.controller._pendingReviewId == target.messageId,
      );
    }
    final anchoredIndex = visible.indexWhere(
      (entry) => entry.message.id == widget.controller._anchoredMessageId,
    );
    widget.controller._geometryMessageId ??=
        widget.controller._anchoredMessageId;
    if (anchoredIndex >= 0 && widget.controller._start.isAnchored) {
      widget.controller._start.updateIndex(visible.length - 1 - anchoredIndex);
    } else if (widget.controller._anchoredMessageId != null) {
      widget.controller.cancelAnchor();
    }
    final ids = visible.map((entry) => entry.message.id).toSet();
    _rowGeometry.removeWhere((id, _) => !ids.contains(id));
    _updateNavigationGeometry(target);

    _rows.retain(visible.map((entry) => entry.message.id));
    final lastAssistantId = visible
        .where((entry) => entry.message.role == MessageRole.assistant)
        .lastOrNull
        ?.message
        .id;
    _renderVisible = visible;
    _renderGapAnchors = gapAnchors;
    _renderUnreadAnchor = unreadAnchor;
    _renderLastAssistantId = lastAssistantId;
    _renderStatusNotice = statusNotice;
    _renderHistoryNotice = historyNotice;
    return LayoutBuilder(
      builder: (context, constraints) {
        widget.controller._start.viewportExtent = constraints.maxHeight;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) widget.controller._updateDistance();
        });
        return Stack(
          fit: StackFit.passthrough,
          children: [
            NotificationListener<ScrollMetricsNotification>(
              onNotification: (notification) => widget.controller
                  ._recordMetrics(notification.metrics, notification.depth),
              child: NotificationListener<ScrollNotification>(
                onNotification: (notification) => widget.controller
                    ._recordMetrics(notification.metrics, notification.depth),
                child: NotificationListener<ScrollStartNotification>(
                  onNotification: (notification) {
                    if (notification.metrics.axis == Axis.vertical &&
                        !widget.controller._start.isScrolling) {
                      _releaseOpeningNavigation();
                    }
                    return false;
                  },
                  child: Listener(
                    key: _viewportKey,
                    onPointerDown: (_) => _releaseOpeningNavigation(),
                    onPointerSignal: (_) => _releaseOpeningNavigation(),
                    child: _historySelection(
                      ScrollablePositionedList.builder(
                        minCacheExtent: chatHistoryCacheExtent(
                          constraints.maxHeight,
                        ),
                        key: const ValueKey('hermes-message-history'),
                        itemScrollController: widget.controller._items,
                        itemPositionsListener: widget.controller._positions,
                        reverse: true,
                        // Just breathing room. The composer, the status row and the pending
                        // media strip are SIBLINGS below this list, not a `Positioned` layer
                        // over it, and the composer applies its own bottom `SafeArea`. The
                        // old `100`/`140 + viewPadding.bottom` was copied from the ordinary
                        // chat, where the composer does float over the list; here it was pure
                        // dead space with the system inset counted a second time.
                        padding: const EdgeInsets.only(
                          top: AppSpacing.m,
                          left: AppLayout.chatTranscriptGutter,
                          right: AppLayout.chatTranscriptGutter,
                          bottom: AppSpacing.s,
                        ),
                        itemCount: visible.isEmpty ? 1 : visible.length,
                        itemBuilder: (context, index) {
                          if (visible.isEmpty) {
                            return ChatReadingColumn.transcript(
                              child: HermesRecoveryNotice(
                                message: statusNotice!,
                              ),
                            );
                          }
                          final position = visible.length - 1 - index;
                          final message = visible[position];
                          final older = index + 1 < visible.length
                              ? visible[visible.length - 2 - index]
                              : null;
                          final startsUnread = position == unreadAnchor;
                          final startsDay =
                              older == null ||
                              !DateUtils.isSameDay(
                                older.message.createdAt,
                                message.message.createdAt,
                              );
                          final delivery =
                              widget.deliveryByMessageId[message.message.id];
                          final presses = _presses[message.message.id];
                          final promptLabels = _nearbyPromptOptionLabels(
                            visible,
                            position,
                            bodies,
                          );
                          final continuesTerminal = _continuesTerminal(
                            visible,
                            position,
                            bodies,
                          );
                          final rowId = message.message.id;
                          return _rows.item(rowId, [
                            hermesMessageRevision(message),
                            (
                              older?.message.id,
                              older?.message.role,
                              older?.message.createdAt,
                            ),
                            promptLabels,
                            continuesTerminal,
                            startsUnread,
                            startsDay,
                            index == 0,
                            index == visible.length - 1,
                            if (index == 0) statusNotice,
                            if (index == visible.length - 1) ...[
                              historyNotice,
                              widget.hasMoreOlder,
                            ],
                            widget.controller,
                            widget.promptOwner,
                            widget.conversationAddress,
                            widget.canReply,
                            widget.canReplyListenable,
                            widget.mediaEnabled,
                            widget.mediaExportScope,
                            widget.searchNavigationTarget,
                            widget.highlightQuery,
                            message.message.id == lastAssistantId,
                            (
                              delivery?.status,
                              delivery?.canRetry,
                              delivery?.canCancel,
                              delivery?.reasonCode,
                              delivery?.recoveryRequestId,
                              delivery?.recoveryState,
                            ),
                            widget.onReply,
                            widget.onSendButton,
                            widget.onAnswerPrompt,
                            widget.onRetry,
                            widget.onCancel,
                            widget.onSendAgain,
                            widget.onDiscard,
                            widget.onOpenReplyTarget,
                            widget.onPromptOtherSubmitted,
                            widget.onPromptSendSelectionText,
                            if (presses != null)
                              {
                                for (final entry in presses.entries)
                                  entry.key: (
                                    entry.value.column,
                                    entry.value.messageId,
                                    widget
                                        .deliveryByMessageId[entry
                                            .value
                                            .messageId]
                                        ?.status,
                                  ),
                              },
                            gapAnchors[message.message.id],
                            if (older == null && !widget.hasMoreOlder)
                              gapAnchors[0],
                          ], _renderHistoryRow);
                        },
                      ),
                    ),
                  ),
                ),
              ),
            ),
            JumpToLatestOverlay(scroll: widget.controller, bottomInset: 0),
          ],
        );
      },
    );
  }

  void _updateNavigationGeometry(SearchNavigationTarget? target) {
    Rect? rectOf(GlobalKey? key) {
      final box = key?.currentContext?.findRenderObject();
      return box is RenderBox && box.hasSize
          ? box.localToGlobal(Offset.zero) & box.size
          : null;
    }

    widget.controller._start.messageTop = () {
      final id = widget.controller._geometryMessageId;
      final geometry = _rowGeometry[id]?.firstOrNull;
      final bubble = rectOf(geometry?.message);
      if (widget.controller._unread) return rectOf(geometry?.unread)?.top;
      final delivery = rectOf(geometry?.delivery);
      if (widget.controller._review && bubble != null && delivery != null) {
        if (id == widget.controller._pendingReviewId &&
            (geometry?.delivery.currentState?.focusReviewStatus() ?? false)) {
          widget.controller._pendingReviewId = null;
        }
        // Review's purpose is to expose the actions, even when the bubble is
        // taller than the viewport at accessibility text sizes.
        return math.max(
          bubble.top,
          delivery.bottom -
              widget.controller._start.viewportExtent +
              AppSpacing.m +
              AppSpacing.s +
              AppSpacing.l +
              AppLayout.hitTarget,
        );
      }
      return (target?.messageId == id
              ? SearchHighlightKey.rectForMessage(id)?.top
              : null) ??
          bubble?.top;
    };
    widget.controller._start.viewportTop = () => rectOf(_viewportKey)?.top;
    widget.controller._start.topInset = AppSpacing.m;
    widget.controller._start.newestInset = AppSpacing.s;
  }

  String _renderBody(int index) {
    final entry = _renderVisible[index];
    return entry.message.role == MessageRole.assistant && entry.prompt == null
        ? _envelope(entry.message).body
        : entry.message.content;
  }

  Widget _renderHistoryRow(BuildContext context, int id) => _HermesRowGeometry(
    owners: _rowGeometry.putIfAbsent(id, () => {}),
    builder: (context, geometry) => UiWorkContext.measure(
      UiWorkKind.transcriptRowConstruction,
      () => _buildHistoryRow(context, id, geometry),
      rowCount: 1,
    ),
  );

  Widget _buildHistoryRow(
    BuildContext context,
    int id,
    _HermesRowGeometryState geometry,
  ) {
    final visible = _renderVisible;
    final position = visible.indexWhere((entry) => entry.message.id == id);
    final index = visible.length - 1 - position;
    final message = visible[position];
    final older = position == 0 ? null : visible[position - 1];
    final startsUnread = position == _renderUnreadAnchor;
    final startsDay =
        older == null ||
        !DateUtils.isSameDay(
          older.message.createdAt,
          message.message.createdAt,
        );
    final projection =
        message.message.role == MessageRole.assistant && message.prompt == null
        ? _envelope(message.message)
        : null;
    final body = _renderBody(position);
    final promptLabels = _nearbyPromptOptionLabels(
      visible,
      position,
      _renderBody,
    );
    final continuesTerminal = _continuesTerminal(
      visible,
      position,
      _renderBody,
    );
    final lastAssistantId = _renderLastAssistantId;
    final target = widget.searchNavigationTarget;
    final gapAnchors = _renderGapAnchors;
    final statusNotice = _renderStatusNotice;
    final historyNotice = _renderHistoryNotice;
    final bubble = _HermesMessageBubble(
      key: ValueKey('hermes-message-${message.message.id}'),
      deliveryKey: geometry.delivery,
      cronDelivery: projection?.cron,
      buttons: projection?.buttons,
      presses: _presses[message.message.id] ?? const {},
      deliveries: widget.deliveryByMessageId,
      onSendButton: widget.onSendButton,
      uiBlockEnabled: widget.canReply && message.message.id == lastAssistantId,
      presentation: (widget.presentationCache ?? _fallbackPresentations).get(
        message,
        body: body,
        labels: promptLabels,
        continuesTerminal: continuesTerminal,
      ),
      mediaEnabled: widget.mediaEnabled,
      mediaExportScope: widget.mediaExportScope,
      message: message,
      delivery: widget.deliveryByMessageId[message.message.id],
      onRetry: widget.onRetry,
      onCancel: widget.onCancel,
      onSendAgain: widget.onSendAgain,
      onDiscard: widget.onDiscard,
      highlightQuery: widget.highlightQuery,
      searchTarget: target?.messageId == message.message.id ? target : null,
      canReply: widget.canReply && message.relayBinding != null,
      canReplyListenable: widget.canReplyListenable,
      onReply: widget.onReply,
      onOpenReplyTarget: widget.onOpenReplyTarget,
      onAnswerPrompt: widget.onAnswerPrompt,
      onPromptOtherSubmitted: widget.onPromptOtherSubmitted,
      onPromptSendSelectionText: widget.onPromptSendSelectionText,
      showHeader: hermesShowsSenderHeader(
        message: message.message,
        older: older?.message,
        startsDay: startsDay,
        cronDelivery: projection?.cron,
        startsUnreadRun: startsUnread,
      ),
      promptOwner: widget.promptOwner ?? _fallbackPromptOwner,
      conversationAddress: widget.conversationAddress,
    );
    final decoratedBubble = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (older == null && !widget.hasMoreOlder)
          HermesMissedMessagesAtBoundary.start(
            message: message.message,
            anchors: gapAnchors,
          ),
        if (startsDay) HermesMessageDay(date: message.message.createdAt),
        // Day first: the divider marks a place inside that day.
        if (startsUnread) HermesUnreadDivider(key: geometry.unread),
        MessageArrivalAnimation(
          isArrival: _arrivals.shouldAnimate(message.message.id),
          onComplete: () => _arrivals.complete(message.message.id),
          child: KeyedSubtree(key: geometry.message, child: bubble),
        ),
        HermesMissedMessagesAtBoundary.after(
          message: message.message,
          anchors: gapAnchors,
        ),
      ],
    );
    final row = index != 0
        ? decoratedBubble
        : Column(
            key: const ValueKey('hermes-newest-message-and-notice'),
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              decoratedBubble,
              if (statusNotice != null && historyNotice == null)
                HermesRecoveryNotice(message: statusNotice),
            ],
          );
    return ChatReadingColumn.transcript(
      frameKey: ValueKey('hermes-message-frame-${message.message.id}'),
      child: index == visible.length - 1
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (historyNotice != null)
                  HermesRecoveryNotice(message: historyNotice),
                row,
              ],
            )
          : row,
    );
  }
}

// A long positioned-list animation mounts two copies of overlapping rows.
// Geometry belongs to each mounted copy, never to the shared message identity.
class _HermesRowGeometry extends StatefulWidget {
  const _HermesRowGeometry({required this.owners, required this.builder});

  final Set<_HermesRowGeometryState> owners;
  final Widget Function(BuildContext, _HermesRowGeometryState) builder;

  @override
  State<_HermesRowGeometry> createState() => _HermesRowGeometryState();
}

class _HermesRowGeometryState extends State<_HermesRowGeometry> {
  final message = GlobalKey();
  final unread = GlobalKey();
  final delivery = GlobalKey<HermesDeliveryStatusState>();

  @override
  void initState() {
    super.initState();
    widget.owners.add(this);
  }

  @override
  void didUpdateWidget(covariant _HermesRowGeometry oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.owners, oldWidget.owners)) {
      oldWidget.owners.remove(this);
      widget.owners.add(this);
    }
  }

  @override
  void dispose() {
    widget.owners.remove(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, this);
}

// Touch selection must not track rows that a lazy scrollable can dispose.
Widget _historySelection(Widget child) =>
    PlatformUI.isDesktop ? SelectionArea(child: child) : child;

/// How far apart two Hermes messages may be and still read as one block.
const Duration hermesSenderGroupingWindow = Duration(minutes: 5);

/// Whether [message] draws the avatar + "Hermes" header above its body.
///
/// A header per message turns a five-part answer into five announcements of
/// the same speaker. It is drawn only where it carries information: the first
/// Hermes message of a run, of a day, or of a pause long enough that the
/// reader has lost the thread. [older] is the neighbour BELOW in the
/// transcript (earlier in time), or null at the oldest loaded edge — where the
/// header is always drawn, because a window grow may still reveal an older
/// neighbour and a header that appears is less jarring than one that vanishes.
///
/// [startsUnreadRun] is the same kind of input as [startsDay]: a rule has just
/// been drawn above this message, and a body that floats under a rule with no
/// speaker reads as a fragment of the message above it.
bool hermesShowsSenderHeader({
  required Message message,
  required Message? older,
  required bool startsDay,
  bool startsUnreadRun = false,
  HermesCronDelivery? cronDelivery,
}) {
  if (message.role != MessageRole.assistant) return false;
  if (cronDelivery?.jobId != null) return true;
  if (older == null || older.role != MessageRole.assistant) return true;
  if (startsDay || startsUnreadRun) return true;
  return message.createdAt.difference(older.createdAt).abs() >
      hermesSenderGroupingWindow;
}
