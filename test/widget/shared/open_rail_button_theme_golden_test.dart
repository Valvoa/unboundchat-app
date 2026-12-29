// SPDX-License-Identifier: MIT
import 'dart:ui' show ImageByteFormat;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/theme.dart';

import '../../helpers/design_golden_harness.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);

  for (final index in [0, 1, 2]) {
    testWidgets(
      'filled button uses accent gradient ${AccentPresets.all[index].name}',
      (tester) async {
        tester.view.physicalSize = const Size(280, 100);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final key = GlobalKey();
        final theme = AppTheme.fromSeed(
          AccentPresets.all[index].color,
          Brightness.light,
        );
        expect(theme.filledButtonTheme.style!.backgroundBuilder, isNotNull);
        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            home: RepaintBoundary(
              key: key,
              child: const ColoredBox(
                color: Colors.white,
                child: Center(
                  child: FilledButton(
                    onPressed: _noop,
                    child: Text('Continue'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await expectLater(
          find.byKey(key),
          matchesGoldenFile('goldens/open_rail_button_accent_$index.png'),
        );
      },
    );
  }

  testWidgets('focused filled button paints a visible ring', (tester) async {
    final focus = FocusNode();
    addTearDown(focus.dispose);
    final key = GlobalKey();
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: RepaintBoundary(
          key: key,
          child: Scaffold(
            body: Center(
              child: FilledButton(
                focusNode: focus,
                onPressed: _noop,
                child: const Text('Continue'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final boundary =
        key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    Future<List<int>> pixels() async => (await tester.runAsync(() async {
      final image = await boundary.toImage(pixelRatio: 1);
      try {
        final bytes = await image.toByteData(format: ImageByteFormat.rawRgba);
        return bytes!.buffer.asUint8List();
      } finally {
        image.dispose();
      }
    }))!;
    final rest = await pixels();
    focus.requestFocus();
    await tester.pumpAndSettle();
    final focused = await pixels();
    final changedChannels = List.generate(
      rest.length,
      (i) => i,
    ).where((i) => rest[i] != focused[i]).length;
    expect(changedChannels, greaterThan(500));
  });

  testWidgets('danger button uses danger gradient', (tester) async {
    final chroma = AppTheme.light.extension<AppChroma>()!;
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: Scaffold(
          body: FilledButton(
            style: AppButtonStyles.danger(chroma),
            onPressed: _noop,
            child: const Text('Delete'),
          ),
        ),
      ),
    );
    expect(
      find.byWidgetPredicate(
        (widget) =>
            widget is DecoratedBox &&
            widget.decoration is BoxDecoration &&
            (widget.decoration as BoxDecoration).gradient ==
                chroma.dangerGradient,
      ),
      findsOneWidget,
    );
  });

  test('disabled button colours differ from enabled colours', () {
    final theme = AppTheme.light;
    final enabled = <WidgetState>{};
    final disabled = {WidgetState.disabled};
    for (final style in [
      theme.textButtonTheme.style!,
      theme.outlinedButtonTheme.style!,
      theme.iconButtonTheme.style!,
    ]) {
      expect(
        style.foregroundColor!.resolve(disabled),
        isNot(style.foregroundColor!.resolve(enabled)),
      );
    }
  });
}

void _noop() {}
