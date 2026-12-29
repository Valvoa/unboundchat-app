// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';

import '../../../../core/config/motion.dart';
import '../../../../core/config/platform_ui.dart';
import '../../../../core/database/database.dart' show Message;
import '../../../../core/database/tables.dart' show MessageRole;
import 'message_start_scroll.dart';
import 'latest_navigation.dart';

/// Owns scroll behaviour for the chat message list.
///
/// The chat list is reversed: index 0 is the visual bottom. This
/// controller deliberately uses index-based scrolling so variable-height
/// messages can be targeted without pixel math, while every async path
/// checks attachment/disposal before touching the backing list.
class ChatScrollController implements JumpToLatestSource {
  ChatScrollController({
    required this.scrollTargetMessageId,
    required VoidCallback onScrolledToTarget,
    bool Function()? reduceMotion,
  }) : _onScrolledToTarget = onScrolledToTarget,
       _reduceMotion = reduceMotion ?? _neverReduceMotion {
    _start = MessageStartScroll(
      items: itemScrollController,
      positions: itemPositionsListener,
    );
    itemPositionsListener.itemPositions.addListener(_positionsChanged);
  }

  static bool _neverReduceMotion() => false;

  /// Index-based controller bound to the reversed chat list.
  final ItemScrollController itemScrollController = ItemScrollController();

  /// Visible item reporting used to skip redundant "scroll to bottom"
  /// requests when the newest content is already visible.
  final ItemPositionsListener itemPositionsListener =
      ItemPositionsListener.create();
  final ScrollOffsetController scrollOffsetController =
      ScrollOffsetController();
  late final MessageStartScroll _start;
  int? _anchoredMessageId;
  int? _geometryMessageId;
  double _viewportExtent = 0;
  bool _pointerDown = false;
  int _latestRevision = 0;
  bool _latestInFlight = false;
  double? _extentTowardLatest;
  double _bottomInset = 0;
  double get bottomInset => _bottomInset;
  set bottomInset(double value) {
    _bottomInset = value;
    _start.newestInset = value;
  }

  int? unreadMessageId;

  /// User input takes precedence over opening pagination still in flight.
  bool userHasChosenPosition = false;

  void setViewportExtent(double extent) {
    if (_viewportExtent == extent) return;
    _viewportExtent = extent;
    _start.viewportExtent = extent;
    SchedulerBinding.instance.addPostFrameCallback((_) => _updateDistance());
  }

  void pointerDown() {
    _pointerDown = true;
    cancelMessageAnchor();
  }

  void pointerUp() => _pointerDown = false;

  /// Includes keyboard, semantics and focus-driven scrolling of the list.
  bool onScrollNotification(ScrollNotification notification) {
    if (notification.metrics.axis != Axis.vertical) return false;
    if (notification is ScrollStartNotification &&
        !_start.isScrolling &&
        !_latestInFlight) {
      cancelMessageAnchor();
    }
    // Pixels of a scrollable nested inside a bubble are another coordinate
    // system; only the transcript's own viewport measures distance.
    if (notification.depth != 0) return false;
    if (notification is ScrollStartNotification) _updateDistance();
    _recordExtent(notification.metrics);
    SchedulerBinding.instance.addPostFrameCallback((_) => _updateDistance());
    return false;
  }

  /// Offset and content changes that emit no scroll notification.
  bool onScrollMetricsNotification(ScrollMetricsNotification notification) {
    if (notification.metrics.axis != Axis.vertical || notification.depth != 0) {
      return false;
    }
    _recordExtent(notification.metrics);
    _updateDistance();
    return false;
  }

  // In the reversed transcript the content "before" the viewport is the newer
  // content, so this is the pixel distance to the newest edge. It comes from
  // one metrics snapshot: index jumps re-base pixels and range maintenance
  // moves them silently, which would break a remembered pixel origin.
  void _recordExtent(ScrollMetrics metrics) {
    if (metrics.hasContentDimensions && metrics.hasPixels) {
      _extentTowardLatest = metrics.extentBefore;
    }
  }

  void _positionsChanged() => _updateDistance();

  void _updateDistance() {
    if (_disposed || _viewportExtent <= 0) return;
    if (_start.isScrolling) {
      // Wait for the navigation jump's own layout before measuring.
      SchedulerBinding.instance.addPostFrameCallback((_) => _updateDistance());
      return;
    }
    final positions = itemPositionsListener.itemPositions.value;
    if (positions.isEmpty) return;
    reportDistance(
      latestDistance(
        positions: positions,
        targetIndex: _start.targetIndex,
        extentBefore: _extentTowardLatest,
        newestInset: bottomInset,
        viewportExtent: _viewportExtent,
      ),
    );
  }

  /// How far from the newest edge the transcript still follows new content.
  static const double followDistance = 260;

  /// Whether the reader scrolled away from the newest edge on their own.
  /// Their place is kept: content arriving at that edge must not scroll the
  /// transcript. A held navigation target, such as a notification that
  /// opened this run, is not the reader scrolling away.
  bool get readerScrolledAway =>
      !_disposed &&
      !_start.isAnchored &&
      !hasPendingTarget &&
      distanceFromLatest.value > followDistance;

  /// Keeps a growing newest response visible while the reader is near it.
  void followStreamingGrowth() {
    final distance = distanceFromLatest.value;
    if (_disposed ||
        _start.isAnchored ||
        hasPendingTarget ||
        _pointerDown ||
        !itemScrollController.isAttached ||
        distance <= 0 ||
        distance > followDistance) {
      return;
    }
    scrollOffsetController.animateScroll(
      offset: -distance,
      duration: _reduceMotion()
          ? const Duration(milliseconds: 1)
          : AppMotion.fast,
      curve: AppMotion.easeOut,
    );
  }

  /// Always returns the viewport to the newest edge, even for a tall item.
  @override
  void scrollToLatest() {
    cancelMessageAnchor();
    if (_disposed || !itemScrollController.isAttached) return;
    if (_reduceMotion()) {
      itemScrollController.jumpTo(index: 0, alignment: 0);
    } else {
      final revision = _latestRevision;
      _latestInFlight = true;
      itemScrollController
          .scrollTo(
            index: 0,
            alignment: 0,
            duration: AppMotion.med,
            curve: AppMotion.easeOut,
          )
          .then((_) {
            if (_disposed || revision != _latestRevision) return;
            _latestInFlight = false;
            // Animated index scrolling ignores newest padding. Rebase after
            // the transition so the tail clears the floating composer too.
            if (!itemScrollController.isAttached) return;
            final newest = itemPositionsListener.itemPositions.value.where(
              (position) => position.index == 0,
            );
            if (newest.isEmpty || _viewportExtent <= 0) {
              itemScrollController.jumpTo(index: 0, alignment: 0);
              return;
            }
            // A short eased correction instead of a one-frame snap.
            final remaining =
                bottomInset - newest.first.itemLeadingEdge * _viewportExtent;
            if (remaining.abs() < 0.5) return;
            scrollOffsetController.animateScroll(
              offset: -remaining,
              duration: AppMotion.fast,
              curve: AppMotion.easeOut,
            );
          });
    }
  }

  /// Reveals a decision above the floating composer. If it cannot fit, its
  /// bottom (the action buttons) takes priority; the reader can scroll up.
  /// Explicit navigation also releases any held message anchor.
  Future<void> revealDecision(BuildContext target) {
    if (_disposed) return Future.value();
    cancelMessageAnchor();
    return revealChatDecision(
      target,
      bottomInset: bottomInset,
      reduceMotion: _reduceMotion(),
    );
  }

  /// Pixel distance from the newest edge of the reversed transcript.
  final ValueNotifier<double> distanceFromLatest = ValueNotifier(0);

  /// Visibility changes only when the reader crosses the Latest boundary.
  @override
  final ValueNotifier<bool> showLatest = ValueNotifier(false);

  /// Allows scroll clients to report an observed distance.
  void reportDistance(double pixels) {
    if (_disposed) return;
    distanceFromLatest.value = pixels.clamp(0, double.infinity);
    showLatest.value = showsLatest(distanceFromLatest.value);
  }

  /// Message ID supplied at construction, typically from search navigation.
  int? scrollTargetMessageId;

  final VoidCallback _onScrolledToTarget;
  final bool Function() _reduceMotion;

  bool _disposed = false;
  bool _hasScrolledToTarget = false;
  int? _pendingScrollToUserMessageId;
  int _scrollWaitRetries = 0;
  static const int _maxScrollWaitRetries = 20; // 20 * 50ms = 1s max wait

  bool get hasScrolledToTarget => _hasScrolledToTarget;

  set pendingScrollToUserMessageId(int? id) {
    if (id != null) {
      cancelMessageAnchor();
      unreadMessageId = null;
    }
    _pendingScrollToUserMessageId = id;
  }

  /// Scrolls to the newest item for explicit navigation.
  void scrollToBottom({required bool isStreaming, bool instant = false}) {
    if (_disposed ||
        _start.isAnchored ||
        hasPendingTarget ||
        (!isStreaming && distanceFromLatest.value == 0)) {
      return;
    }
    if (instant || _reduceMotion() || (isStreaming && !PlatformUI.isDesktop)) {
      if (itemScrollController.isAttached) {
        itemScrollController.jumpTo(index: 0, alignment: 0);
      }
      return;
    }
    scrollToLatest();
  }

  bool get hasPendingTarget =>
      scrollTargetMessageId != null && !_hasScrolledToTarget;

  /// Supplies real bubble geometry, excluding a day or unread divider.
  void setMessageGeometry({
    required double? Function() messageTop,
    required double? Function() viewportTop,
    double topInset = 0,
  }) {
    _start.messageTop = messageTop;
    _start.viewportTop = viewportTop;
    _start.topInset = topInset;
  }

  void requestMessage(int id, {bool unread = false}) {
    if (_disposed) return;
    _latestRevision++;
    _latestInFlight = false;
    _start.release();
    _anchoredMessageId = null;
    _geometryMessageId = null;
    unreadMessageId = unread ? id : null;
    scrollTargetMessageId = id;
    _hasScrolledToTarget = false;
    _pendingScrollToUserMessageId = null;
  }

  void cancelMessageAnchor() {
    _latestRevision++;
    _latestInFlight = false;
    userHasChosenPosition = true;
    _start.release();
    _geometryMessageId = null;
    _anchoredMessageId = null;
    final wasPending = hasPendingTarget;
    _hasScrolledToTarget = true;
    // The response-start scroll after a send is not navigation. Send-time and
    // streaming scrolls pass through here too and must not cancel it.
    if (wasPending) {
      SchedulerBinding.instance.addPostFrameCallback((_) {
        if (!_disposed) _onScrolledToTarget();
      });
    }
  }

  /// Keeps the anchor's index in step with live and streaming rows.
  void updateMessages(List<Message> messages, {bool isStreaming = false}) {
    final id = _anchoredMessageId;
    if (id == null) return;
    final index = messages.indexWhere((message) => message.id == id);
    if (index < 0) {
      cancelMessageAnchor();
    } else {
      _start.updateIndex(messages.length - 1 - index + (isStreaming ? 1 : 0));
    }
  }

  int? get anchoredMessageId => _start.isAnchored ? _anchoredMessageId : null;

  /// Whether explicit navigation is still absorbing layout changes.
  ValueNotifier<bool> get messageAnchor => _start.anchor;

  /// Message whose mounted bubble supplies navigation geometry.
  int? get messageGeometryId => _geometryMessageId;

  /// Shared jump for find, unread and explicit navigation.
  void scrollToMessage(int messageIndex, List<Message> messages) {
    if (_disposed || messageIndex < 0 || messageIndex >= messages.length) {
      return;
    }
    _latestRevision++;
    _latestInFlight = false;
    _anchoredMessageId = messages[messageIndex].id;
    _geometryMessageId = _anchoredMessageId;
    _pendingScrollToUserMessageId = null;
    _start.show(messages.length - 1 - messageIndex);
  }

  /// After a streamed response completes, scrolls so the user's question
  /// sits at the top of the viewport. Retries briefly until the assistant
  /// response has appeared in the rendered message list.
  void scrollToResponseStart({required List<Message>? Function() getMessages}) {
    if (_disposed || _start.isAnchored || hasPendingTarget) {
      _scrollWaitRetries = 0;
      return;
    }

    final targetMessageId = _pendingScrollToUserMessageId;
    if (targetMessageId == null) {
      _scrollWaitRetries = 0;
      return;
    }

    final messages = getMessages();
    if (messages == null || messages.isEmpty) {
      _scrollWaitRetries = 0;
      return;
    }

    final targetIndex = messages.indexWhere((m) => m.id == targetMessageId);
    final hasAssistantResponse =
        targetIndex != -1 &&
        targetIndex < messages.length - 1 &&
        messages.any(
          (m) => m.role == MessageRole.assistant && m.id > targetMessageId,
        );

    if (!hasAssistantResponse) {
      _scrollWaitRetries++;
      if (_scrollWaitRetries > _maxScrollWaitRetries) {
        _pendingScrollToUserMessageId = null;
        _scrollWaitRetries = 0;
        return;
      }
      Future.delayed(const Duration(milliseconds: 50), () {
        if (!_disposed) scrollToResponseStart(getMessages: getMessages);
      });
      return;
    }

    _scrollWaitRetries = 0;

    final messageIndex = messages.indexWhere((m) => m.id == targetMessageId);
    if (messageIndex == -1) {
      _pendingScrollToUserMessageId = null;
      return;
    }

    _scrollToResponseStart(messages.length - 1 - messageIndex);
    _pendingScrollToUserMessageId = null;
  }

  /// The pre-navigation one-shot scroll, unchanged: the question's bottom
  /// edge (a reversed list's leading edge) goes to the viewport top, so the
  /// reply reads from its first line. Scroll physics keep a short reply on
  /// the newest edge. It installs no anchor and holds nothing.
  void _scrollToResponseStart(int index) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // A late Latest callback must not undo the response-start scroll.
      _latestRevision++;
      _latestInFlight = false;
      // Attachment is checked synchronously before the call, so the list
      // cannot detach between the check and the scroll.
      if (_disposed || !itemScrollController.isAttached) return;
      if (_reduceMotion()) {
        itemScrollController.jumpTo(index: index, alignment: 1);
        return;
      }
      itemScrollController.scrollTo(
        index: index,
        alignment: 1,
        duration: AppMotion.slow,
        curve: AppMotion.easeOut,
      );
    });
    // A settled transcript schedules no frame of its own.
    SchedulerBinding.instance.scheduleFrame();
  }

  /// Opens any message target once it has arrived in the loaded history.
  void scrollToTargetMessage(
    List<Message> messages, {
    bool isStreaming = false,
  }) {
    if (_disposed || !hasPendingTarget || !itemScrollController.isAttached) {
      return;
    }
    final index = messages.indexWhere((m) => m.id == scrollTargetMessageId);
    if (index < 0) return;
    scrollToMessage(index, messages);
    updateMessages(messages, isStreaming: isStreaming);
    _hasScrolledToTarget = true;
    _onScrolledToTarget();
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _start.dispose();
    itemPositionsListener.itemPositions.removeListener(_positionsChanged);
    distanceFromLatest.dispose();
    showLatest.dispose();
  }
}

/// Hands the transcript's scroll owner to the rows it builds, so a row can
/// reveal its own content and tell whether the reader scrolled away.
class ChatScrollScope extends InheritedWidget {
  /// Scopes [controller] to [child].
  const ChatScrollScope({
    super.key,
    required this.controller,
    required super.child,
  });

  /// The transcript's scroll owner.
  final ChatScrollController controller;

  /// The enclosing transcript's controller, or null outside a transcript.
  /// Callers read it on demand (taps, post-frame checks), so no dependency
  /// is registered.
  static ChatScrollController? maybeOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<ChatScrollScope>()?.controller;

  @override
  bool updateShouldNotify(ChatScrollScope oldWidget) =>
      !identical(controller, oldWidget.controller);
}

/// Whether a new card in this transcript row must leave the scroll alone,
/// because the reader scrolled away from the newest edge.
///
/// Their place is kept, and the turn's own status line leads back to the
/// card. Outside a transcript nothing is known about the reader: false.
bool chatReaderScrolledAway(BuildContext context) =>
    ChatScrollScope.maybeOf(context)?.readerScrolledAway ?? false;

/// Reveals a mounted decision using the transcript's unobscured viewport.
/// The nearest viewport handles reversed lists as well as ordinary lists.
Future<void> revealChatDecision(
  BuildContext target, {
  double bottomInset = 0,
  bool reduceMotion = false,
}) {
  final box = target.findRenderObject();
  final scrollable = Scrollable.maybeOf(target);
  if (box is! RenderBox || !box.hasSize || scrollable == null) {
    return Future.value();
  }
  final viewport = RenderAbstractViewport.maybeOf(box);
  if (viewport is! RenderBox) return Future.value();
  final viewportBox = viewport as RenderBox;
  final rect = MatrixUtils.transformRect(
    box.getTransformTo(viewport),
    Offset.zero & box.size,
  );
  final visibleBottom = (viewportBox.size.height - bottomInset).clamp(
    0.0,
    viewportBox.size.height,
  );
  final double shift;
  if (rect.height > visibleBottom || rect.bottom > visibleBottom) {
    shift = rect.bottom - visibleBottom;
  } else if (rect.top < 0) {
    shift = rect.top;
  } else {
    return Future.value();
  }
  final position = scrollable.position;
  final reversed = position.axisDirection == AxisDirection.up;
  final offset = (position.pixels + (reversed ? -shift : shift)).clamp(
    position.minScrollExtent,
    position.maxScrollExtent,
  );
  if (reduceMotion || AppMotion.reduce(target)) {
    position.jumpTo(offset);
    return Future.value();
  }
  return position.animateTo(
    offset,
    duration: AppMotion.standard,
    curve: AppMotion.easeOut,
  );
}
