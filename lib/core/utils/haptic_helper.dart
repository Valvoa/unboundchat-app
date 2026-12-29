// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Centralized haptic feedback helper that triggers on all native platforms.
///
/// Uses `!kIsWeb` instead of platform checks because:
/// - It's a compile-time constant (more reliable)
/// - Works consistently across all native platforms
/// - Desktop platforms simply ignore haptic calls (no-op)
/// - Avoids potential issues with Platform checks on Android
///
/// Usage:
/// ```dart
/// HapticHelper.light();     // Light tap (selection, toggle)
/// HapticHelper.medium();    // Medium impact (button press, send)
/// HapticHelper.heavy();     // Heavy impact (delete, important action)
/// HapticHelper.selection(); // Selection click (list item selection)
/// ```
class HapticHelper {
  HapticHelper._();

  /// Light haptic feedback for subtle interactions like selection changes.
  static void light() {
    if (!kIsWeb) {
      HapticFeedback.lightImpact();
    }
  }

  /// Medium haptic feedback for standard interactions like button presses.
  static void medium() {
    if (!kIsWeb) {
      HapticFeedback.mediumImpact();
    }
  }

  /// Heavy haptic feedback for significant actions like deletions.
  static void heavy() {
    if (!kIsWeb) {
      HapticFeedback.heavyImpact();
    }
  }

  /// Selection click feedback for discrete selections (list items, tabs).
  static void selection() {
    if (!kIsWeb) {
      HapticFeedback.selectionClick();
    }
  }

  /// Vibrate pattern for error or warning states (only available on some platforms).
  static void vibrate() {
    if (!kIsWeb) {
      HapticFeedback.vibrate();
    }
  }
}
