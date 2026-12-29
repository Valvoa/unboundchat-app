// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_passphrase_dialog.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_reset_paused_dialog.dart';
import 'package:unboundchat/shared/utils/app_overlays.dart';

import '../../helpers/design_golden_harness.dart';

/// Each paused entry, opened the way the app opens it.
final _entries = <String, void Function(BuildContext)>{
  'e1_wipe_cloud': showWipeCloudPausedDialog,
  'e2_change_passphrase': showChangePassphrasePausedDialog,
  'e3_forgot': showForgotPassphrasePausedDialog,
  'e4_locked_out': (context) => showAppDialog<PassphraseDialogResult>(
    context: context,
    barrierDismissible: false,
    builder: (_) => const SyncPassphraseDialog(
      isNewUser: false,
      isLockedOut: true,
      remainingAttempts: 0,
    ),
  ),
  'e5_old_route': (context) => showPassphraseResetPausedDialog(
    context,
    entry: SyncResetPauseEntry.oldRoute,
  ),
};

typedef _Variant = ({
  Brightness brightness,
  DesignGoldenFormFactor formFactor,
  Locale locale,
  double textScale,
});

const _variants = <String, _Variant>{
  'light_phone': (
    brightness: Brightness.light,
    formFactor: DesignGoldenFormFactor.mobile,
    locale: Locale('en'),
    textScale: 1,
  ),
  'dark_phone': (
    brightness: Brightness.dark,
    formFactor: DesignGoldenFormFactor.mobile,
    locale: Locale('en'),
    textScale: 1,
  ),
  'light_desktop': (
    brightness: Brightness.light,
    formFactor: DesignGoldenFormFactor.desktop,
    locale: Locale('en'),
    textScale: 1,
  ),
  'large_text_phone': (
    brightness: Brightness.light,
    formFactor: DesignGoldenFormFactor.mobile,
    locale: Locale('en'),
    textScale: 2,
  ),
  'de_phone': (
    brightness: Brightness.light,
    formFactor: DesignGoldenFormFactor.mobile,
    locale: Locale('de'),
    textScale: 1,
  ),
  'ru_phone': (
    brightness: Brightness.light,
    formFactor: DesignGoldenFormFactor.mobile,
    locale: Locale('ru'),
    textScale: 1,
  ),
};

void main() {
  setUpAll(loadDesignGoldenFonts);

  for (final entry in _entries.entries) {
    // The old route only changes its button label; one picture shows it.
    final variants = entry.key == 'e5_old_route'
        ? {'light_phone': _variants['light_phone']!}
        : _variants;
    for (final variant in variants.entries) {
      final name = 'sync_reset_paused_${entry.key}_${variant.key}';
      testWidgets('$name golden', (tester) async {
        final v = variant.value;
        prepareDesignGoldenViewport(tester, v.formFactor);
        await pumpDesignGolden(
          tester,
          home: const Scaffold(body: SizedBox.expand()),
          brightness: v.brightness,
          formFactor: v.formFactor,
          locale: v.locale,
          textScale: v.textScale,
        );
        entry.value(tester.element(find.byType(Scaffold)));
        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(tester.takeException(), isNull, reason: 'no overflow');

        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile('goldens/$name.png'),
        );
      });
    }
  }
}
