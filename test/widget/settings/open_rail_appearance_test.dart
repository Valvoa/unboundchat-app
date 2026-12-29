// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:ui' show CheckedState, SemanticsAction;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme_provider.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sections/appearance_section.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_card.dart';
import 'package:unboundchat/shared/widgets/open_rail/theme_reveal.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(initTestPreferences);
  tearDown(() => appearanceRevealOverride = null);

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      for (final sheet in ['theme', 'accent', 'language']) {
        testWidgets('${sheet}_${brightness.name}_${formFactor.name} golden', (
          tester,
        ) async {
          prepareDesignGoldenViewport(tester, formFactor);
          await pumpDesignGolden(
            tester,
            brightness: brightness,
            formFactor: formFactor,
            overrides: [
              themeSettingsProvider.overrideWith(
                () => _PreviewThemeSettingsNotifier(brightness),
              ),
            ],
            home: const _AppearanceHome(),
          );
          await tester.tap(
            find.text(switch (sheet) {
              'theme' => 'Theme Mode',
              'accent' => 'Accent Color',
              _ => 'Language',
            }),
          );
          await tester.pumpAndSettle();
          if (sheet == 'language') {
            await tester.scrollUntilVisible(
              find.text('العربية'),
              100,
              scrollable: find.byType(Scrollable).last,
            );
            await tester.pump();
            expect(find.textContaining('Right to left'), findsWidgets);
          }
          await expectLater(
            find.byType(MaterialApp),
            matchesGoldenFile(
              'goldens/${sheet}_sheet_${brightness.name}_${formFactor.name}.png',
            ),
          );
        });
      }
    }
  }

  for (final picker in ['Theme Mode', 'Accent Color']) {
    for (final reverseCompletion in [false, true]) {
      testWidgets('$picker concurrent choices dismiss only their picker '
          '(reverse: $reverseCompletion)', (tester) async {
        final pending = <Completer<void>>[];
        var applied = 0;
        appearanceRevealOverride = (context, position, apply) async {
          final done = Completer<void>();
          pending.add(done);
          await apply();
          applied++;
          await done.future;
        };
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              themeSettingsProvider.overrideWith(
                () => _PreviewThemeSettingsNotifier(Brightness.dark),
              ),
            ],
            child: Builder(
              builder: (context) => Scaffold(
                body: TextButton(
                  onPressed: () => Navigator.of(context).push<void>(
                    MaterialPageRoute<void>(
                      builder: (_) => const _AppearanceHome(),
                    ),
                  ),
                  child: const Text('Open settings'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open settings'));
        await tester.pumpAndSettle();
        await tester.tap(find.text(picker));
        await tester.pumpAndSettle();
        for (final choice
            in picker == 'Theme Mode'
                ? ['Light', 'System']
                : ['Teal', 'Crimson']) {
          await tester.tap(find.text(choice).last);
          await tester.pump();
        }
        expect(pending, hasLength(2));
        expect(applied, 2);
        final order = reverseCompletion ? [1, 0] : [0, 1];
        pending[order.first].complete();
        await tester.pumpAndSettle();
        expect(find.byType(_AppearanceHome), findsOneWidget);
        expect(
          find.text(picker == 'Theme Mode' ? 'Light' : 'Teal'),
          findsNothing,
        );
        pending[order.last].complete();
        await tester.pumpAndSettle();
        expect(find.byType(_AppearanceHome), findsOneWidget);
        expect(find.text('Open settings'), findsNothing);
      });
    }
  }

  testWidgets('late reveal cannot dismiss a replacement picker', (
    tester,
  ) async {
    final done = Completer<void>();
    appearanceRevealOverride = (context, position, apply) async {
      await apply();
      await done.future;
    };
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          themeSettingsProvider.overrideWith(
            () => _PreviewThemeSettingsNotifier(Brightness.dark),
          ),
        ],
        child: const _AppearanceHome(),
      ),
    );
    await tester.tap(find.text('Accent Color'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Teal'));
    await tester.pump();
    Navigator.of(tester.element(find.text('Teal'))).pop();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Theme Mode'));
    await tester.pumpAndSettle();
    done.complete();
    await tester.pumpAndSettle();
    expect(find.text('System'), findsOneWidget);
    expect(find.text('Light'), findsOneWidget);
  });

  testWidgets('theme and accent choices call reveal', (tester) async {
    var calls = 0;
    appearanceRevealOverride = (context, position, apply) async {
      calls++;
      await apply();
    };
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          themeSettingsProvider.overrideWith(
            () => _PreviewThemeSettingsNotifier(Brightness.dark),
          ),
        ],
        child: const _AppearanceHome(),
      ),
    );
    await tester.tap(find.text('Theme Mode'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Light').last);
    await tester.pumpAndSettle();
    expect(calls, 1);
    expect(find.text('System'), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          themeSettingsProvider.overrideWith(
            () => _PreviewThemeSettingsNotifier(Brightness.dark),
          ),
        ],
        child: const _AppearanceHome(),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Accent Color'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Teal'));
    await tester.pumpAndSettle();
    expect(calls, 2);
  });

  testWidgets(
    'accent semantic activation selects and reveals from swatch center',
    (tester) async {
      final semantics = tester.ensureSemantics();

      Offset? revealPosition;
      appearanceRevealOverride = (context, position, apply) async {
        revealPosition = position;
        await apply();
      };
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            themeSettingsProvider.overrideWith(
              () => _PreviewThemeSettingsNotifier(Brightness.dark),
            ),
          ],
          child: const _AppearanceHome(),
        ),
      );
      await tester.tap(find.text('Accent Color'));
      await tester.pumpAndSettle();
      final swatch = find.byWidgetPredicate(
        (w) => w is Semantics && w.properties.label == 'Teal',
      );
      final node = tester.getSemantics(swatch);
      expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
      final center = tester.getCenter(swatch);
      tester.binding.renderViews.first.owner!.semanticsOwner!.performAction(
        node.id,
        SemanticsAction.tap,
      );
      await tester.pumpAndSettle();
      expect(revealPosition, center);
      final container = ProviderScope.containerOf(
        tester.element(find.byType(_AppearanceHome)),
      );
      expect(container.read(themeSettingsProvider).seedColor, isNotNull);
      semantics.dispose();
    },
  );

  testWidgets('accent selection exposes checked semantics', (tester) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          themeSettingsProvider.overrideWith(
            () => _PreviewThemeSettingsNotifier(Brightness.dark),
          ),
        ],
        child: const _AppearanceHome(),
      ),
    );
    await tester.tap(find.text('Accent Color'));
    await tester.pumpAndSettle();
    expect(
      find.byWidgetPredicate(
        (widget) =>
            widget is Semantics &&
            widget.properties.label == 'Default' &&
            widget.properties.checked == true,
      ),
      findsOneWidget,
    );
  });

  testWidgets(
    'theme sheet offers System, Light, and Dark with selection semantics',
    (tester) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            themeSettingsProvider.overrideWith(
              () => _PreviewThemeSettingsNotifier(Brightness.dark),
            ),
          ],
          child: const _AppearanceHome(),
        ),
      );
      await tester.tap(find.text('Theme Mode'));
      await tester.pumpAndSettle();

      expect(find.text('System'), findsOneWidget);
      expect(find.text('Light'), findsOneWidget);
      expect(find.text('Dark').last, findsOneWidget);
      expect(
        tester.getTopLeft(find.text('System')).dx,
        lessThan(tester.getTopLeft(find.text('Light')).dx),
      );
      expect(
        tester.getTopLeft(find.text('Light')).dx,
        lessThan(tester.getTopLeft(find.text('Dark').last).dx),
      );
      await tester.tap(find.text('System'));
      await tester.pumpAndSettle();
      final container = ProviderScope.containerOf(
        tester.element(find.byType(_AppearanceHome)),
      );
      expect(container.read(themeSettingsProvider).mode, AppThemeMode.system);
      await tester.tap(find.text('Theme Mode'));
      await tester.pumpAndSettle();
      final system = tester.getSemantics(find.text('System').last);
      expect(system.label, 'System');
      expect(system.flagsCollection.isChecked, CheckedState.isTrue);
      expect(system.flagsCollection.isInMutuallyExclusiveGroup, isTrue);
      expect(system.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
      final light = tester.getSemantics(find.text('Light'));
      expect(light.label, 'Light');
      expect(light.flagsCollection.isChecked, CheckedState.isFalse);
      expect(light.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
    },
  );

  testWidgets('reduced motion applies theme without a reveal overlay', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          themeSettingsProvider.overrideWith(
            () => _PreviewThemeSettingsNotifier(Brightness.dark),
          ),
        ],
        child: Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context).copyWith(disableAnimations: true),
            child: const ThemeRevealHost(child: _AppearanceHome()),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Theme Mode'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Light').last);
    await tester.pump();

    final container = ProviderScope.containerOf(
      tester.element(find.byType(_AppearanceHome)),
    );
    expect(container.read(themeSettingsProvider).mode, AppThemeMode.light);
    expect(find.byKey(const ValueKey('themeRevealOverlay')), findsNothing);
  });
}

class _PreviewThemeSettingsNotifier extends ThemeSettingsNotifier {
  _PreviewThemeSettingsNotifier(this.brightness);
  final Brightness brightness;

  @override
  ThemeSettings build() => ThemeSettings(
    mode: brightness == Brightness.light
        ? AppThemeMode.light
        : AppThemeMode.dark,
  );

  @override
  Future<void> setThemeMode(AppThemeMode mode) async {
    state = state.copyWith(mode: mode);
  }

  @override
  Future<void> setSeedColor(Color? color) async {
    state = ThemeSettings(
      mode: state.mode,
      seedColor: color,
      useDynamicColor: state.useDynamicColor,
    );
  }
}

class _AppearanceHome extends StatelessWidget {
  const _AppearanceHome();

  @override
  Widget build(BuildContext context) => Scaffold(
    body: ListView(
      children: [
        SettingsCard(children: appearanceSectionTiles().take(4).toList()),
      ],
    ),
  );
}
