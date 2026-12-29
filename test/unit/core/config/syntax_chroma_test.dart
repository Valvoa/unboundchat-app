// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/syntax_chroma.dart';

void main() {
  test('HTML, CSS and Markdown scopes use the semantic syntax inks', () {
    final chroma = AppChroma.from(
      brightness: Brightness.dark,
      seed: AccentPresets.defaultSeed,
    );
    for (final (scope, ink) in [
      ('name', chroma.syntaxKeyword),
      ('attribute', chroma.syntaxString),
      ('selector-class', chroma.syntaxType),
      ('section', chroma.syntaxFunction),
      ('bullet', chroma.syntaxNumber),
      ('link', chroma.syntaxKeyword),
    ]) {
      expect(chroma.syntaxStyle(scope).color, ink, reason: scope);
    }
  });

  test('syntax roles stay readable on both code surfaces for every accent', () {
    for (final brightness in Brightness.values) {
      for (final preset in AccentPresets.all) {
        final chroma = AppChroma.from(
          brightness: brightness,
          seed: preset.color,
        );
        for (final ink in [
          chroma.syntaxKeyword,
          chroma.syntaxString,
          chroma.syntaxNumber,
          chroma.syntaxFunction,
          chroma.syntaxType,
        ]) {
          for (final surface in [chroma.canvas, chroma.surface]) {
            final a = ink.computeLuminance();
            final b = surface.computeLuminance();
            final ratio = a > b ? (a + .05) / (b + .05) : (b + .05) / (a + .05);
            expect(
              ratio,
              greaterThanOrEqualTo(4.5),
              reason: '${brightness.name} ${preset.name}',
            );
          }
        }
        expect(chroma.syntaxStyle('comment').fontStyle, FontStyle.italic);
        expect(chroma.syntaxStyle(null).color, chroma.textPrimary);
      }
    }
  });
}
