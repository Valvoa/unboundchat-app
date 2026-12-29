// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/platform_ui.dart';
import '../../../../core/config/spacing.dart';

/// Horizontal scroller for wide answer content: card rows and tables.
///
/// Phones swipe, and the clipped edge already shows there is more, so no
/// scrollbar is drawn there; its thumb only ever landed on the content.
/// Desktop keeps one for mouse users, in its own gutter below the content.
/// Screen insets are dropped for the bar: they belong to the window, and the
/// bottom inset lifted the thumb onto the cards.
class AnswerHorizontalScroll extends StatelessWidget {
  const AnswerHorizontalScroll({
    super.key,
    required this.controller,
    required this.overflows,
    required this.child,
  });

  /// Owned by the caller, which may read the offset (edge fades).
  final ScrollController controller;

  /// Whether [child] is wider than the viewport; only then is a bar shown.
  final bool overflows;

  final Widget child;

  /// Room below the content for the desktop thumb.
  static const gutter = AppSpacing.m;

  @override
  Widget build(BuildContext context) {
    final bar = PlatformUI.isDesktop;
    final scroller = SingleChildScrollView(
      controller: controller,
      scrollDirection: Axis.horizontal,
      padding: EdgeInsets.only(bottom: bar && overflows ? gutter : 0),
      child: child,
    );
    if (!bar) return scroller;
    return MediaQuery.removePadding(
      context: context,
      removeLeft: true,
      removeTop: true,
      removeRight: true,
      removeBottom: true,
      child: Scrollbar(
        controller: controller,
        thumbVisibility: overflows,
        child: scroller,
      ),
    );
  }
}
