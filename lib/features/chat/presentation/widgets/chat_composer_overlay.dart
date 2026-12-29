// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import 'chat_composer_size_observer.dart';

/// Pins the measured composer above the transcript's scrolling canvas.
class ChatComposerOverlay extends StatelessWidget {
  const ChatComposerOverlay({
    required this.child,
    required this.onSizeChanged,
    super.key,
  });

  final Widget child;
  final ValueChanged<Size> onSizeChanged;

  @override
  Widget build(BuildContext context) => Positioned(
    left: 0,
    right: 0,
    bottom: 0,
    child: ChatComposerSizeObserver(onSizeChanged: onSizeChanged, child: child),
  );
}
