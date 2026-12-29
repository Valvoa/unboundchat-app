// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/motion.dart';

/// Remembers which message IDs appeared while a transcript was already open.
/// Only a short append at the newest edge is a visible arrival. Older pages,
/// replacement windows and large catch-up batches are shown immediately.
class MessageArrivalTracker {
  MessageArrivalTracker(Iterable<int> initialIds) : _seen = initialIds.toSet();

  static const int maxAnimatedAppend = 2;
  final Set<int> _seen;
  final Set<int> _arrivals = {};

  /// Whether the transcript displayed this message before the latest update.
  bool hasSeen(int id) => _seen.contains(id);

  /// Records one complete displayed snapshot in oldest-to-newest order.
  void update(Iterable<int> ids, {bool allowAnimation = true}) {
    final current = ids.toList(growable: false);
    final currentIds = current.toSet();
    _arrivals.removeWhere((id) => !currentIds.contains(id));
    final unseen = current.where((id) => !_seen.contains(id)).toList();
    if (unseen.isEmpty) return;
    final newestEdge = current.skip(current.length - unseen.length);
    if (allowAnimation &&
        unseen.length <= maxAnimatedAppend &&
        newestEdge.toSet().containsAll(unseen)) {
      _arrivals.addAll(unseen);
    }
    _seen.addAll(unseen);
  }

  /// Whether this ID still has an entry animation to play.
  bool shouldAnimate(int id) => _arrivals.contains(id);

  /// Makes the entry a one-time event after it finishes or is skipped.
  void complete(int id) => _arrivals.remove(id);
}

/// Shared fade and short upward slide for a message that arrived on screen.
class MessageArrivalAnimation extends StatelessWidget {
  const MessageArrivalAnimation({
    super.key,
    required this.isArrival,
    this.isUser = false,
    required this.child,
    this.onComplete,
  });

  final bool isArrival;
  final bool isUser;
  final Widget child;
  final VoidCallback? onComplete;

  @override
  Widget build(BuildContext context) {
    if (!isArrival || AppMotion.reduce(context)) {
      if (onComplete != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (context.mounted) onComplete?.call();
        });
      }
      return child;
    }
    return TweenAnimationBuilder<double>(
      key: const ValueKey('message-arrival-animation'),
      tween: Tween(begin: 0, end: 1),
      duration: isUser ? AppMotion.slow : AppMotion.med,
      curve: isUser ? AppMotion.easeSpring : AppMotion.easeOut,
      onEnd: onComplete,
      builder: (context, progress, child) => Opacity(
        opacity: progress.clamp(0, 1),
        alwaysIncludeSemantics: true,
        child: Transform.translate(
          offset: Offset(0, (isUser ? 14 : 4) * (1 - progress)),
          child: isUser
              ? Transform.scale(
                  scale: .92 + .08 * progress,
                  alignment: AlignmentDirectional.bottomEnd,
                  child: child,
                )
              : child,
        ),
      ),
      child: child,
    );
  }
}
