// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/layout_class.dart';
import '../../../../core/config/spacing.dart';

/// Centers chat content using the two 760px caps in Open Rail docs/01.
///
/// Transcript padding lives inside its cap; composer strip padding is outside.
class ChatReadingColumn extends StatelessWidget {
  const ChatReadingColumn.transcript({
    super.key,
    required this.child,
    this.frameKey,
  }) : maxWidth = AppLayout.chatMeasure - 2 * AppLayout.chatTranscriptGutter;

  const ChatReadingColumn.composer({
    super.key,
    required this.child,
    this.frameKey,
  }) : maxWidth = AppLayout.chatMeasure + 2 * AppLayout.composerStripInset;

  /// Pane-level content already carries its own transcript gutter.
  const ChatReadingColumn.measure({
    super.key,
    required this.child,
    this.frameKey,
  }) : maxWidth = AppLayout.chatMeasure;

  /// Content to centre without changing its vertical size.
  final Widget child;

  /// Optional key on the measured frame for geometry checks.
  final Key? frameKey;
  final double maxWidth;

  @override
  Widget build(BuildContext context) {
    if (AppLayoutClass.of(context) == AppLayoutClass.phone) {
      return KeyedSubtree(key: frameKey, child: child);
    }
    return Center(
      heightFactor: 1,
      child: ConstrainedBox(
        key: frameKey,
        constraints: BoxConstraints(maxWidth: maxWidth),
        child: SizedBox(width: double.infinity, child: child),
      ),
    );
  }
}
