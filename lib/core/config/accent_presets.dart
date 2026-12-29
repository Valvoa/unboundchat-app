// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

/// A named accent color the user can pick from the settings picker.
typedef AccentPreset = ({Color color, String name});

/// Curated accent palette for the redesign.
///
/// Each seed lands inside the `AppChroma` brightness clamp so it reads
/// in both light and dark modes without further tuning. Picked over the
/// raw Material `Colors.X` set because:
/// - We dropped yellow/lime (too bright on white).
/// - We dropped Indigo (too close to Deep Navy).
/// - We dropped Orange (too close to Amber).
/// - We collapsed Purple+Deep Purple to one Royal Purple.
/// - We collapsed Red+Pink to one Crimson.
class AccentPresets {
  AccentPresets._();

  /// The default accent — matches the design handoff's deep navy.
  static const Color defaultSeed = Color(0xFF2D5BD9);

  /// The eight curated presets, in display order. The first is the default.
  static const List<AccentPreset> all = [
    (color: Color(0xFF2D5BD9), name: 'Deep Navy'),
    (color: Color(0xFF8B5CF6), name: 'Royal Purple'),
    (color: Color(0xFF22A06B), name: 'Forest'),
    (color: Color(0xFF14B8A6), name: 'Teal'),
    (color: Color(0xFFDC2F4F), name: 'Crimson'),
    (color: Color(0xFFE0A030), name: 'Amber'),
    (color: Color(0xFF06B6D4), name: 'Cyan'),
    (color: Color(0xFFC026D3), name: 'Magenta'),
  ];
}
