// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/config/motion.dart';
import '../../../../core/config/platform_ui.dart';
import '../../../../core/config/spacing.dart' show AppRadius;
import '../../../../core/database/database.dart';
import '../../../../core/database/tables.dart';
import '../../domain/repositories/message_repository.dart';
import 'message_arrival_animation.dart';
import 'message_geometry.dart';
import 'message_bubble.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

export 'streaming/pixel_cursor.dart' show StreamingCursor;

/// Animated wrapper for MessageBubble that adds entry animations
/// and enhanced visual effects.
///
/// Uses token-driven entry animations and hover effects for message bubbles.
class AnimatedMessageBubble extends ConsumerStatefulWidget {
  final Message message;
  final MessageGeometryRegistry? bubbleGeometry;
  final bool metaFade;
  final VoidCallback? onRetry;
  final String? failedLabel;
  final String? failedSemanticsLabel;
  final VoidCallback? onRegenerate;
  final VoidCallback? onEdit;
  final VoidCallback? onDelete;
  final void Function(Attachment attachment)? onTapImage;
  final String? highlightQuery;
  final SearchTextRange? highlightRange;
  final bool registerHighlightKey;
  final bool isScrollTarget;

  /// Index in the message list (for stagger animation)
  final int index;

  /// Whether this is a newly added message (should animate)
  final bool isNewMessage;

  /// Called when entry animation completes (for scroll-to-response)
  final VoidCallback? onAnimationComplete;

  /// Called when user wants to refine research results.
  final Future<bool> Function(String text)? onUiBlockSend;
  final void Function(int messageId, String refinement)? onRefineResearch;
  final Future<void> Function(String parentRunSyncId, String task)?
  onResumeAgentRun;

  const AnimatedMessageBubble({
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
    this.index = 0,
    this.isNewMessage = false,
    this.onAnimationComplete,
    this.onRefineResearch,
    this.onUiBlockSend,
    this.onResumeAgentRun,
  });

  @override
  ConsumerState<AnimatedMessageBubble> createState() =>
      _AnimatedMessageBubbleState();
}

class _AnimatedMessageBubbleState extends ConsumerState<AnimatedMessageBubble> {
  final ValueNotifier<bool> _hoverNotifier = ValueNotifier(false);
  bool _animationCompleted = false;

  void _markAnimationComplete() {
    if (!mounted) return;
    _animationCompleted = true;
    widget.onAnimationComplete?.call();
  }

  @override
  void didUpdateWidget(covariant AnimatedMessageBubble oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.message.id != widget.message.id) {
      _animationCompleted = false;
    }
  }

  @override
  void dispose() {
    _hoverNotifier.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isUser = widget.message.role == MessageRole.user;

    final shouldAnimate = widget.isNewMessage && !_animationCompleted;

    // Build the base message bubble
    Widget bubble = MessageBubble(
      message: widget.message,
      bubbleGeometry: widget.bubbleGeometry,
      metaFade: widget.metaFade,
      onRetry: widget.onRetry,
      failedLabel: widget.failedLabel,
      failedSemanticsLabel: widget.failedSemanticsLabel,
      onRegenerate: widget.onRegenerate,
      onEdit: widget.onEdit,
      onDelete: widget.onDelete,
      onTapImage: widget.onTapImage,
      highlightQuery: widget.highlightQuery,
      highlightRange: widget.highlightRange,
      registerHighlightKey: widget.registerHighlightKey,
      isScrollTarget: widget.isScrollTarget,
      isFreshArrival: shouldAnimate,
      onRefineResearch: widget.onRefineResearch,
      onUiBlockSend: widget.onUiBlockSend,
      onResumeAgentRun: widget.onResumeAgentRun,
    );

    // Add a desktop hover shadow to user bubbles. Assistant messages have
    // no bubble to shadow.
    if (PlatformUI.isDesktop && isUser) {
      bubble = MouseRegion(
        onEnter: (_) => _hoverNotifier.value = true,
        onExit: (_) => _hoverNotifier.value = false,
        child: ValueListenableBuilder<bool>(
          valueListenable: _hoverNotifier,
          builder: (context, isHovered, child) {
            return AnimatedContainer(
              duration: AppMotion.accessible(context, AppMotion.fast),
              curve: AppMotion.easeOut,
              decoration: BoxDecoration(
                borderRadius: AppRadius.rL,
                boxShadow: isHovered
                    ? [
                        BoxShadow(
                          color: context.chroma.accentGlow.withValues(
                            alpha: 0.10,
                          ),
                          blurRadius: 12,
                          offset: const Offset(0, 4),
                        ),
                      ]
                    : null,
              ),
              child: child,
            );
          },
          child: bubble,
        ),
      );
    }

    return MessageArrivalAnimation(
      isArrival: shouldAnimate,
      isUser: isUser,
      onComplete: _markAnimationComplete,
      child: bubble,
    );
  }
}

/// Status indicator dot for message states
class MessageStatusIndicator extends StatelessWidget {
  final MessageStatus status;
  final Color? color;

  const MessageStatusIndicator({super.key, required this.status, this.color});

  @override
  Widget build(BuildContext context) {
    Color indicatorColor;
    switch (status) {
      case MessageStatus.sending:
        indicatorColor = context.chroma.accent;
      case MessageStatus.streaming:
        indicatorColor = context.chroma.accent;
      case MessageStatus.sent:
        indicatorColor = context.chroma.accent.withValues(alpha: 0.5);
      case MessageStatus.failed:
        indicatorColor = context.chroma.danger;
      case MessageStatus.cancelled:
        indicatorColor = context.chroma.textDisabled;
      case MessageStatus.interrupted:
        indicatorColor = context.chroma.textTertiary;
    }

    if (status == MessageStatus.streaming) {
      // Pulsing animation for streaming
      return _PulsingDot(color: color ?? indicatorColor);
    }

    return Container(
      width: 8,
      height: 8,
      decoration: BoxDecoration(
        color: color ?? indicatorColor,
        shape: BoxShape.circle,
      ),
    );
  }
}

class _PulsingDot extends StatefulWidget {
  final Color color;

  const _PulsingDot({required this.color});

  @override
  State<_PulsingDot> createState() => _PulsingDotState();
}

class _PulsingDotState extends State<_PulsingDot>
    with SingleTickerProviderStateMixin {
  late AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(vsync: this, duration: AppMotion.ambient);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    AppMotion.syncRepeating(
      context,
      _controller,
      active: true,
      reverse: true,
      restingValue: 1,
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cursorColor = widget.color;
    return RepaintBoundary(
      child: AnimatedBuilder(
        animation: _controller,
        builder: (context, child) {
          return Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(
              color: cursorColor.withValues(
                alpha: 0.3 + (_controller.value * 0.7),
              ),
              shape: BoxShape.circle,
              boxShadow: [
                BoxShadow(
                  color: cursorColor.withValues(alpha: 0.3 * _controller.value),
                  blurRadius: (4 * _controller.value).clamp(0, double.infinity),
                  spreadRadius: (1 * _controller.value).clamp(
                    0,
                    double.infinity,
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}
