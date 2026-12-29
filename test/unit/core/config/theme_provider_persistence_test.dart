// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:flutter/services.dart';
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
  for (final failure in ['false', 'throw', 'reload']) {
    test(
      'failed $failure write restores durable mode without poisoned cache',
      () async {
        SharedPreferences.resetStatic();
        final disk = <String, Object>{'flutter.theme_mode_v3': 'light'};
        var rejectWrite = false;
        const channel = MethodChannel('plugins.flutter.io/shared_preferences');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (call) async {
              if (call.method == 'getAll') {
                if (failure == 'reload' && rejectWrite) {
                  throw PlatformException(code: 'read_failed');
                }
                return Map<String, Object>.of(disk);
              }
              if (call.method == 'setString') {
                if (rejectWrite) {
                  if (failure == 'throw') {
                    throw PlatformException(code: 'write_failed');
                  }
                  return false;
                }
                final args = call.arguments as Map;
                disk[args['key'] as String] = args['value'] as Object;
                return true;
              }
              throw StateError('Unexpected preference method');
            });
        addTearDown(
          () => TestDefaultBinaryMessengerBinding
              .instance
              .defaultBinaryMessenger
              .setMockMethodCallHandler(channel, null),
        );
        final first = ProviderContainer();
        addTearDown(first.dispose);
        first.read(themeSettingsProvider);
        await _settlePreferences();
        expect(first.read(themeSettingsProvider).mode, AppThemeMode.light);
        rejectWrite = true;
        await first
            .read(themeSettingsProvider.notifier)
            .setThemeMode(AppThemeMode.dark);
        expect(first.read(themeSettingsProvider).mode, AppThemeMode.light);
        expect(disk['flutter.theme_mode_v3'], 'light');
        rejectWrite = false;
        final second = ProviderContainer();
        addTearDown(second.dispose);
        second.read(themeSettingsProvider);
        await _settlePreferences();
        expect(second.read(themeSettingsProvider).mode, AppThemeMode.light);
        expect(
          (await SharedPreferences.getInstance()).getString('theme_mode_v3'),
          'light',
        );
      },
    );
  }

  test(
    'interrupted migration never rewrites the legacy index or marker',
    () async {
      SharedPreferences.resetStatic();
      final disk = <String, Object>{'flutter.theme_mode': 1};
      const channel = MethodChannel('plugins.flutter.io/shared_preferences');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'getAll') return Map<String, Object>.of(disk);
            expect(call.method, 'setString');
            expect((call.arguments as Map)['key'], 'flutter.theme_mode_v3');
            return false;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );
      for (var i = 0; i < 2; i++) {
        SharedPreferences.resetStatic();
        final container = ProviderContainer();
        container.read(themeSettingsProvider);
        await _settlePreferences();
        expect(container.read(themeSettingsProvider).mode, AppThemeMode.light);
        expect(disk, {'flutter.theme_mode': 1});
        container.dispose();
      }
    },
  );

  test('held older write cannot win over a newer theme selection', () async {
    SharedPreferences.resetStatic();
    final disk = <String, Object>{'flutter.theme_mode_v3': 'light'};
    final entered = Completer<void>(), release = Completer<void>();
    const channel = MethodChannel('plugins.flutter.io/shared_preferences');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'getAll') return Map<String, Object>.of(disk);
          final args = call.arguments as Map;
          if (args['value'] == 'dark') {
            entered.complete();
            await release.future;
          }
          disk[args['key'] as String] = args['value'] as Object;
          return true;
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null),
    );
    final container = ProviderContainer();
    addTearDown(container.dispose);
    container.read(themeSettingsProvider);
    await _settlePreferences();
    final notifier = container.read(themeSettingsProvider.notifier);
    final older = notifier.setThemeMode(AppThemeMode.dark);
    await entered.future;
    final newer = notifier.setThemeMode(AppThemeMode.light);
    release.complete();
    await Future.wait([older, newer]);
    expect(container.read(themeSettingsProvider).mode, AppThemeMode.light);
    expect(disk['flutter.theme_mode_v3'], 'light');
  });

  test('preference load failure is handled without an async error', () async {
    final container = ProviderContainer(
      overrides: [
        themeSettingsProvider.overrideWith(
          () => ThemeSettingsNotifier(
            preferencesLoader: () async =>
                throw StateError('Synthetic read failure'),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    container.read(themeSettingsProvider);
    await _settlePreferences();
    await container
        .read(themeSettingsProvider.notifier)
        .setThemeMode(AppThemeMode.light);
    expect(container.read(themeSettingsProvider).mode, AppThemeMode.dark);
  });

  test(
    'held initial reload cannot poison cache after newer durable selection',
    () async {
      SharedPreferences.resetStatic();
      final disk = <String, Object>{'flutter.theme_mode_v3': 'dark'};
      final entered = Completer<void>(), release = Completer<void>();
      var reads = 0;
      const channel = MethodChannel('plugins.flutter.io/shared_preferences');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'getAll') {
              final snapshot = Map<String, Object>.of(disk);
              if (++reads == 2) {
                entered.complete();
                await release.future;
              }
              return snapshot;
            }
            final args = call.arguments as Map;
            disk[args['key'] as String] = args['value'] as Object;
            return true;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.read(themeSettingsProvider);
      await entered.future;
      final newer = container
          .read(themeSettingsProvider.notifier)
          .setThemeMode(AppThemeMode.light);
      expect(container.read(themeSettingsProvider).mode, AppThemeMode.light);
      release.complete();
      await newer;
      expect(disk['flutter.theme_mode_v3'], 'light');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(container.read(themeSettingsProvider).mode, AppThemeMode.light);
      expect(
        (await SharedPreferences.getInstance()).getString('theme_mode_v3'),
        'light',
        reason: 'singleton cache must agree with successful durable selection',
      );
    },
  );
  test(
    'failed early selection rolls back to mode learned by held startup read',
    () async {
      SharedPreferences.resetStatic();
      final disk = <String, Object>{'flutter.theme_mode_v3': 'light'};
      final entered = Completer<void>(), release = Completer<void>();
      var reads = 0, rejected = false;
      const channel = MethodChannel('plugins.flutter.io/shared_preferences');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'getAll') {
              if (rejected) throw PlatformException(code: 'read_failed');
              final snapshot = Map<String, Object>.of(disk);
              if (++reads == 2) {
                entered.complete();
                await release.future;
              }
              return snapshot;
            }
            expect(call.method, 'setString');
            rejected = true;
            return false;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.read(themeSettingsProvider);
      await entered.future;
      final newer = container
          .read(themeSettingsProvider.notifier)
          .setThemeMode(AppThemeMode.dark);
      release.complete();
      await newer;
      expect(disk['flutter.theme_mode_v3'], 'light');
      expect(
        container.read(themeSettingsProvider).mode,
        AppThemeMode.light,
        reason:
            'failed write/reload must fall back to the light mode learned by initial read',
      );
    },
  );
  test(
    'backup capture boundary cannot poison cache after a newer theme write',
    () async {
      SharedPreferences.resetStatic();
      final disk = <String, Object>{'flutter.theme_mode_v3': 'light'};
      final entered = Completer<void>(), release = Completer<void>();
      var hold = false;
      const channel = MethodChannel('plugins.flutter.io/shared_preferences');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'getAll') {
              final snapshot = Map<String, Object>.of(disk);
              if (hold) {
                entered.complete();
                await release.future;
              }
              return snapshot;
            }
            final args = call.arguments as Map;
            disk[args['key'] as String] = args['value'] as Object;
            return true;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.read(themeSettingsProvider);
      await _settlePreferences();
      hold = true;
      // Same shared IO boundary used by BackupService's complete preference
      // capture; getAll is the real plugin boundary, not a mocked cache read.
      final capture = ThemePreferenceFormat.serialize(() async {
        final prefs = await SharedPreferences.getInstance();
        await prefs.reload();
        return prefs.getString('theme_mode_v3');
      });
      await entered.future;
      final newer = container
          .read(themeSettingsProvider.notifier)
          .setThemeMode(AppThemeMode.dark);
      await _settlePreferences();
      expect(disk['flutter.theme_mode_v3'], 'light');
      release.complete();
      expect(await capture, 'light');
      await newer;
      expect(disk['flutter.theme_mode_v3'], 'dark');
      expect(
        (await SharedPreferences.getInstance()).getString('theme_mode_v3'),
        'dark',
      );
      expect(container.read(themeSettingsProvider).mode, AppThemeMode.dark);
      await expectLater(
        ThemePreferenceFormat.serialize(
          () async => throw StateError('Synthetic capture failure'),
        ),
        throwsStateError,
      );
      await container
          .read(themeSettingsProvider.notifier)
          .setThemeMode(AppThemeMode.light);
      expect(disk['flutter.theme_mode_v3'], 'light');
    },
  );
}
