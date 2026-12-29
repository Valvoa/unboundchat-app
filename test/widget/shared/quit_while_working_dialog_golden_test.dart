// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/shared/widgets/quit_while_working_dialog.dart';

import '../../helpers/design_golden_harness.dart';

typedef _Variant = ({
  Brightness brightness,
  Size window,
  int count,
  bool trayAvailable,
});

const _variants = <String, _Variant>{
  // One reply, the tray hint shown.
  'light_desktop': (
    brightness: Brightness.light,
    window: Size(1280, 800),
    count: 1,
    trayAvailable: true,
  ),
  // Three replies on Linux, where the hint is hidden.
  'dark_desktop': (
    brightness: Brightness.dark,
    window: Size(1280, 800),
    count: 3,
    trayAvailable: false,
  ),
  // The narrowest desktop window.
  'narrow_400': (
    brightness: Brightness.light,
    window: Size(400, 800),
    count: 1,
    trayAvailable: true,
  ),
};

void main() {
  setUpAll(loadDesignGoldenFonts);

  for (final variant in _variants.entries) {
    final name = 'quit_while_working_${variant.key}';
    testWidgets('$name golden', (tester) async {
      final v = variant.value;
      prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.desktop);
      tester.view.physicalSize = v.window * tester.view.devicePixelRatio;
      await pumpDesignGolden(
        tester,
        home: const Scaffold(body: SizedBox.expand()),
        brightness: v.brightness,
        formFactor: DesignGoldenFormFactor.desktop,
      );
      unawaited(
        showQuitWhileWorkingDialog(
          tester.element(find.byType(Scaffold)),
          count: v.count,
          trayAvailable: v.trayAvailable,
        ),
      );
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
