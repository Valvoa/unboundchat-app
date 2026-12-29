// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Platform-specific UI configuration
///
/// Design Philosophy:
/// - Android: Material Design 3 (touch-optimized, 12px corners, larger targets)
/// - Windows: Material Design with Fluent-inspired adjustments (8px corners, denser layout, Mica effects)
/// - Unified codebase with platform-aware constants
///
/// Also owns cross-platform haptic and hover interaction tokens.
class PlatformUI {
  PlatformUI._();

  /// Test-only override for platform-gated widget behavior.
  @visibleForTesting
  static bool? debugIsDesktopOverride;

  /// Whether running on desktop platform
  static bool get isDesktop =>
      debugIsDesktopOverride ??
      (Platform.isWindows || Platform.isMacOS || Platform.isLinux);

  /// Whether running on mobile platform
  static bool get isMobile => debugIsDesktopOverride != null
      ? !debugIsDesktopOverride!
      : Platform.isAndroid || Platform.isIOS;

  /// Test-only override for Windows-specific styling (radii, borders).
  @visibleForTesting
  static bool? debugIsWindowsOverride;

  /// Whether running on Windows specifically
  static bool get isWindows => debugIsWindowsOverride ?? Platform.isWindows;

  /// Test-only override for macOS keyboard labels.
  @visibleForTesting
  static bool? debugIsMacOSOverride;

  /// Whether the current platform is macOS.
  static bool get isMacOS => debugIsMacOSOverride ?? Platform.isMacOS;

  /// Modifier shown in shortcut hints.
  static String get shortcutModifierLabel => isMacOS ? '⌘' : 'Ctrl';

  // ============ Corner Radii ============
  // Windows 11 uses 8px corners, Material uses 12-16px

  /// Small corner radius (chips, small buttons)
  static double get radiusSmall => isWindows ? 6.0 : 8.0;

  /// Medium corner radius (cards, dialogs)
  static double get radiusMedium => isWindows ? 10.0 : 12.0;

  /// Large corner radius (sheets, large containers)
  static double get radiusLarge => isWindows ? 12.0 : 16.0;

  /// Border radius for cards
  static BorderRadius get cardBorderRadius =>
      BorderRadius.circular(radiusMedium);

  /// Border radius for buttons
  static BorderRadius get buttonBorderRadius =>
      BorderRadius.circular(radiusSmall);

  /// Border radius for input fields
  static BorderRadius get inputBorderRadius =>
      BorderRadius.circular(radiusMedium);

  /// Border radius for dialogs
  static BorderRadius get dialogBorderRadius =>
      BorderRadius.circular(radiusMedium);

  /// Border radius for FAB
  static BorderRadius get fabBorderRadius =>
      BorderRadius.circular(isWindows ? 12.0 : 16.0);

  // ============ Spacing & Density ============
  // Desktop can use denser layouts since users have precise mouse input

  /// Visual density for the platform
  static VisualDensity get visualDensity =>
      isDesktop ? VisualDensity.compact : VisualDensity.standard;

  /// Default padding for content
  static EdgeInsets get contentPadding => isDesktop
      ? const EdgeInsets.symmetric(horizontal: 12, vertical: 8)
      : const EdgeInsets.symmetric(horizontal: 16, vertical: 12);

  /// Padding for list tiles
  static EdgeInsets get listTilePadding => isDesktop
      ? const EdgeInsets.symmetric(horizontal: 12, vertical: 4)
      : const EdgeInsets.symmetric(horizontal: 16, vertical: 8);

  /// Input field content padding
  static EdgeInsets get inputContentPadding => isDesktop
      ? const EdgeInsets.symmetric(horizontal: 12, vertical: 10)
      : const EdgeInsets.symmetric(horizontal: 16, vertical: 14);

  /// Minimum touch target size
  static double get minTouchTarget => isDesktop ? 32.0 : 48.0;

  /// Icon size for actions
  static double get actionIconSize => isDesktop ? 20.0 : 24.0;

  // ============ AppBar Configuration ============

  /// AppBar height
  static double get appBarHeight => isDesktop ? 48.0 : 56.0;

  /// Whether to center AppBar title
  static bool get centerAppBarTitle =>
      !isWindows; // Windows typically left-aligns

  /// AppBar elevation
  static double get appBarElevation => 0;

  // ============ Typography Adjustments ============
  // Windows uses Segoe UI, we'll use system font but adjust sizing

  /// Font size multiplier for desktop (slightly smaller text is fine)
  static double get fontSizeMultiplier => isDesktop ? 0.95 : 1.0;

  // ============ Colors & Effects ============

  /// Surface tint opacity for cards (Windows uses more subtle tints)
  static double get surfaceTintOpacity => isWindows ? 0.03 : 0.05;

  /// Whether to use elevated surfaces (shadows) or flat design
  static bool get useElevation =>
      !isWindows; // Windows 11 prefers flat with borders

  /// Default surface elevation
  static double get surfaceElevation => isWindows ? 0 : 1;

  /// Card border for Windows (replaces elevation)
  static Border? get cardBorder => isWindows
      ? Border.all(color: Colors.grey.withValues(alpha: 0.2), width: 1)
      : null;

  // ============ Scroll Physics ============

  /// Scroll physics appropriate for platform
  static ScrollPhysics get scrollPhysics =>
      isDesktop ? const ClampingScrollPhysics() : const BouncingScrollPhysics();

  // ============ Hover Effects ============

  /// Whether to show hover effects (desktop only)
  static bool get showHoverEffects => isDesktop;

  /// Hover highlight color
  static Color hoverColor(BuildContext context) => isDesktop
      ? Theme.of(context).colorScheme.primary.withValues(alpha: 0.08)
      : Colors.transparent;

  /// Pressed highlight color (slightly stronger than hover)
  static Color pressedColor(BuildContext context) => isDesktop
      ? Theme.of(context).colorScheme.primary.withValues(alpha: 0.12)
      : Theme.of(context).colorScheme.primary.withValues(alpha: 0.1);

  // ============ Haptic Feedback ============

  /// Trigger light haptic feedback (for selections, toggles)
  static void hapticLight() {
    if (isMobile) {
      HapticFeedback.lightImpact();
    }
  }

  /// Trigger medium haptic feedback (for button presses, confirmations)
  static void hapticMedium() {
    if (isMobile) {
      HapticFeedback.mediumImpact();
    }
  }

  /// Trigger selection click haptic (for list items, radio buttons)
  static void hapticSelection() {
    if (isMobile) {
      HapticFeedback.selectionClick();
    }
  }

  /// Trigger heavy haptic feedback (for destructive actions, errors)
  static void hapticHeavy() {
    if (isMobile) {
      HapticFeedback.heavyImpact();
    }
  }

  /// Border radius for hover highlight
  static BorderRadius hoverBorderRadius(double radius) =>
      BorderRadius.circular(radius);
}

/// Extension to easily access platform UI from BuildContext
extension PlatformUIContext on BuildContext {
  /// Get platform-aware card decoration
  BoxDecoration get platformCardDecoration {
    final theme = Theme.of(this);
    return BoxDecoration(
      color: theme.colorScheme.surface,
      borderRadius: PlatformUI.cardBorderRadius,
      border: PlatformUI.cardBorder,
      boxShadow: PlatformUI.useElevation
          ? [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.1),
                blurRadius: 4,
                offset: const Offset(0, 2),
              ),
            ]
          : null,
    );
  }
}
