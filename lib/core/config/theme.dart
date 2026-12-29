// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:gpt_markdown/gpt_markdown.dart';

import 'accent_presets.dart';
import 'app_chroma.dart';
import 'elevation.dart';
import 'page_transitions.dart';
import 'platform_ui.dart';
import 'spacing.dart';
import 'typography.dart';
import '../../shared/widgets/open_rail/pixel_slider_thumb.dart';

class AppColors {
  AppColors._();

  /// Default brand seed — the design's deep navy.
  static const primary = AccentPresets.defaultSeed;
  static const secondary = Color(0xFF34A853);
  static const error = Color(0xFFEA4335);
  static const warning = Color(0xFFFBBC04);
}

class AppTheme {
  AppTheme._();

  static final _textTheme = AppTypography.buildTextTheme();

  /// Build a complete [ThemeData] from a brightness and accent seed.
  ///
  /// The seed is clamped to a readable lightness window per brightness via
  /// [AppChroma.clampSeedFor] before it's fed to both [ColorScheme.fromSeed]
  /// and the surface overrides — that way Material widgets and our redesign
  /// widgets read the same accent.
  static ThemeData _buildTheme({
    required Brightness brightness,
    required Color seed,
  }) {
    final isDesktop = PlatformUI.isDesktop;

    final clampedSeed = AppChroma.clampSeedFor(seed, brightness);
    final chroma = AppChroma.from(brightness: brightness, seed: clampedSeed);

    final baseScheme = ColorScheme.fromSeed(
      seedColor: clampedSeed,
      brightness: brightness,
      error: AppColors.error,
    );
    final colorScheme = brightness == Brightness.dark
        ? _enhancedDarkColorScheme(baseScheme, chroma)
        : _enhancedLightColorScheme(baseScheme, chroma);

    return ThemeData(
      useMaterial3: true,
      brightness: brightness,
      colorScheme: colorScheme,
      fontFamily: AppTypography.fontFamily,
      fontFamilyFallback: AppTypography.emojiFallback,
      textTheme: _textTheme,
      visualDensity: PlatformUI.visualDensity,

      // Transparent so route-owned AppCanvas surfaces remain authoritative.
      scaffoldBackgroundColor: Colors.transparent,

      // Theme extensions — our central chroma + GptMarkdown link styling.
      extensions: [
        chroma,
        GptMarkdownThemeData(
          brightness: brightness,
          linkColor: chroma.accentInk,
          linkHoverColor: chroma.accentInk.withValues(alpha: 0.7),
        ),
      ],

      // AppBar defaults transparent; page frames opt into semantic chrome.
      appBarTheme: AppBarTheme(
        centerTitle: PlatformUI.centerAppBarTitle,
        elevation: 0,
        scrolledUnderElevation: 0,
        toolbarHeight: PlatformUI.appBarHeight,
        backgroundColor: Colors.transparent,
        surfaceTintColor: Colors.transparent,
      ),

      // Grouped content stays flat so borders carry the hierarchy.
      cardTheme: CardThemeData(
        color: chroma.surface,
        elevation: AppElevation.flat,
        shape: RoundedRectangleBorder(
          borderRadius: AppRadius.rM,
          side: BorderSide(color: chroma.borderSubtle),
        ),
        surfaceTintColor: Colors.transparent,
      ),

      inputDecorationTheme: InputDecorationTheme(
        // Fields with their own chrome must opt out of all four state borders.
        filled: true,
        fillColor: chroma.surfaceRaised,
        border: OutlineInputBorder(
          borderRadius: AppRadius.rS,
          borderSide: BorderSide(color: chroma.borderSubtle),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: AppRadius.rS,
          borderSide: BorderSide(color: chroma.borderSubtle),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: AppRadius.rS,
          borderSide: BorderSide(color: chroma.accent),
        ),
        errorBorder: OutlineInputBorder(
          borderRadius: AppRadius.rS,
          borderSide: BorderSide(color: chroma.danger),
        ),
        focusedErrorBorder: OutlineInputBorder(
          borderRadius: AppRadius.rS,
          borderSide: BorderSide(color: chroma.danger),
        ),
        labelStyle: AppTypography.controlValue.copyWith(
          color: chroma.textTertiary,
        ),
        hintStyle: AppTypography.chatBody.copyWith(color: chroma.textDisabled),
        contentPadding: const EdgeInsets.all(AppSpacing.m),
        isDense: isDesktop,
      ),

      // FAB: platform-aware corners
      floatingActionButtonTheme: FloatingActionButtonThemeData(
        shape: RoundedRectangleBorder(borderRadius: PlatformUI.fabBorderRadius),
        elevation: AppElevation.floating,
      ),

      filledButtonTheme: FilledButtonThemeData(
        style: _primaryButtonStyle(chroma),
      ),
      elevatedButtonTheme: ElevatedButtonThemeData(
        style: _primaryButtonStyle(chroma),
      ),

      // Outlined buttons
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: ButtonStyle(
          minimumSize: const WidgetStatePropertyAll(
            Size(0, AppLayout.hitTarget),
          ),
          padding: const WidgetStatePropertyAll(
            EdgeInsets.symmetric(horizontal: 18),
          ),
          backgroundColor: WidgetStateProperty.resolveWith(
            (states) => states.contains(WidgetState.disabled)
                ? Colors.transparent
                : chroma.surfaceRaised,
          ),
          foregroundColor: WidgetStateProperty.resolveWith(
            (states) => states.contains(WidgetState.disabled)
                ? chroma.textDisabled
                : chroma.textPrimary,
          ),
          side: WidgetStateProperty.resolveWith(
            (states) => BorderSide(
              color: states.contains(WidgetState.disabled)
                  ? chroma.borderSubtle
                  : chroma.borderStrong,
            ),
          ),
          shape: WidgetStatePropertyAll(
            RoundedRectangleBorder(borderRadius: AppRadius.rS),
          ),
          textStyle: const WidgetStatePropertyAll(AppTypography.rowTitle),
        ),
      ),

      // Text buttons
      textButtonTheme: TextButtonThemeData(
        style: ButtonStyle(
          minimumSize: const WidgetStatePropertyAll(
            Size(0, AppLayout.hitTarget),
          ),
          foregroundColor: WidgetStateProperty.resolveWith(
            (states) => states.contains(WidgetState.disabled)
                ? chroma.textDisabled
                : states.contains(WidgetState.hovered)
                ? chroma.textPrimary
                : chroma.textSecondary,
          ),
          backgroundColor: WidgetStateProperty.resolveWith(
            (states) => states.contains(WidgetState.hovered)
                ? chroma.surfaceRaised
                : Colors.transparent,
          ),
          shape: WidgetStatePropertyAll(
            RoundedRectangleBorder(borderRadius: AppRadius.rS),
          ),
        ),
      ),

      iconButtonTheme: IconButtonThemeData(
        style: ButtonStyle(
          foregroundColor: WidgetStateProperty.resolveWith(
            (states) => states.contains(WidgetState.disabled)
                ? chroma.textDisabled
                : states.contains(WidgetState.hovered)
                ? chroma.textPrimary
                : null,
          ),
          backgroundColor: WidgetStateProperty.resolveWith(
            (states) =>
                states.contains(WidgetState.hovered) ? chroma.surface : null,
          ),
          side: WidgetStateProperty.resolveWith(
            (states) => states.contains(WidgetState.hovered)
                ? BorderSide(color: chroma.borderSubtle)
                : null,
          ),
          shape: const WidgetStatePropertyAll(
            RoundedRectangleBorder(
              borderRadius: BorderRadius.all(Radius.circular(AppRadius.button)),
            ),
          ),
        ),
      ),

      // Dialogs: platform-aware corners
      dialogTheme: DialogThemeData(
        backgroundColor: chroma.surface,
        surfaceTintColor: Colors.transparent,
        elevation: AppElevation.dialog,
        shape: RoundedRectangleBorder(
          borderRadius: AppRadius.rL,
          side: BorderSide(color: chroma.borderSubtle),
        ),
      ),

      checkboxTheme: CheckboxThemeData(
        side: BorderSide(color: chroma.borderStrong, width: 1.5),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.badge),
        ),
        fillColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.disabled)
              ? chroma.textDisabled
              : states.contains(WidgetState.selected)
              ? chroma.accent
              : Colors.transparent,
        ),
        checkColor: WidgetStatePropertyAll(chroma.onAccent),
      ),
      radioTheme: RadioThemeData(
        fillColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.disabled)
              ? chroma.textDisabled
              : states.contains(WidgetState.selected)
              ? chroma.accent
              : chroma.borderStrong,
        ),
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected)
              ? chroma.accent
              : chroma.textTertiary,
        ),
        trackColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected)
              ? chroma.accentContainer
              : chroma.surfaceRaised,
        ),
        trackOutlineColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected)
              ? chroma.accentBorder
              : chroma.borderSubtle,
        ),
      ),
      sliderTheme: SliderThemeData(
        trackHeight: 4,
        activeTrackColor: chroma.accent,
        inactiveTrackColor: chroma.surfaceRaised,
        thumbColor: chroma.accent,
        thumbShape: PixelSliderThumbShape(ringColor: chroma.accentContainer),
      ),

      // Segmented navigation (Assistant hub and future compact tab bars).
      segmentedButtonTheme: SegmentedButtonThemeData(
        style: ButtonStyle(
          backgroundColor: WidgetStateProperty.resolveWith(
            (states) => states.contains(WidgetState.selected)
                ? chroma.accentContainer
                : chroma.surface,
          ),
          foregroundColor: WidgetStateProperty.resolveWith(
            (states) => states.contains(WidgetState.selected)
                ? chroma.accentInk
                : chroma.textSecondary,
          ),
          side: WidgetStateProperty.resolveWith(
            (states) => BorderSide(
              color: states.contains(WidgetState.selected)
                  ? chroma.accentBorder
                  : chroma.borderSubtle,
            ),
          ),
          shape: WidgetStatePropertyAll(
            RoundedRectangleBorder(borderRadius: AppRadius.rM),
          ),
          textStyle: const WidgetStatePropertyAll(AppTypography.compactLabel),
          padding: const WidgetStatePropertyAll(
            EdgeInsets.symmetric(horizontal: AppSpacing.m),
          ),
        ),
      ),

      // Bottom sheets
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: chroma.surface,
        surfaceTintColor: Colors.transparent,
        dragHandleColor: chroma.borderStrong,
        dragHandleSize: const Size(36, 4),
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(
            top: Radius.circular(AppRadius.xl),
          ),
        ),
      ),

      popupMenuTheme: PopupMenuThemeData(
        color: chroma.surface,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: AppRadius.rM,
          side: BorderSide(color: chroma.borderStrong),
        ),
      ),
      menuTheme: MenuThemeData(
        style: MenuStyle(
          backgroundColor: WidgetStatePropertyAll(chroma.surface),
          shape: WidgetStatePropertyAll(
            RoundedRectangleBorder(
              borderRadius: AppRadius.rM,
              side: BorderSide(color: chroma.borderStrong),
            ),
          ),
        ),
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        insetPadding: const EdgeInsets.fromLTRB(
          AppSpacing.l,
          0,
          AppSpacing.l,
          AppLayout.toastBottom,
        ),
        backgroundColor: chroma.surface,
        actionTextColor: chroma.accentInk,
        disabledActionTextColor: chroma.textDisabled,
        contentTextStyle: AppTypography.chatBody.copyWith(
          color: chroma.textPrimary,
        ),
        shape: RoundedRectangleBorder(
          borderRadius: AppRadius.rS,
          side: BorderSide(color: chroma.textPrimary.withValues(alpha: .45)),
        ),
      ),
      progressIndicatorTheme: ProgressIndicatorThemeData(
        color: chroma.accent,
        linearTrackColor: chroma.surfaceRaised,
        circularTrackColor: chroma.surfaceRaised,
      ),
      textSelectionTheme: TextSelectionThemeData(
        cursorColor: chroma.accent,
        selectionColor: chroma.accentContainerStrong,
        selectionHandleColor: chroma.accent,
      ),

      // List tiles: denser on desktop, click cursor for desktop
      listTileTheme: ListTileThemeData(
        dense: isDesktop,
        visualDensity: PlatformUI.visualDensity,
        contentPadding: PlatformUI.listTilePadding,
        shape: RoundedRectangleBorder(borderRadius: AppRadius.rS),
        mouseCursor: isDesktop
            ? WidgetStateProperty.all(SystemMouseCursors.click)
            : null,
      ),

      // Chips
      chipTheme: ChipThemeData(
        shape: RoundedRectangleBorder(borderRadius: AppRadius.rPill),
        backgroundColor: chroma.surface,
        selectedColor: chroma.accentContainer,
        secondaryLabelStyle: AppTypography.compactLabel.copyWith(
          color: chroma.accentInk,
        ),
        side: BorderSide(color: chroma.borderSubtle),
      ),
      tabBarTheme: TabBarThemeData(
        indicatorColor: chroma.accent,
        labelColor: chroma.accentInk,
        unselectedLabelColor: chroma.textSecondary,
        dividerColor: chroma.borderSubtle,
      ),

      // Dividers: more subtle on Windows
      dividerTheme: DividerThemeData(
        color: chroma.borderSubtle,
        thickness: 1,
        space: AppSpacing.l,
      ),

      // Scrollbar: always visible on desktop
      scrollbarTheme: ScrollbarThemeData(
        thumbColor: WidgetStatePropertyAll(chroma.borderStrong),
        thumbVisibility: WidgetStateProperty.all(isDesktop),
        thickness: WidgetStateProperty.all(isDesktop ? 8 : 4),
        radius: Radius.circular(PlatformUI.radiusSmall),
      ),

      // Tooltip
      tooltipTheme: TooltipThemeData(
        decoration: BoxDecoration(
          color: brightness == Brightness.dark
              ? chroma.surfaceRaised
              : chroma.textPrimary,
          borderRadius: BorderRadius.circular(PlatformUI.radiusSmall),
        ),
        textStyle: TextStyle(
          fontFamilyFallback: AppTypography.emojiFallback,
          color: brightness == Brightness.dark
              ? chroma.textPrimary
              : chroma.canvas,
          fontSize: 12,
        ),
        waitDuration: isDesktop
            ? const Duration(milliseconds: 500)
            : const Duration(milliseconds: 1500),
      ),

      // Drawer: explicit background (scaffold is transparent)
      drawerTheme: DrawerThemeData(
        shape: PlatformUI.isWindows
            ? const RoundedRectangleBorder() // Sharp corners on Windows
            : null, // Default rounded on other platforms
        backgroundColor: chroma.chrome,
      ),

      // Page transitions: custom fade-through on mobile, instant on desktop
      pageTransitionsTheme: const PageTransitionsTheme(
        builders: {
          TargetPlatform.android: AppPageTransitionsBuilder(),
          TargetPlatform.iOS: AppPageTransitionsBuilder(),
          TargetPlatform.windows: AppPageTransitionsBuilder(),
          TargetPlatform.macOS: AppPageTransitionsBuilder(),
          TargetPlatform.linux: AppPageTransitionsBuilder(),
        },
      ),
    );
  }

  /// Default light theme using the design's navy seed.
  static final light = _buildTheme(
    brightness: Brightness.light,
    seed: AppColors.primary,
  );

  /// Default dark theme using the design's navy seed.
  static final dark = _buildTheme(
    brightness: Brightness.dark,
    seed: AppColors.primary,
  );

  /// Override the default light theme.
  static ThemeData buildLight() =>
      _buildTheme(brightness: Brightness.light, seed: AppColors.primary);

  /// Override the default dark theme.
  static ThemeData buildDark() =>
      _buildTheme(brightness: Brightness.dark, seed: AppColors.primary);

  /// Build a theme from a custom seed color.
  static ThemeData fromSeed(Color seedColor, Brightness brightness) =>
      _buildTheme(brightness: brightness, seed: seedColor);

  /// Override Material's auto-generated dark surfaces with the semantic
  /// charcoal ramp so built-in widgets (Drawer, BottomSheet, Dialog, Card)
  /// match the semantic chroma surface ramp exactly.
  static ColorScheme _enhancedDarkColorScheme(
    ColorScheme base,
    AppChroma chroma,
  ) {
    return base.copyWith(
      primary: chroma.accent,
      onPrimary: chroma.onAccent,
      surface: chroma.canvas,
      surfaceContainerLowest: chroma.canvas,
      surfaceContainerLow: chroma.chrome,
      surfaceContainer: chroma.surface,
      surfaceContainerHigh: chroma.surfaceRaised,
      surfaceContainerHighest: chroma.surfaceInteractive,
      onSurface: chroma.textPrimary,
      onSurfaceVariant: chroma.textSecondary,
      outline: chroma.borderSubtle,
      outlineVariant: chroma.borderStrong,
    );
  }

  /// Light-mode mirror of [_enhancedDarkColorScheme]. Maps the semantic
  /// light ramp onto Material's surface tokens so built-in widgets stay in
  /// step with the rest of the UI.
  static ColorScheme _enhancedLightColorScheme(
    ColorScheme base,
    AppChroma chroma,
  ) {
    return base.copyWith(
      primary: chroma.accent,
      onPrimary: chroma.onAccent,
      surface: chroma.canvas,
      surfaceContainerLowest: chroma.canvas,
      surfaceContainerLow: chroma.chrome,
      surfaceContainer: chroma.surface,
      surfaceContainerHigh: chroma.surfaceRaised,
      surfaceContainerHighest: chroma.surfaceInteractive,
      onSurface: chroma.textPrimary,
      onSurfaceVariant: chroma.textSecondary,
      outline: chroma.borderSubtle,
      outlineVariant: chroma.borderStrong,
    );
  }
}

/// Shared button styles for actions whose meaning changes the fill colour.
abstract final class AppButtonStyles {
  /// Red gradient for an irreversible action.
  static ButtonStyle danger(AppChroma chroma) =>
      _gradientButtonStyle(chroma, chroma.dangerGradient, chroma.canvas);
}

ButtonStyle _primaryButtonStyle(AppChroma chroma) =>
    _gradientButtonStyle(chroma, chroma.accentGradient, chroma.onAccent);

ButtonStyle _gradientButtonStyle(
  AppChroma chroma,
  Gradient gradient,
  Color ink,
) => ButtonStyle(
  minimumSize: const WidgetStatePropertyAll(Size(0, AppLayout.hitTarget)),
  padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 18)),
  foregroundColor: WidgetStatePropertyAll(ink),
  backgroundColor: const WidgetStatePropertyAll(Colors.transparent),
  overlayColor: const WidgetStatePropertyAll(Colors.transparent),
  elevation: const WidgetStatePropertyAll(0),
  shape: WidgetStatePropertyAll(
    RoundedRectangleBorder(borderRadius: AppRadius.rS),
  ),
  textStyle: const WidgetStatePropertyAll(AppTypography.rowTitle),
  backgroundBuilder: (context, states, child) => Opacity(
    opacity: states.contains(WidgetState.disabled) ? .5 : 1,
    child: DecoratedBox(
      decoration: BoxDecoration(gradient: gradient, borderRadius: AppRadius.rS),
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: AppRadius.rS,
          color: states.contains(WidgetState.pressed)
              ? ink.withValues(alpha: .12)
              : states.contains(WidgetState.hovered)
              ? ink.withValues(alpha: .08)
              : Colors.transparent,
          border: states.contains(WidgetState.focused)
              ? Border.all(color: chroma.accentBorder, width: 2)
              : null,
        ),
        child: child,
      ),
    ),
  ),
);
