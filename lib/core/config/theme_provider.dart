// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../services/logging/app_logger.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_fields.dart';
import '../../services/window/window_state_service.dart';
import 'accent_presets.dart';
import 'theme.dart';
import 'theme_preference_format.dart';

/// Available theme modes. Keep legacy enum indices stable.
enum AppThemeMode {
  light('Light', 'Always use light theme'),
  dark('Dark', 'Always use dark theme'),
  system('System', 'Match device theme');

  final String displayName;
  final String description;
  const AppThemeMode(this.displayName, this.description);
}

/// Theme settings state
class ThemeSettings {
  final AppThemeMode mode;
  final Color? seedColor;
  final bool useDynamicColor;

  const ThemeSettings({
    this.mode = AppThemeMode.dark,
    this.seedColor,
    this.useDynamicColor = true,
  });

  ThemeSettings copyWith({
    AppThemeMode? mode,
    Color? seedColor,
    bool? useDynamicColor,
  }) {
    return ThemeSettings(
      mode: mode ?? this.mode,
      seedColor: seedColor ?? this.seedColor,
      useDynamicColor: useDynamicColor ?? this.useDynamicColor,
    );
  }

  ThemeMode get themeMode {
    switch (mode) {
      case AppThemeMode.light:
        return ThemeMode.light;
      case AppThemeMode.dark:
        return ThemeMode.dark;
      case AppThemeMode.system:
        return ThemeMode.system;
    }
  }

  /// Whether the app should reveal a platform brightness change.
  bool get followSystem => mode == AppThemeMode.system;

  /// System changes are revealed from the previous frame, without a theme
  /// tween. Explicit choices keep Flutter's normal theme transition.
  Duration animationDuration({required bool capturing}) =>
      capturing || followSystem
      ? Duration.zero
      : const Duration(milliseconds: 200);

  Brightness resolveBrightness(Brightness platformBrightness) => switch (mode) {
    AppThemeMode.light => Brightness.light,
    AppThemeMode.dark => Brightness.dark,
    AppThemeMode.system => platformBrightness,
  };

  bool titleBarIsDark(Brightness platformBrightness) =>
      resolveBrightness(platformBrightness) == Brightness.dark;
}

/// Notifier for theme settings
class ThemeSettingsNotifier extends Notifier<ThemeSettings> {
  ThemeSettingsNotifier({
    Future<SharedPreferences> Function()? preferencesLoader,
  }) : _preferencesLoader = preferencesLoader ?? SharedPreferences.getInstance;

  final Future<SharedPreferences> Function() _preferencesLoader;
  AppThemeMode _persistedMode = AppThemeMode.dark;
  static const _seedColorKey = 'theme_seed_color';
  static const _useDynamicColorKey = 'theme_use_dynamic_color';
  int _modeRevision = 0;
  int _seedColorRevision = 0;
  int _dynamicColorRevision = 0;

  @override
  ThemeSettings build() {
    _loadSettings();
    return const ThemeSettings();
  }

  Future<void> _loadSettings() async {
    try {
      await _readSettings();
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.settingsPersistFailed,
        fields: {'phase': LogValue.token('theme_load')},
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  AppThemeMode _readMode(SharedPreferences prefs) => AppThemeMode.values.byName(
    ThemePreferenceFormat.read(
      prefs.get(ThemePreferenceFormat.key),
      prefs.get(ThemePreferenceFormat.legacyKey),
      prefs.get(ThemePreferenceFormat.legacyMarker),
    ),
  );

  Future<void> _readSettings() async {
    final modeRevision = _modeRevision;
    final seedColorRevision = _seedColorRevision;
    final dynamicColorRevision = _dynamicColorRevision;
    final prefs = await _preferencesLoader();
    // A rejected plugin write can leave its optimistic singleton cache dirty.
    // Serialize reload too: an older getAll response must not replace the cache
    // after a newer theme write has already completed.
    AppThemeMode? loadedMode;
    final read = ThemePreferenceFormat.serialize(() async {
      try {
        await prefs.reload();
        loadedMode = _readMode(prefs);
        _persistedMode = loadedMode!;
      } catch (error, stackTrace) {
        AppLogger.instance.event(
          LogEvents.settingsPersistFailed,
          fields: {'phase': LogValue.token('theme_load')},
          error: error,
          stackTrace: stackTrace,
        );
      }
    });
    await read;
    if (loadedMode == null || !ref.mounted) return;
    final seedColorValue = prefs.getInt(_seedColorKey);
    final loadedSeedColor = seedColorValue != null
        ? Color.fromARGB(
            (seedColorValue >> 24) & 0xFF,
            (seedColorValue >> 16) & 0xFF,
            (seedColorValue >> 8) & 0xFF,
            seedColorValue & 0xFF,
          )
        : null;
    final loadedUseDynamicColor = prefs.getBool(_useDynamicColorKey) ?? true;
    if (modeRevision == _modeRevision) {
      if (prefs.get(ThemePreferenceFormat.key) == null) {
        await _persistMode(prefs, loadedMode!, modeRevision);
      }
    }
    if (!ref.mounted) return;
    final current = state;
    state = ThemeSettings(
      mode: modeRevision == _modeRevision ? loadedMode! : current.mode,
      seedColor: seedColorRevision == _seedColorRevision
          ? loadedSeedColor
          : current.seedColor,
      useDynamicColor: dynamicColorRevision == _dynamicColorRevision
          ? loadedUseDynamicColor
          : current.useDynamicColor,
    );

    // Sync Windows title bar with the field-wise newest settings.
    if (Platform.isWindows) {
      WindowStateService.setTitleBarDarkMode(
        state.titleBarIsDark(
          WidgetsBinding.instance.platformDispatcher.platformBrightness,
        ),
      );
      WindowStateService.setTitleBarColor(state.seedColor ?? AppColors.primary);
    }
  }

  Future<void> _persistMode(
    SharedPreferences prefs,
    AppThemeMode mode,
    int revision,
  ) {
    final write = ThemePreferenceFormat.serialize(() async {
      if (!ref.mounted || revision != _modeRevision) return;
      try {
        if (!await prefs.setString(ThemePreferenceFormat.key, mode.name)) {
          throw StateError('Theme preference write rejected');
        }
        _persistedMode = mode;
      } catch (error, stackTrace) {
        AppLogger.instance.event(
          LogEvents.settingsPersistFailed,
          fields: {'phase': LogValue.token('theme_write')},
          error: error,
          stackTrace: stackTrace,
        );
        try {
          await prefs.reload();
          _persistedMode = _readMode(prefs);
        } catch (reloadError, reloadStack) {
          AppLogger.instance.event(
            LogEvents.settingsPersistFailed,
            fields: {'phase': LogValue.token('theme_cache_reload')},
            error: reloadError,
            stackTrace: reloadStack,
          );
        }
        if (ref.mounted && revision == _modeRevision) {
          state = state.copyWith(mode: _persistedMode);
        }
      }
    });
    return write;
  }

  Future<void> setThemeMode(AppThemeMode mode) async {
    final revision = ++_modeRevision;
    state = state.copyWith(mode: mode);
    try {
      final prefs = await _preferencesLoader();
      await _persistMode(prefs, mode, revision);
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.settingsPersistFailed,
        fields: {'phase': LogValue.token('theme_preferences_load')},
        error: error,
        stackTrace: stackTrace,
      );
      if (ref.mounted && revision == _modeRevision) {
        state = state.copyWith(mode: _persistedMode);
      }
    }
    if (ref.mounted && Platform.isWindows) {
      WindowStateService.setTitleBarDarkMode(
        state.titleBarIsDark(
          WidgetsBinding.instance.platformDispatcher.platformBrightness,
        ),
      );
    }
  }

  Future<void> setSeedColor(Color? color) async {
    _seedColorRevision++;
    state = ThemeSettings(
      mode: state.mode,
      seedColor: color,
      useDynamicColor: state.useDynamicColor,
    );
    final prefs = await _preferencesLoader();
    if (color != null) {
      // Store ARGB as int - convert doubles (0.0-1.0) to integers (0-255)
      final a = (color.a * 255.0).round().clamp(0, 255);
      final r = (color.r * 255.0).round().clamp(0, 255);
      final g = (color.g * 255.0).round().clamp(0, 255);
      final b = (color.b * 255.0).round().clamp(0, 255);
      final colorValue = (a << 24) | (r << 16) | (g << 8) | b;
      await prefs.setInt(_seedColorKey, colorValue);
    } else {
      await prefs.remove(_seedColorKey);
    }

    // Update Windows title bar accent color
    if (Platform.isWindows) {
      WindowStateService.setTitleBarColor(color ?? AppColors.primary);
    }
  }

  Future<void> setUseDynamicColor(bool useDynamicColor) async {
    _dynamicColorRevision++;
    state = state.copyWith(useDynamicColor: useDynamicColor);
    final prefs = await _preferencesLoader();
    await prefs.setBool(_useDynamicColorKey, useDynamicColor);
  }
}

/// Provider for theme settings
final themeSettingsProvider =
    NotifierProvider<ThemeSettingsNotifier, ThemeSettings>(
      ThemeSettingsNotifier.new,
    );

/// Session-only accent override used by temporary visual effects.
final transientAccentProvider =
    NotifierProvider<TransientAccentNotifier, Color?>(
      TransientAccentNotifier.new,
    );

/// Session-only accent selected by temporary visual effects.
class TransientAccentNotifier extends Notifier<Color?> {
  @override
  Color? build() => null;

  // Preserve the public StateProvider read/write contract for existing callers.
  @override
  Color? get state => super.state;

  @override
  set state(Color? value) => super.state = value;

  @override
  bool updateShouldNotify(Color? previous, Color? next) =>
      !identical(previous, next);
}

/// Named color preset for theme selection.
typedef ColorPreset = AccentPreset;

/// Preset accent colors for theme selection.
///
/// Delegates to [AccentPresets.all] — the curated 8-color palette tuned
/// for both light and dark mode under the semantic accent algorithm.
class ThemeColors {
  static List<ColorPreset> get presets => AccentPresets.all;
}
