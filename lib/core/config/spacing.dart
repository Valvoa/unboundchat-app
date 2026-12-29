// SPDX-License-Identifier: MIT
import 'package:flutter/widgets.dart';

/// Spacing scale (4px base).
abstract final class AppSpacing {
  AppSpacing._();

  static const double xs = 4.0;
  static const double s = 8.0;
  static const double m = 12.0;
  static const double l = 16.0;
  static const double xl = 24.0;
  static const double xxl = 32.0;
}

/// Border-radius scale.
abstract final class AppRadius {
  AppRadius._();

  /// Fine details such as swatches and compact indicators.
  static const double xs = 4.0;

  /// Tags, small icons, citation num badge.
  static const double s = 8.0;

  /// Cards, code blocks, plan tiles.
  static const double m = 14.0;

  /// Bubbles, Pro card, composer.
  static const double l = 20.0;

  /// Hero corners (drawer head).
  static const double xl = 28.0;

  /// Full pill (filter chips, CTA buttons).
  static const double pill = 999.0;

  /// Compact badge corner.
  static const double badge = 6;

  /// Small tile corner.
  static const double tileSm = 9;

  /// Tile corner.
  static const double tile = 10;

  /// Button corner.
  static const double button = 12;

  static BorderRadius get rXS => BorderRadius.circular(xs);
  static BorderRadius get rS => BorderRadius.circular(s);
  static BorderRadius get rM => BorderRadius.circular(m);
  static BorderRadius get rL => BorderRadius.circular(l);
  static BorderRadius get rXL => BorderRadius.circular(xl);
  static BorderRadius get rPill => BorderRadius.circular(pill);
}

/// Shared Open Rail dimensions and interaction thresholds.
abstract final class AppLayout {
  AppLayout._();

  /// Layout width, size, or threshold for sidebar desktop.
  static const double sidebarDesktop = 280;

  /// Layout width, size, or threshold for sidebar split.
  static const double sidebarSplit = 320;

  /// Layout width, size, or threshold for sidebar rail.
  static const double sidebarRail = 64;

  /// Layout threshold for sidebar collapse below.
  static const double sidebarCollapseBelow = 900;

  /// Layout width, size, or threshold for settings rail.
  static const double settingsRail = 240;

  /// Layout width, size, or threshold for content max.
  static const double contentMax = 760;

  /// Reading width shared by ordinary and Hermes chat.
  static const double chatMeasure = 760;

  /// Horizontal inset inside the transcript's 760px border box.
  static const double chatTranscriptGutter = 16;

  /// Horizontal padding outside the 760px composer card.
  static const double composerStripInset = 10;

  /// Layout width, size, or threshold for onboarding column.
  static const double onboardingColumn = 440;

  /// Layout threshold for onboarding two column at.
  static const double onboardingTwoColumnAt = 760;

  /// Layout width, size, or threshold for onboarding column gap.
  static const double onboardingColumnGap = 56;

  /// Layout width, size, or threshold for empty chat max.
  static const double emptyChatMax = 420;

  /// Layout width, size, or threshold for gallery max.
  static const double galleryMax = 960;

  /// Layout width, size, or threshold for dialog width.
  static const double dialogWidth = 420;

  /// Layout width, size, or threshold for dialog wide width.
  static const double dialogWideWidth = 640;

  /// Layout width, size, or threshold for dialog height inset.
  static const double dialogHeightInset = 48;

  /// Standard menu width on touch layouts.
  static const double menuWidth = 220;

  /// Standard menu width on desktop.
  static const double menuWidthDesktop = 240;

  /// Maximum width for menu actions with long labels.
  static const double menuMaxWidth = 320;

  /// Layout width, size, or threshold for sheet max width.
  static const double sheetMaxWidth = 600;

  /// Layout width, size, or threshold for sheet height inset.
  static const double sheetHeightInset = 40;

  /// Layout width, size, or threshold for model dialog.
  static const Size modelDialog = Size(640, 680);

  /// Layout width, size, or threshold for palette top fraction.
  static const double paletteTopFraction = .10;

  /// Layout width, size, or threshold for palette max height fraction.
  static const double paletteMaxHeightFraction = .70;

  /// Layout width, size, or threshold for toast max width.
  static const double toastMaxWidth = 440;

  /// Layout width, size, or threshold for toast bottom chat.
  static const double toastBottomChat = 150;

  /// Layout width, size, or threshold for toast bottom.
  static const double toastBottom = 48;

  /// Layout width, size, or threshold for hit target.
  static const double hitTarget = 44;

  /// Layout width, size, or threshold for icon button.
  static const double iconButton = 40;

  /// Layout width, size, or threshold for composer tool.
  static const double composerTool = 36;

  /// Layout width, size, or threshold for tablet shortest side.
  static const double tabletShortestSide = 600;

  /// Layout threshold for jump to latest after.
  static const double jumpToLatestAfter = 400;

  /// Layout threshold for auto scroll within.
  static const double autoScrollWithin = 260;

  /// Layout width, size, or threshold for swipe clamp.
  static const double swipeClamp = 140;

  /// Layout width, size, or threshold for swipe arm.
  static const double swipeArm = 90;

  /// Layout width, size, or threshold for swipe slop.
  static const double swipeSlop = 8;

  /// Layout threshold for pull egg threshold.
  static const double pullEggThreshold = 110;

  /// Layout threshold for wheel egg delta.
  static const double wheelEggDelta = 900;
}
