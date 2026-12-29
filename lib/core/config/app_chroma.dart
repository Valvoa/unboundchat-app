// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

/// Unbound's v2 semantic color system.
///
/// Single source of truth for app surfaces, content, accent, and status
/// colors. Wired into [ThemeData.extensions] in `theme.dart` so widgets can
/// read it via
/// `Theme.of(context).extension<AppChroma>()` — the [BuildContext.chroma]
/// extension at the bottom of this file is the ergonomic accessor.
///
/// The factory [AppChroma.from] computes every token from two inputs:
/// - [Brightness] — flips the surface/text/hairline/provider ramps
/// - seed [Color] — the user's accent pick; drives `accent*`, the user
///   message bubble gradient, focus rings, and CTAs
///
/// Semantic colors (warning/success/danger, provider tints, cost tiers) are
/// constant per brightness — they communicate identity, not accent.
@immutable
class AppChroma extends ThemeExtension<AppChroma> {
  /// Schema marker for tooling and the in-app design-token gallery.
  static const int version = 2;

  // ============ Surfaces (cool charcoal, hue 270, chroma 0.012) ============

  /// Base canvas — the deepest surface.
  final Color canvas;

  /// Chrome (top bar, drawer head).
  final Color chrome;

  /// Cards, sheets, composer.
  final Color surface;

  /// Elevated (hovered cards, code blocks).
  final Color surfaceRaised;

  /// Hover overlay for icon buttons.
  final Color surfaceInteractive;

  // ============ Borders ============

  /// Default 1px hairline (alpha-baked).
  final Color borderSubtle;

  /// Stronger hairline (composer resting).
  final Color borderStrong;

  // ============ Text ============

  /// Primary text.
  final Color textPrimary;

  /// Secondary text (subtitles, body).
  final Color textSecondary;

  /// Tertiary text (captions, meta).
  final Color textTertiary;

  /// Muted text (placeholders, disabled).
  final Color textDisabled;

  // ============ Accent (derived from seed + brightness) ============

  /// Brand accent. Lightness clamped to a readable range per brightness.
  final Color accent;

  /// Lighter shade — gradient top stop on send/CTA.
  final Color accentHover;

  /// Darker shade — pressed state.
  final Color accentPressed;

  /// 18% alpha — soft backgrounds (active pills, soft chips).
  final Color accentContainer;

  /// 24% alpha — the slightly stronger "pressed/active" overlay.
  final Color accentContainerStrong;

  /// 45% alpha — hover borders.
  final Color accentBorder;

  /// 45% alpha — glow shadows.
  final Color accentGlow;

  /// Same-hue accent ink guaranteed to meet 4.5:1 on app surfaces.
  final Color accentInk;

  /// Foreground guaranteed to meet WCAG AA against [accent].
  final Color onAccent;

  /// Modal scrim. Alpha-baked so overlays share one predictable veil.
  final Color scrim;

  // ============ User message bubble (derived from seed + brightness) ============

  /// Top stop of the user-bubble gradient.
  final Color bubbleTop;

  /// Bottom stop of the user-bubble gradient.
  final Color bubbleBottom;

  /// Hairline border around the user bubble.
  final Color bubbleBorder;

  // ============ Semantic accents (constant per brightness) ============

  /// Pinned items, Pro badge.
  final Color warning;

  /// 14% alpha warning — soft chips/backgrounds.
  final Color warningContainer;

  /// Verified, ZDR tag.
  final Color success;

  /// 14% alpha success.
  final Color successContainer;

  /// Destructive (delete, error).
  final Color danger;

  /// 14% alpha danger.
  final Color dangerContainer;

  // ============ Provider tints (constant per brightness, never per accent) ============

  final Color pOpenAI;
  final Color pGoogle;
  final Color pRouter;
  final Color pSelf;

  // ============ Cost tiers (constant per brightness) ============

  final Color costFree;
  final Color costBudget;
  final Color costLow;
  final Color costMid;
  final Color costHigh;
  final Color costPremium;
  final Color costUnknown;

  const AppChroma({
    required this.canvas,
    required this.chrome,
    required this.surface,
    required this.surfaceRaised,
    required this.surfaceInteractive,
    required this.borderSubtle,
    required this.borderStrong,
    required this.textPrimary,
    required this.textSecondary,
    required this.textTertiary,
    required this.textDisabled,
    required this.accent,
    required this.accentHover,
    required this.accentPressed,
    required this.accentContainer,
    required this.accentContainerStrong,
    required this.accentBorder,
    required this.accentGlow,
    required this.accentInk,
    required this.onAccent,
    required this.scrim,
    required this.bubbleTop,
    required this.bubbleBottom,
    required this.bubbleBorder,
    required this.warning,
    required this.warningContainer,
    required this.success,
    required this.successContainer,
    required this.danger,
    required this.dangerContainer,
    required this.pOpenAI,
    required this.pGoogle,
    required this.pRouter,
    required this.pSelf,
    required this.costFree,
    required this.costBudget,
    required this.costLow,
    required this.costMid,
    required this.costHigh,
    required this.costPremium,
    required this.costUnknown,
  });

  /// Build the full chroma from a brightness + accent seed.
  ///
  /// The seed's HSL lightness is clamped to a readable window so any user
  /// pick lands in a workable range:
  /// - Dark mode: lightness clamped to [0.50, 0.62]
  /// - Light mode: lightness clamped to [0.40, 0.55]
  ///
  /// Material's [ColorScheme.primary] should be set to the same clamped
  /// value so checkboxes/sliders/FilledButton stay in lockstep — see
  /// [clampSeedFor].
  factory AppChroma.from({
    required Brightness brightness,
    required Color seed,
  }) {
    final dark = brightness == Brightness.dark;
    final canvas = dark ? const Color(0xFF0B0D10) : const Color(0xFFFFFFFF);
    final chrome = dark ? const Color(0xFF121419) : const Color(0xFFF6F7F9);
    final surface = dark ? const Color(0xFF181A20) : const Color(0xFFEDEFF3);
    final surfaceRaised = dark
        ? const Color(0xFF22242A)
        : const Color(0xFFE2E5EA);
    final surfaceInteractive = dark
        ? const Color(0xFF2C2E34)
        : const Color(0xFFD5D8DE);
    final p = clampSeedFor(seed, brightness);
    final pHsl = HSLColor.fromColor(p);
    const lightInk = Color(0xFFFFFFFF);
    const darkInk = Color(0xFF080A0D);
    final onAccent = contrastRatio(lightInk, p) >= contrastRatio(darkInk, p)
        ? lightInk
        : darkInk;
    final pHi = _gradientHighlightFor(pHsl, onAccent);
    final pDeep = _pressedAccentFor(pHsl, onAccent);
    final accentInk = _accentInkFor(p, brightness, [
      canvas,
      chrome,
      surface,
      surfaceRaised,
    ]);
    final warning = _statusForegroundFor(
      dark ? const Color(0xFFE0B040) : const Color(0xFFA66B22),
      brightness,
      [canvas, chrome, surface, surfaceRaised, surfaceInteractive],
    );
    final success = _statusForegroundFor(
      dark ? const Color(0xFF4DC8B5) : const Color(0xFF1E8C7A),
      brightness,
      [canvas, chrome, surface, surfaceRaised, surfaceInteractive],
    );
    final danger = _statusForegroundFor(
      dark ? const Color(0xFFE05A66) : const Color(0xFFC0223A),
      brightness,
      [canvas, chrome, surface, surfaceRaised, surfaceInteractive],
    );

    // User-bubble gradient: in dark mode it lives at the deep end of the
    // accent's lightness curve; in light mode it sits near white tinted
    // toward the accent so it stays readable on a light canvas.
    final Color bubbleTop;
    final Color bubbleBottom;
    final Color bubbleBorder;
    if (dark) {
      bubbleTop = pHsl
          .withLightness(0.30)
          .withSaturation((pHsl.saturation * 0.55).clamp(0.0, 1.0))
          .toColor();
      bubbleBottom = pHsl
          .withLightness(0.24)
          .withSaturation((pHsl.saturation * 0.45).clamp(0.0, 1.0))
          .toColor();
      bubbleBorder = p.withValues(alpha: 0.20);
    } else {
      bubbleTop = pHsl
          .withLightness(0.96)
          .withSaturation((pHsl.saturation * 0.30).clamp(0.0, 1.0))
          .toColor();
      bubbleBottom = pHsl
          .withLightness(0.93)
          .withSaturation((pHsl.saturation * 0.40).clamp(0.0, 1.0))
          .toColor();
      bubbleBorder = p.withValues(alpha: 0.15);
    }

    return AppChroma(
      // Surfaces
      canvas: canvas,
      chrome: chrome,
      surface: surface,
      surfaceRaised: surfaceRaised,
      surfaceInteractive: surfaceInteractive,
      // Borders
      borderSubtle: dark ? const Color(0x99474A52) : const Color(0x1F0F1118),
      borderStrong: dark ? const Color(0x80595D67) : const Color(0x330F1118),
      // Text
      textPrimary: dark ? const Color(0xFFF7F8FA) : const Color(0xFF0B0D10),
      textSecondary: dark ? const Color(0xFFB8BCC4) : const Color(0xFF3A3F47),
      textTertiary: dark ? const Color(0xFF8A8E97) : const Color(0xFF5E6268),
      textDisabled: dark ? const Color(0xFF65696F) : const Color(0xFF8A8E97),
      // Accent
      accent: p,
      accentHover: pHi,
      accentPressed: pDeep,
      accentContainer: p.withValues(alpha: 0.18),
      accentContainerStrong: p.withValues(alpha: 0.24),
      accentBorder: p.withValues(alpha: 0.45),
      accentGlow: p.withValues(alpha: 0.45),
      accentInk: accentInk,
      onAccent: onAccent,
      scrim: dark ? const Color(0xB8000000) : const Color(0x7A080A0D),
      // Bubble
      bubbleTop: bubbleTop,
      bubbleBottom: bubbleBottom,
      bubbleBorder: bubbleBorder,
      // Semantic — dark and light variants tuned for legibility on each canvas
      warning: warning,
      warningContainer: warning.withValues(alpha: 0.14),
      success: success,
      successContainer: success.withValues(alpha: 0.14),
      danger: danger,
      dangerContainer: danger.withValues(alpha: 0.14),
      // Provider tints — brand identity, not accent
      pOpenAI: dark ? const Color(0xFF3DBA8A) : const Color(0xFF1F8B5F),
      pGoogle: dark ? const Color(0xFF5A95E8) : const Color(0xFF2B6BC8),
      pRouter: dark ? const Color(0xFF3D6CE6) : const Color(0xFF1F4FBF),
      pSelf: dark ? const Color(0xFFD89A4A) : const Color(0xFFA66B22),
      // Cost tiers
      costFree: dark ? const Color(0xFF4DC8E8) : const Color(0xFF2080A8),
      costBudget: dark ? const Color(0xFF3DBA8A) : const Color(0xFF1F8B5F),
      costLow: dark ? const Color(0xFFE0B040) : const Color(0xFFB07820),
      costMid: dark ? const Color(0xFFD89A4A) : const Color(0xFFA66B22),
      costHigh: dark ? const Color(0xFFE05A66) : const Color(0xFFC0223A),
      costPremium: dark ? const Color(0xFFA968E0) : const Color(0xFF7038A8),
      costUnknown: dark ? const Color(0xFF65696F) : const Color(0xFF8A8E97),
    );
  }

  /// Clamp the seed's HSL lightness into a readable window for the given
  /// brightness. Material's [ColorScheme.primary] should use the same
  /// clamped value so built-in widgets match [accent].
  static Color clampSeedFor(Color seed, Brightness brightness) {
    final hsl = HSLColor.fromColor(seed);
    final dark = brightness == Brightness.dark;
    final low = dark ? 0.50 : 0.40;
    final high = dark ? 0.62 : 0.55;
    final clamped = hsl.lightness.clamp(low, high);
    if (clamped == hsl.lightness) return seed;
    return hsl.withLightness(clamped).toColor();
  }

  static Color _accentInkFor(
    Color accent,
    Brightness brightness,
    List<Color> surfaces,
  ) {
    final hsl = HSLColor.fromColor(accent);
    final selectedSurfaces = surfaces.map(
      (surface) => Color.alphaBlend(accent.withValues(alpha: 0.18), surface),
    );
    final supportedSurfaces = [...surfaces, ...selectedSurfaces];
    for (var step = 0; step <= 100; step++) {
      final progress = step / 100;
      final lightness = brightness == Brightness.dark
          ? hsl.lightness + ((1 - hsl.lightness) * progress)
          : hsl.lightness * (1 - progress);
      final candidate = hsl.withLightness(lightness).toColor();
      if (supportedSurfaces.every(
        (bg) => contrastRatio(candidate, bg) >= 4.5,
      )) {
        return candidate;
      }
    }
    return brightness == Brightness.dark
        ? const Color(0xFFFFFFFF)
        : const Color(0xFF080A0D);
  }

  /// Preserve a status hue while finding text ink that remains AA-readable
  /// on its own translucent container over every supported app surface.
  static Color _statusForegroundFor(
    Color base,
    Brightness brightness,
    List<Color> surfaces,
  ) {
    final hsl = HSLColor.fromColor(base);
    for (var step = 0; step <= 100; step++) {
      final progress = step / 100;
      final lightness = brightness == Brightness.dark
          ? hsl.lightness + ((1 - hsl.lightness) * progress)
          : hsl.lightness * (1 - progress);
      final candidate = hsl.withLightness(lightness).toColor();
      final readable = surfaces.every((surface) {
        final container = Color.alphaBlend(
          candidate.withValues(alpha: 0.14),
          surface,
        );
        return contrastRatio(candidate, container) >= 4.5;
      });
      if (readable) return candidate;
    }
    return brightness == Brightness.dark
        ? const Color(0xFFFFFFFF)
        : const Color(0xFF080A0D);
  }

  static Color _gradientHighlightFor(HSLColor accent, Color onAccent) {
    for (var step = 6; step >= 0; step--) {
      final candidate = accent
          .withLightness((accent.lightness + (step / 100)).clamp(0.0, 1.0))
          .toColor();
      if (contrastRatio(onAccent, candidate) >= 4.5) return candidate;
    }
    return accent.toColor();
  }

  static Color _pressedAccentFor(HSLColor accent, Color onAccent) {
    for (var step = 10; step >= 0; step--) {
      final candidate = accent
          .withLightness((accent.lightness - (step / 100)).clamp(0.0, 1.0))
          .toColor();
      if (contrastRatio(onAccent, candidate) >= 4.5) return candidate;
    }
    return accent.toColor();
  }

  /// WCAG contrast ratio for [foreground] rendered over [background].
  ///
  /// Alpha foregrounds are composited first. Backgrounds in the app token
  /// system are opaque; the white fallback merely makes this helper total for
  /// callers such as the internal token gallery.
  static double contrastRatio(Color foreground, Color background) {
    final opaqueBackground = background.a < 1
        ? Color.alphaBlend(background, const Color(0xFFFFFFFF))
        : background;
    final opaqueForeground = foreground.a < 1
        ? Color.alphaBlend(foreground, opaqueBackground)
        : foreground;
    final lighter =
        opaqueForeground.computeLuminance() >=
            opaqueBackground.computeLuminance()
        ? opaqueForeground.computeLuminance()
        : opaqueBackground.computeLuminance();
    final darker =
        opaqueForeground.computeLuminance() <
            opaqueBackground.computeLuminance()
        ? opaqueForeground.computeLuminance()
        : opaqueBackground.computeLuminance();
    return (lighter + 0.05) / (darker + 0.05);
  }

  @override
  AppChroma copyWith({
    Color? canvas,
    Color? chrome,
    Color? surface,
    Color? surfaceRaised,
    Color? surfaceInteractive,
    Color? borderSubtle,
    Color? borderStrong,
    Color? textPrimary,
    Color? textSecondary,
    Color? textTertiary,
    Color? textDisabled,
    Color? accent,
    Color? accentHover,
    Color? accentPressed,
    Color? accentContainer,
    Color? accentContainerStrong,
    Color? accentBorder,
    Color? accentGlow,
    Color? accentInk,
    Color? onAccent,
    Color? scrim,
    Color? bubbleTop,
    Color? bubbleBottom,
    Color? bubbleBorder,
    Color? warning,
    Color? warningContainer,
    Color? success,
    Color? successContainer,
    Color? danger,
    Color? dangerContainer,
    Color? pOpenAI,
    Color? pGoogle,
    Color? pRouter,
    Color? pSelf,
    Color? costFree,
    Color? costBudget,
    Color? costLow,
    Color? costMid,
    Color? costHigh,
    Color? costPremium,
    Color? costUnknown,
  }) {
    return AppChroma(
      canvas: canvas ?? this.canvas,
      chrome: chrome ?? this.chrome,
      surface: surface ?? this.surface,
      surfaceRaised: surfaceRaised ?? this.surfaceRaised,
      surfaceInteractive: surfaceInteractive ?? this.surfaceInteractive,
      borderSubtle: borderSubtle ?? this.borderSubtle,
      borderStrong: borderStrong ?? this.borderStrong,
      textPrimary: textPrimary ?? this.textPrimary,
      textSecondary: textSecondary ?? this.textSecondary,
      textTertiary: textTertiary ?? this.textTertiary,
      textDisabled: textDisabled ?? this.textDisabled,
      accent: accent ?? this.accent,
      accentHover: accentHover ?? this.accentHover,
      accentPressed: accentPressed ?? this.accentPressed,
      accentContainer: accentContainer ?? this.accentContainer,
      accentContainerStrong:
          accentContainerStrong ?? this.accentContainerStrong,
      accentBorder: accentBorder ?? this.accentBorder,
      accentGlow: accentGlow ?? this.accentGlow,
      accentInk: accentInk ?? this.accentInk,
      onAccent: onAccent ?? this.onAccent,
      scrim: scrim ?? this.scrim,
      bubbleTop: bubbleTop ?? this.bubbleTop,
      bubbleBottom: bubbleBottom ?? this.bubbleBottom,
      bubbleBorder: bubbleBorder ?? this.bubbleBorder,
      warning: warning ?? this.warning,
      warningContainer: warningContainer ?? this.warningContainer,
      success: success ?? this.success,
      successContainer: successContainer ?? this.successContainer,
      danger: danger ?? this.danger,
      dangerContainer: dangerContainer ?? this.dangerContainer,
      pOpenAI: pOpenAI ?? this.pOpenAI,
      pGoogle: pGoogle ?? this.pGoogle,
      pRouter: pRouter ?? this.pRouter,
      pSelf: pSelf ?? this.pSelf,
      costFree: costFree ?? this.costFree,
      costBudget: costBudget ?? this.costBudget,
      costLow: costLow ?? this.costLow,
      costMid: costMid ?? this.costMid,
      costHigh: costHigh ?? this.costHigh,
      costPremium: costPremium ?? this.costPremium,
      costUnknown: costUnknown ?? this.costUnknown,
    );
  }

  @override
  AppChroma lerp(ThemeExtension<AppChroma>? other, double t) {
    if (other is! AppChroma) return this;
    Color l(Color a, Color b) => Color.lerp(a, b, t)!;
    return AppChroma(
      canvas: l(canvas, other.canvas),
      chrome: l(chrome, other.chrome),
      surface: l(surface, other.surface),
      surfaceRaised: l(surfaceRaised, other.surfaceRaised),
      surfaceInteractive: l(surfaceInteractive, other.surfaceInteractive),
      borderSubtle: l(borderSubtle, other.borderSubtle),
      borderStrong: l(borderStrong, other.borderStrong),
      textPrimary: l(textPrimary, other.textPrimary),
      textSecondary: l(textSecondary, other.textSecondary),
      textTertiary: l(textTertiary, other.textTertiary),
      textDisabled: l(textDisabled, other.textDisabled),
      accent: l(accent, other.accent),
      accentHover: l(accentHover, other.accentHover),
      accentPressed: l(accentPressed, other.accentPressed),
      accentContainer: l(accentContainer, other.accentContainer),
      accentContainerStrong: l(
        accentContainerStrong,
        other.accentContainerStrong,
      ),
      accentBorder: l(accentBorder, other.accentBorder),
      accentGlow: l(accentGlow, other.accentGlow),
      accentInk: l(accentInk, other.accentInk),
      onAccent: l(onAccent, other.onAccent),
      scrim: l(scrim, other.scrim),
      bubbleTop: l(bubbleTop, other.bubbleTop),
      bubbleBottom: l(bubbleBottom, other.bubbleBottom),
      bubbleBorder: l(bubbleBorder, other.bubbleBorder),
      warning: l(warning, other.warning),
      warningContainer: l(warningContainer, other.warningContainer),
      success: l(success, other.success),
      successContainer: l(successContainer, other.successContainer),
      danger: l(danger, other.danger),
      dangerContainer: l(dangerContainer, other.dangerContainer),
      pOpenAI: l(pOpenAI, other.pOpenAI),
      pGoogle: l(pGoogle, other.pGoogle),
      pRouter: l(pRouter, other.pRouter),
      pSelf: l(pSelf, other.pSelf),
      costFree: l(costFree, other.costFree),
      costBudget: l(costBudget, other.costBudget),
      costLow: l(costLow, other.costLow),
      costMid: l(costMid, other.costMid),
      costHigh: l(costHigh, other.costHigh),
      costPremium: l(costPremium, other.costPremium),
      costUnknown: l(costUnknown, other.costUnknown),
    );
  }
}

/// Ergonomic accessor for [AppChroma] from a [BuildContext].
///
/// Use `context.chroma.surface` instead of
/// `Theme.of(context).extension<AppChroma>()?.surface`.
extension ChromaContext on BuildContext {
  AppChroma get chroma {
    final theme = Theme.of(this);
    return theme.extension<AppChroma>() ??
        AppChroma.from(
          brightness: theme.brightness,
          seed: theme.colorScheme.primary,
        );
  }
}

/// Open Rail colours and gradients resolved from the active theme and accent.
extension OpenRailChroma on AppChroma {
  /// The primary action fill.
  LinearGradient get accentGradient => LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    colors: [accentHover, accent],
  );

  /// The user message fill.
  LinearGradient get bubbleGradient => LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    colors: [bubbleTop, bubbleBottom],
  );

  /// The destructive action fill.
  LinearGradient get dangerGradient => LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    colors: [Color.lerp(textPrimary, danger, 0.86)!, danger],
  );

  /// The busy band that scans across a key field (F1, `.u-scan::after`).
  LinearGradient get keyScanGradient => LinearGradient(
    colors: [
      accentContainerStrong.withValues(alpha: 0),
      accentContainerStrong,
      accentContainerStrong.withValues(alpha: 0),
    ],
  );

  /// A translucent status colour composited over [base] or the surface.
  Color toneOver(Color tone, {double alpha = 0.14, Color? base}) =>
      Color.alphaBlend(tone.withValues(alpha: alpha), base ?? surface);

  /// A status outline.
  Color toneBorder(Color tone) => tone.withValues(alpha: 0.45);

  /// Resting open-corner outline.
  Color get openCornerBorder => borderStrong;

  /// Focused open-corner outline.
  Color get openCornerBorderHot => accentBorder;
}
