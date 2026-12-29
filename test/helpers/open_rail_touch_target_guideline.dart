// SPDX-License-Identifier: MIT
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

/// Checks the 44px touch rule while respecting WCAG 2.5.8's inline exception.
/// Read-only selectable prose exposes long-press semantics for text selection;
/// it is inline content, not a control. All tappable controls remain checked.
class OpenRailTouchTargetGuideline extends MinimumTapTargetGuideline {
  const OpenRailTouchTargetGuideline()
    : super(
        size: const Size(44, 44),
        link: 'AGENTS.md touch target rule and WCAG 2.5.8 inline exception',
      );

  @override
  bool shouldSkipNode(SemanticsNode node) {
    final data = node.getSemanticsData();
    if (data.flagsCollection.isTextField &&
        data.flagsCollection.isReadOnly &&
        data.hasAction(ui.SemanticsAction.longPress) &&
        !data.hasAction(ui.SemanticsAction.tap)) {
      return true;
    }
    return super.shouldSkipNode(node);
  }
}
