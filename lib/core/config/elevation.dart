// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import 'app_chroma.dart';

/// Semantic elevation and shadow tokens for the design language.
///
/// Numeric values mirror Material elevations so these tokens preserve the
/// existing depth treatment.
abstract final class AppElevation {
  AppElevation._();

  static const double flat = 0;
  static const double card = 1;
  static const double raisedControl = 2;
  static const double menu = 4;
  static const double floating = 6;
  static const double overlay = 12;
  static const double dialog = 24;

  /// Low ambient lift for gallery specimens and surfaces.
  static List<BoxShadow> ambient(AppChroma chroma) => [
    BoxShadow(
      color: chroma.scrim.withValues(alpha: 0.14),
      offset: const Offset(0, 2),
      blurRadius: 8,
      spreadRadius: -2,
    ),
  ];

  /// Floating overlay shadow. Centralized so surfaces share depth tuning.
  static List<BoxShadow> floatingShadow(AppChroma chroma) => [
    BoxShadow(
      color: chroma.scrim.withValues(alpha: 0.22),
      offset: const Offset(0, 12),
      blurRadius: 32,
      spreadRadius: -10,
    ),
  ];

  /// Brand emphasis without implying a higher physical surface.
  static List<BoxShadow> accentGlow(AppChroma chroma) => [
    BoxShadow(
      color: chroma.accentGlow,
      offset: const Offset(0, 8),
      blurRadius: 24,
      spreadRadius: -10,
    ),
  ];

  /// Four-pixel ring around the send action.
  static List<BoxShadow> sendRing(AppChroma c) => [
    BoxShadow(color: c.accentContainer, spreadRadius: 4),
  ];

  /// Four-pixel focus ring; the caller also draws an accent border.
  static List<BoxShadow> focusRing(AppChroma c) => sendRing(c);

  /// Raised glow for a hovered primary action.
  static List<BoxShadow> ctaGlowHover(AppChroma c) => [
    BoxShadow(
      color: c.accentGlow,
      offset: const Offset(0, 16),
      blurRadius: 36,
      spreadRadius: -12,
    ),
  ];

  /// Low glow beneath a selected pill.
  static List<BoxShadow> pillOnGlow(AppChroma c) => [
    BoxShadow(
      color: c.accentGlow,
      offset: const Offset(0, 4),
      blurRadius: 14,
      spreadRadius: -6,
    ),
  ];

  /// Focus glow beneath a composer.
  static List<BoxShadow> composerFocus(AppChroma c) => [
    BoxShadow(
      color: c.accentGlow,
      offset: const Offset(0, 12),
      blurRadius: 32,
      spreadRadius: -20,
    ),
  ];

  /// Highlight for the current chart cell.
  static List<BoxShadow> chartTodayGlow(AppChroma c) => [
    BoxShadow(color: c.accentGlow, blurRadius: 12),
  ];
}
