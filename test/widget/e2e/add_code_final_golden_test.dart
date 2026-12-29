// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/e2e/presentation/add_code_screen.dart';

import '../../helpers/design_golden_harness.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  for (final locale in ['en', 'ru']) {
    for (final brightness in Brightness.values) {
      for (final width in [360.0, 1280.0]) {
        final name =
            'add_code_final_${locale}_${brightness.name}_${width.toInt()}';
        testWidgets('final owner and joiner copy $name', (tester) async {
          final size = Size(width, width == 1280 ? 800 : 720);
          tester.view.physicalSize = Size(width * 3, size.height);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);
          const boundary = ValueKey('final-frames');

          Future<void> render(List<AddCodeFrame> frames) => pumpDesignGolden(
            tester,
            brightness: brightness,
            formFactor: width == 1280
                ? DesignGoldenFormFactor.desktop
                : DesignGoldenFormFactor.mobile,
            locale: Locale(locale),
            textScale: 1.3,
            home: RepaintBoundary(
              key: boundary,
              child: Row(
                children: [
                  for (final frame in frames)
                    SizedBox.fromSize(
                      size: size,
                      child: MediaQuery(
                        data: MediaQueryData(size: size),
                        child: Builder(
                          builder: (context) => MediaQuery(
                            data: MediaQuery.of(context).copyWith(
                              textScaler: const TextScaler.linear(1.3),
                              disableAnimations: true,
                            ),
                            child: AddCodeScreen(
                              screen: frame,
                              onNewCode: () {},
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          );

          // All three roles previously used the joiner final-frame wording.
          await render(List.filled(3, AddCodeFrame.b4));
          await _capture(tester, boundary, 'before/$name');
          await render(const [
            AddCodeFrame.aPeerCancelled,
            AddCodeFrame.aExpired,
            AddCodeFrame.b4,
          ]);
          expect(tester.takeException(), isNull);
          for (final element in find.byType(RichText).evaluate()) {
            final paragraph = element.renderObject! as RenderParagraph;
            expect(
              paragraph.didExceedMaxLines,
              isFalse,
              reason: paragraph.text.toPlainText(),
            );
          }
          await _capture(tester, boundary, 'after/$name');
          await expectLater(
            find.byKey(boundary),
            matchesGoldenFile('goldens/$name.png'),
          );
        });
      }
    }
  }
}

Future<void> _capture(WidgetTester tester, Key key, String name) async {
  await tester.runAsync(() async {
    final boundary = tester.renderObject<RenderRepaintBoundary>(
      find.byKey(key),
    );
    final rendered = await boundary.toImage(pixelRatio: 1);
    try {
      final bytes = await rendered.toByteData(format: ui.ImageByteFormat.png);
      final file = File('build/ownercopy-goldens/$name.png');
      await file.parent.create(recursive: true);
      await file.writeAsBytes(bytes!.buffer.asUint8List());
    } finally {
      rendered.dispose();
    }
  });
}
