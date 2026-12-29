// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../../core/config/motion.dart';

/// A fixed action slot that swaps its mic and send/stop faces in place.
class ChatComposerSendSlot extends StatelessWidget {
  const ChatComposerSendSlot({
    super.key,
    required this.mic,
    required this.child,
    required this.showMic,
  });

  final Widget mic;
  final Widget child;
  final bool showMic;

  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: 44,
    child: AnimatedSwitcher(
      key: const ValueKey('chat-composer-action-switcher'),
      duration: AppMotion.accessible(context, AppMotion.med),
      switchInCurve: AppMotion.easeOut,
      switchOutCurve: AppMotion.easeOut,
      transitionBuilder: (child, animation) => FadeTransition(
        opacity: animation,
        child: ScaleTransition(
          scale: Tween<double>(begin: .5, end: 1).animate(
            CurvedAnimation(parent: animation, curve: AppMotion.easeSpring),
          ),
          child: RotationTransition(
            turns: Tween<double>(begin: -1 / 9, end: 0).animate(animation),
            child: child,
          ),
        ),
      ),
      layoutBuilder: (currentChild, previousChildren) => Stack(
        alignment: Alignment.center,
        children: [
          for (final child in previousChildren)
            ExcludeFocus(
              child: ExcludeSemantics(child: IgnorePointer(child: child)),
            ),
          ?currentChild,
        ],
      ),
      child: showMic ? mic : child,
    ),
  );
}
