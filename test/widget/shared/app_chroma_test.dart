// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/theme.dart';

void main() {
  group('AppChroma v2 contrast contracts', () {
    for (final brightness in Brightness.values) {
      for (final preset in AccentPresets.all) {
        test('${brightness.name} ${preset.name} keeps text roles honest', () {
          final chroma = AppChroma.from(
            brightness: brightness,
            seed: preset.color,
          );
          final surfaces = [
            chroma.canvas,
            chroma.chrome,
            chroma.surface,
            chroma.surfaceRaised,
          ];

          for (final surface in surfaces) {
            expect(
              AppChroma.contrastRatio(chroma.textPrimary, surface),
              greaterThanOrEqualTo(4.5),
              reason: 'textPrimary on $surface',
            );
            expect(
              AppChroma.contrastRatio(chroma.textSecondary, surface),
              greaterThanOrEqualTo(4.5),
              reason: 'textSecondary on $surface',
            );
            expect(
              AppChroma.contrastRatio(chroma.textTertiary, surface),
              greaterThanOrEqualTo(4.5),
              reason: 'textTertiary on $surface',
            );
            expect(
              AppChroma.contrastRatio(chroma.accentInk, surface),
              greaterThanOrEqualTo(4.5),
              reason: 'accentInk on $surface',
            );
            final selectedSurface = Color.alphaBlend(
              chroma.accentContainer,
              surface,
            );
            expect(
              AppChroma.contrastRatio(chroma.accentInk, selectedSurface),
              greaterThanOrEqualTo(4.5),
              reason: 'accentInk on selected $surface',
            );
          }

          expect(
            AppChroma.contrastRatio(chroma.onAccent, chroma.accent),
            greaterThanOrEqualTo(4.5),
          );
          expect(
            AppChroma.contrastRatio(chroma.onAccent, chroma.accentHover),
            greaterThanOrEqualTo(4.5),
          );
          expect(
            AppChroma.contrastRatio(chroma.onAccent, chroma.accentPressed),
            greaterThanOrEqualTo(4.5),
          );
          expect(
            AppChroma.contrastRatio(chroma.textPrimary, chroma.bubbleTop),
            greaterThanOrEqualTo(4.5),
          );
          expect(
            AppChroma.contrastRatio(chroma.textPrimary, chroma.bubbleBottom),
            greaterThanOrEqualTo(4.5),
          );

          final semanticPairs = [
            ('success', chroma.success, chroma.successContainer),
            ('warning', chroma.warning, chroma.warningContainer),
            ('danger', chroma.danger, chroma.dangerContainer),
          ];
          for (final pair in semanticPairs) {
            final surfaces = [
              chroma.canvas,
              chroma.chrome,
              chroma.surface,
              chroma.surfaceRaised,
              chroma.surfaceInteractive,
            ];
            for (final surface in surfaces) {
              final resolvedContainer = Color.alphaBlend(pair.$3, surface);
              expect(
                AppChroma.contrastRatio(pair.$2, resolvedContainer),
                greaterThanOrEqualTo(4.5),
                reason: '${pair.$1} text ink on its container over $surface',
              );
            }
          }
        });
      }
    }

    test('copyWith and lerp carry new semantic fields', () {
      final base = AppChroma.from(
        brightness: Brightness.dark,
        seed: AccentPresets.defaultSeed,
      );
      final changed = base.copyWith(
        accentInk: Colors.cyan,
        onAccent: Colors.black,
        scrim: Colors.pink,
      );
      expect(changed.accentInk, Colors.cyan);
      expect(changed.onAccent, Colors.black);
      expect(changed.scrim, Colors.pink);

      final lerped = base.lerp(changed, 1);
      expect(lerped.accentInk.toARGB32(), changed.accentInk.toARGB32());
      expect(lerped.onAccent.toARGB32(), changed.onAccent.toARGB32());
      expect(lerped.scrim.toARGB32(), changed.scrim.toARGB32());
    });

    test('ThemeData maps semantic accent ink to onPrimary', () {
      for (final brightness in Brightness.values) {
        final theme = AppTheme.fromSeed(AccentPresets.defaultSeed, brightness);
        final chroma = theme.extension<AppChroma>()!;
        expect(theme.colorScheme.primary, chroma.accent);
        expect(theme.colorScheme.onPrimary, chroma.onAccent);
        expect(
          theme.segmentedButtonTheme.style!.foregroundColor!.resolve({
            WidgetState.selected,
          }),
          chroma.accentInk,
        );
      }
    });
  });

  testWidgets('context.chroma falls back when theme extension is absent', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(
          colorScheme: ColorScheme.fromSeed(seedColor: Colors.teal),
        ),
        home: Builder(
          builder: (context) {
            return ColoredBox(
              key: const Key('chroma-probe'),
              color: context.chroma.danger,
              child: const SizedBox(width: 12, height: 12),
            );
          },
        ),
      ),
    );

    expect(tester.takeException(), isNull);
    expect(find.byKey(const Key('chroma-probe')), findsOneWidget);
  });
}
