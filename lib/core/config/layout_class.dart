// SPDX-License-Identifier: MIT
import 'package:flutter/widgets.dart';

import 'platform_ui.dart';
import 'spacing.dart';

/// Navigation shell chosen from platform and the touch device's shortest side.
enum AppLayoutClass {
  /// Stacked phone routes.
  phone,

  /// Two panes on an open foldable or tablet.
  splitTouch,

  /// Desktop sidebar, optionally collapsed.
  desktop;

  /// Test-only size-class override.
  @visibleForTesting
  static AppLayoutClass? debugOverride;

  /// Current navigation class.
  static AppLayoutClass of(BuildContext context) {
    if (debugOverride case final value?) return value;
    if (PlatformUI.isDesktop) return desktop;
    final size = MediaQuery.sizeOf(context);
    return size.shortestSide >= AppLayout.tabletShortestSide
        ? splitTouch
        : phone;
  }

  /// Whether this form uses simultaneous navigation and content panes.
  bool get isSplit => this != phone;

  /// Whether a desktop sidebar should start as a narrow rail.
  static bool sidebarAutoCollapsed(BuildContext context) =>
      of(context) == desktop &&
      MediaQuery.sizeOf(context).width < AppLayout.sidebarCollapseBelow;
}
