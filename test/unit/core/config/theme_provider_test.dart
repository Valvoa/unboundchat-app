// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/config/theme_provider.dart';
import 'package:unboundchat/core/config/theme_preference_format.dart';

Future<void> _settlePreferences() async {
  await Future<void>.delayed(Duration.zero);
  await Future<void>.delayed(Duration.zero);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('system keeps legacy indices and follows platform brightness', () {
    expect(AppThemeMode.light.index, 0);
    expect(AppThemeMode.dark.index, 1);
    expect(AppThemeMode.system.index, 2);
    for (final mode in ['light', 'dark', 'system']) {
      expect(ThemePreferenceFormat.read(mode, null, null), mode);
      expect(
        ThemePreferenceFormat.fromBackup({ThemePreferenceFormat.key: mode}),
        mode,
      );
    }
    expect(ThemePreferenceFormat.read(null, 1, null), 'light');
    expect(ThemePreferenceFormat.read(null, 0, true), 'light');
    expect(ThemePreferenceFormat.read(null, 1, true), 'dark');
    const settings = ThemeSettings(mode: AppThemeMode.system);
    expect(settings.themeMode, ThemeMode.system);
    expect(settings.resolveBrightness(Brightness.light), Brightness.light);
    expect(settings.resolveBrightness(Brightness.dark), Brightness.dark);
    expect(settings.titleBarIsDark(Brightness.light), isFalse);
    expect(settings.titleBarIsDark(Brightness.dark), isTrue);
  });

  test('portable System carrier follows the resolved platform brightness', () {
    for (final brightness in Brightness.values) {
      final backup = ThemePreferenceFormat.toBackup('system', brightness);
      expect(backup, {
        'theme_mode_v3': brightness == Brightness.dark ? 'dark' : 'light',
        'theme_mode': 2,
        'theme_mode_migrated_v2': true,
      });
      expect(ThemePreferenceFormat.fromBackup(backup), 'system');
    }
    expect(
      ThemePreferenceFormat.fromBackup({
        'theme_mode_v3': 'light',
        'theme_mode': 2,
        'theme_mode_migrated_v2': false,
      }),
      'light',
    );
    expect(
      () => ThemePreferenceFormat.fromBackup({
        'theme_mode_v3': 'unsupported',
        'theme_mode': 2,
        'theme_mode_migrated_v2': true,
      }),
      throwsFormatException,
    );
  });

  test('app theme wiring follows System only and skips its theme tween', () {
    for (final mode in AppThemeMode.values) {
      final settings = ThemeSettings(mode: mode);
      expect(settings.followSystem, mode == AppThemeMode.system);
      expect(
        settings.animationDuration(capturing: false),
        mode == AppThemeMode.system
            ? Duration.zero
            : const Duration(milliseconds: 200),
      );
      expect(settings.animationDuration(capturing: true), Duration.zero);
      expect(
        settings.titleBarIsDark(Brightness.light),
        mode == AppThemeMode.dark,
      );
      expect(
        settings.titleBarIsDark(Brightness.dark),
        mode != AppThemeMode.light,
      );
    }
  });

  test('system preference survives notifier recreation', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final first = ProviderContainer();
    addTearDown(first.dispose);
    first.read(themeSettingsProvider);
    await _settlePreferences();
    await first
        .read(themeSettingsProvider.notifier)
        .setThemeMode(AppThemeMode.system);
    expect(
      (await SharedPreferences.getInstance()).getString('theme_mode_v3'),
      'system',
    );

    final second = ProviderContainer();
    addTearDown(second.dispose);
    second.read(themeSettingsProvider);
    await _settlePreferences();
    expect(second.read(themeSettingsProvider).mode, AppThemeMode.system);
  });

  test(
    'first dark selection from fresh preferences survives recreation',
    () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final first = ProviderContainer();
      addTearDown(first.dispose);
      first.read(themeSettingsProvider);
      await _settlePreferences();

      await first
          .read(themeSettingsProvider.notifier)
          .setThemeMode(AppThemeMode.dark);

      final second = ProviderContainer();
      addTearDown(second.dispose);
      second.read(themeSettingsProvider);
      await _settlePreferences();
      expect(second.read(themeSettingsProvider).mode, AppThemeMode.dark);
    },
  );

  test(
    'migration leaves the legacy pair intact and writes a tagged mode',
    () async {
      SharedPreferences.setMockInitialValues({'theme_mode': 1});
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.read(themeSettingsProvider);
      await _settlePreferences();
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getInt('theme_mode'), 1);
      expect(prefs.getBool('theme_mode_migrated_v2'), isNull);
      expect(prefs.getString('theme_mode_v3'), 'light');
    },
  );

  test('legacy indices retain their established migration meanings', () async {
    for (final entry in <int, AppThemeMode>{
      0: AppThemeMode.dark,
      1: AppThemeMode.light,
      2: AppThemeMode.dark,
    }.entries) {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'theme_mode': entry.key,
      });
      final container = ProviderContainer();
      container.read(themeSettingsProvider);
      await _settlePreferences();
      expect(container.read(themeSettingsProvider).mode, entry.value);
      container.dispose();
    }
  });

  test('late initial load cannot overwrite a newer selection', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'theme_mode': AppThemeMode.light.index,
      'theme_mode_migrated_v2': true,
    });
    final container = ProviderContainer();
    addTearDown(container.dispose);
    container.read(themeSettingsProvider);

    await container
        .read(themeSettingsProvider.notifier)
        .setThemeMode(AppThemeMode.dark);
    await _settlePreferences();

    expect(container.read(themeSettingsProvider).mode, AppThemeMode.dark);
  });

  test('early mode selection still loads unrelated persisted fields', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'theme_mode': AppThemeMode.light.index,
      'theme_mode_migrated_v2': true,
      'theme_seed_color': 0xFF123456,
      'theme_use_dynamic_color': false,
    });
    final preferences = await SharedPreferences.getInstance();
    final load = Completer<SharedPreferences>();
    final container = ProviderContainer(
      overrides: [
        themeSettingsProvider.overrideWith(
          () => ThemeSettingsNotifier(preferencesLoader: () => load.future),
        ),
      ],
    );
    addTearDown(container.dispose);
    container.read(themeSettingsProvider);

    final selection = container
        .read(themeSettingsProvider.notifier)
        .setThemeMode(AppThemeMode.dark);
    load.complete(preferences);
    await selection;
    await _settlePreferences();

    expect(container.read(themeSettingsProvider).mode, AppThemeMode.dark);
    expect(
      container.read(themeSettingsProvider).seedColor,
      const Color(0xFF123456),
    );
    expect(container.read(themeSettingsProvider).useDynamicColor, isFalse);
  });

  test('early accent settings do not block persisted mode loading', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'theme_mode': AppThemeMode.light.index,
      'theme_mode_migrated_v2': true,
      'theme_seed_color': 0xFF123456,
      'theme_use_dynamic_color': true,
    });
    final preferences = await SharedPreferences.getInstance();
    final load = Completer<SharedPreferences>();
    final container = ProviderContainer(
      overrides: [
        themeSettingsProvider.overrideWith(
          () => ThemeSettingsNotifier(preferencesLoader: () => load.future),
        ),
      ],
    );
    addTearDown(container.dispose);
    container.read(themeSettingsProvider);

    final notifier = container.read(themeSettingsProvider.notifier);
    final seedSelection = notifier.setSeedColor(const Color(0xFFABCDEF));
    final dynamicSelection = notifier.setUseDynamicColor(false);
    load.complete(preferences);
    await Future.wait([seedSelection, dynamicSelection]);
    await _settlePreferences();

    final state = container.read(themeSettingsProvider);
    expect(state.mode, AppThemeMode.light);
    expect(state.seedColor, const Color(0xFFABCDEF));
    expect(state.useDynamicColor, isFalse);
  });
}
