// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/theme.dart';

void main() {
  for (final brightness in Brightness.values) {
    for (final preset in AccentPresets.all) {
      test(
        'snackbar actions stay readable: ${brightness.name} ${preset.name}',
        () {
          final theme = AppTheme.fromSeed(preset.color, brightness);
          final chroma = theme.extension<AppChroma>()!;
          final snackBar = theme.snackBarTheme;
          final actionColor =
              snackBar.actionTextColor ?? theme.colorScheme.inversePrimary;

          expect(snackBar.backgroundColor, chroma.surface);
          expect(
            AppChroma.contrastRatio(actionColor, snackBar.backgroundColor!),
            greaterThanOrEqualTo(4.5),
          );
          expect(snackBar.actionTextColor, chroma.accentInk);
          expect(snackBar.disabledActionTextColor, chroma.textDisabled);
        },
      );
    }
  }
}
