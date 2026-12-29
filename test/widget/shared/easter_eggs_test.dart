// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/theme_provider.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';
import 'package:unboundchat/shared/providers/easter_eggs_provider.dart';
import 'package:unboundchat/shared/widgets/open_rail/animated_ub_logo.dart';
import 'package:unboundchat/shared/widgets/open_rail/pixel_fx_host.dart';

import '../../helpers/test_app.dart';

void main() {
  test('pull counts touch overscroll and short wheel bursts', () {
    final pull = EggPullTracker();
    expect(pull.touchOverscroll(-60), isFalse);
    expect(pull.touchOverscroll(-50), isTrue);
    expect(pull.touchOverscroll(-109), isFalse);
    pull.touchEnded();
    expect(pull.touchOverscroll(-1), isFalse);

    final now = DateTime(2026, 9, 28);
    expect(pull.wheelScroll(-500, now), isFalse);
    expect(
      pull.wheelScroll(-401, now.add(const Duration(milliseconds: 899))),
      isTrue,
    );
    expect(
      pull.wheelScroll(-500, now.add(const Duration(seconds: 2))),
      isFalse,
    );
    expect(
      pull.wheelScroll(-500, now.add(const Duration(milliseconds: 2901))),
      isFalse,
    );
  });

  Future<(ProviderContainer, BuildContext, GlobalKey<PixelFxHostState>)> mount(
    WidgetTester tester, {
    bool reducedMotion = false,
    DateTime Function()? clock,
    bool withTextField = true,
    bool withLogo = false,
    bool locked = false,
  }) async {
    late BuildContext eggContext;
    final key = GlobalKey<PixelFxHostState>();
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          isAppLockedProvider.overrideWithValue(locked),
          if (clock != null) eggClockProvider.overrideWithValue(clock),
        ],
        child: MediaQuery(
          data: MediaQueryData(disableAnimations: reducedMotion),
          child: PixelFxHost(
            key: key,
            child: EasterEggsBridge(
              child: Scaffold(
                body: Builder(
                  builder: (context) {
                    eggContext = context;
                    return Column(
                      children: [
                        const Text('Egg host'),
                        if (withTextField) const TextField(),
                        if (withLogo)
                          const AnimatedUbLogo(
                            dimension: 48,
                            interactive: true,
                            semanticLabel: 'UnboundChat',
                          ),
                      ],
                    );
                  },
                ),
              ),
            ),
          ),
        ),
      ),
    );
    return (ProviderScope.containerOf(eggContext), eggContext, key);
  }

  testWidgets('word spawns 80 pixels and shows its toast once', (tester) async {
    var now = DateTime(2026, 9, 28, 12);
    final (container, context, host) = await mount(tester, clock: () => now);
    final eggs = container.read(easterEggsProvider.notifier);

    expect(eggs.trigger(EggId.word, context), isTrue);
    await tester.pump();
    expect(host.currentState!.debugParticleCount, 80);
    expect(find.text('Unbound.'), findsOneWidget);
    expect(eggs.trigger(EggId.word, context), isFalse);

    ScaffoldMessenger.of(context).clearSnackBars();
    await tester.pumpAndSettle();
    now = now.add(const Duration(seconds: 4));
    expect(eggs.trigger(EggId.word, context), isTrue);
    await tester.pump();
    expect(find.text('Unbound.'), findsNothing);
    expect(container.read(easterEggsProvider), contains(EggId.word));
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('reduced motion keeps discovery toast but skips particles', (
    tester,
  ) async {
    final (container, context, host) = await mount(tester, reducedMotion: true);
    container.read(easterEggsProvider.notifier).trigger(EggId.pull, context);
    await tester.pump();
    expect(host.currentState!.debugParticleCount, 0);
    expect(find.text('Pixels escaping the bubble.'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('logo long press bursts once and hop has no toast', (
    tester,
  ) async {
    final (container, _, host) = await mount(
      tester,
      withTextField: false,
      withLogo: true,
    );
    final logo = find.byType(AnimatedUbLogo);
    await tester.tap(logo);
    await tester.pump(const Duration(milliseconds: 350));
    expect(container.read(easterEggsProvider), contains(EggId.hop));
    expect(find.byType(SnackBar), findsNothing);

    final gesture = await tester.startGesture(tester.getCenter(logo));
    await tester.pump(const Duration(milliseconds: 601));
    await gesture.up();
    await tester.pump();
    expect(container.read(easterEggsProvider), contains(EggId.logo));
    expect(host.currentState!.debugParticleCount, 22);
    expect(find.text('You found the escape hatch.'), findsOneWidget);
    await tester.pump(const Duration(seconds: 4));
  });

  testWidgets('pull and version use their own rain counts', (tester) async {
    final (container, context, host) = await mount(tester);
    final eggs = container.read(easterEggsProvider.notifier);
    eggs.trigger(EggId.pull, context);
    await tester.pump();
    expect(host.currentState!.debugParticleCount, 50);
    eggs.trigger(EggId.version, context);
    await tester.pump();
    expect(host.currentState!.debugParticleCount, 110);
    expect(find.text('Developer mode enabled'), findsNothing);
    await tester.pump(const Duration(seconds: 4));
  });

  testWidgets('Konami ignores text focus and restores the saved accent', (
    tester,
  ) async {
    await initTestPreferences(
      values: {
        'theme_mode_v3': 'light',
        'theme_seed_color': AccentPresets.all[5].color.toARGB32(),
        'theme_use_dynamic_color': false,
      },
    );
    final (focusedContainer, _, _) = await mount(tester);
    final sequence = [
      LogicalKeyboardKey.arrowUp,
      LogicalKeyboardKey.arrowUp,
      LogicalKeyboardKey.arrowDown,
      LogicalKeyboardKey.arrowDown,
      LogicalKeyboardKey.arrowLeft,
      LogicalKeyboardKey.arrowRight,
      LogicalKeyboardKey.arrowLeft,
      LogicalKeyboardKey.arrowRight,
      LogicalKeyboardKey.keyB,
      LogicalKeyboardKey.keyA,
    ];

    await tester.tap(find.byType(TextField));
    for (final key in sequence) {
      await tester.sendKeyEvent(key);
    }
    expect(
      focusedContainer.read(easterEggsProvider),
      isNot(contains(EggId.konami)),
    );
    await tester.pumpWidget(const SizedBox.shrink());
    final (container, _, host) = await mount(tester, withTextField: false);
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 1));
      if (container.read(themeSettingsProvider).seedColor != null) break;
    }
    expect(
      container.read(themeSettingsProvider).seedColor,
      AccentPresets.all[5].color,
    );
    final preferences = await SharedPreferences.getInstance();
    final storedThemeBefore = (
      preferences.getString('theme_mode_v3'),
      preferences.getInt('theme_seed_color'),
      preferences.getBool('theme_use_dynamic_color'),
    );
    final savedAccent = container.read(themeSettingsProvider).seedColor;
    for (final key in sequence) {
      await tester.sendKeyEvent(key);
    }
    await tester.pump();
    expect(container.read(easterEggsProvider), contains(EggId.konami));
    expect(host.currentState!.debugParticleCount, 70);
    expect(find.text('Prism mode. Every accent, once.'), findsOneWidget);
    final start =
        (AccentPresets.all.indexWhere((preset) => preset.color == savedAccent) +
            1) %
        AccentPresets.all.length;
    expect(
      container.read(transientAccentProvider),
      AccentPresets.all[start].color,
    );
    await tester.pump(const Duration(milliseconds: 260));
    expect(
      container.read(transientAccentProvider),
      AccentPresets.all[(start + 1) % AccentPresets.all.length].color,
    );
    await tester.pump(const Duration(seconds: 3));
    expect(container.read(transientAccentProvider), isNull);
    expect(container.read(themeSettingsProvider).seedColor, savedAccent);
    await preferences.reload();
    expect((
      preferences.getString('theme_mode_v3'),
      preferences.getInt('theme_seed_color'),
      preferences.getBool('theme_use_dynamic_color'),
    ), storedThemeBefore);
  });

  testWidgets('locked app ignores Konami and clears the key buffer', (
    tester,
  ) async {
    await initTestPreferences();
    final (container, context, host) = await mount(
      tester,
      locked: true,
      withTextField: false,
    );
    for (final key in <LogicalKeyboardKey>[
      LogicalKeyboardKey.arrowUp,
      LogicalKeyboardKey.arrowUp,
      LogicalKeyboardKey.arrowDown,
      LogicalKeyboardKey.arrowDown,
      LogicalKeyboardKey.arrowLeft,
      LogicalKeyboardKey.arrowRight,
      LogicalKeyboardKey.arrowLeft,
      LogicalKeyboardKey.arrowRight,
      LogicalKeyboardKey.keyB,
      LogicalKeyboardKey.keyA,
    ]) {
      await tester.sendKeyEvent(key);
    }
    await tester.pump();
    expect(container.read(easterEggsProvider), isNot(contains(EggId.konami)));
    expect(
      container.read(easterEggsProvider.notifier).trigger(EggId.logo, context),
      isFalse,
    );
    expect(container.read(easterEggsProvider), isNot(contains(EggId.logo)));
    expect(container.read(transientAccentProvider), isNull);
    expect(host.currentState!.debugParticleCount, 0);
  });
}
