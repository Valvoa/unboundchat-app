// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/features/e2e/presentation/add_code_screen.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';

import '../../helpers/design_golden_harness.dart';
import 'add_code_golden_capture.dart';

void main() {
  setUpAll(() async {
    await loadDesignGoldenFonts();
    final bytes = File(
      'test/fonts/NotoSansArabic-Regular.ttf',
    ).readAsBytesSync();
    await (FontLoader(
      'Noto Sans Arabic',
    )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
  });
  for (final brightness in Brightness.values) {
    for (final locale in ['en', 'ru']) {
      for (final width in [360.0, 1280.0]) {
        final desktop = width == 1280;
        final name = '${locale}_${brightness.name}_${width.toInt()}';
        testWidgets('r6 reconciliation states $name with text scale 1.3', (
          tester,
        ) async {
          final frameSize = Size(width, desktop ? 800 : 720);
          const columns = 4;
          final frames = AddCodeFrame.values.skip(13).take(4).toList();
          final rows = (frames.length / columns).ceil();
          const gap = AppSpacing.l;
          tester.view.physicalSize = Size(
            columns * width + (columns + 1) * gap,
            rows * (frameSize.height + AppLayout.hitTarget) + (rows + 1) * gap,
          );
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);
          const boundary = ValueKey('r6-states');
          await pumpDesignGolden(
            tester,
            brightness: brightness,
            formFactor: desktop
                ? DesignGoldenFormFactor.desktop
                : DesignGoldenFormFactor.mobile,
            locale: Locale(locale),
            textScale: 1.3,
            home: Builder(
              builder: (context) {
                final theme = Theme.of(context);
                return Theme(
                  data: locale == 'ar'
                      ? theme.copyWith(
                          textTheme: theme.textTheme.apply(
                            fontFamilyFallback: const [
                              'NotoColorEmoji',
                              'Noto Sans Arabic',
                            ],
                          ),
                          primaryTextTheme: theme.primaryTextTheme.apply(
                            fontFamilyFallback: const [
                              'NotoColorEmoji',
                              'Noto Sans Arabic',
                            ],
                          ),
                        )
                      : theme,
                  child: Material(
                    child: RepaintBoundary(
                      key: boundary,
                      child: Builder(
                        builder: (context) => ColoredBox(
                          color: context.chroma.canvas,
                          child: Padding(
                            padding: const EdgeInsets.all(gap),
                            child: Column(
                              children: [
                                for (var row = 0; row < rows; row++) ...[
                                  if (row > 0) const SizedBox(height: gap),
                                  Row(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      for (var col = 0; col < columns; col++)
                                        if (row * columns + col <
                                            frames.length) ...[
                                          if (col > 0)
                                            const SizedBox(width: gap),
                                          _Frame(
                                            frameSize,
                                            frames[row * columns + col],
                                          ),
                                        ],
                                    ],
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          );
          await captureAddCodeGolden(
            tester,
            find.byKey(boundary),
            'add_code_recovery_$name',
          );
          expect(tester.takeException(), isNull);
          for (final element in find.byType(RichText).evaluate()) {
            final paragraph = element.renderObject! as RenderParagraph;
            expect(
              paragraph.didExceedMaxLines,
              isFalse,
              reason: paragraph.text.toPlainText(),
            );
          }
          for (final target in [
            find.byType(CtaButton),
            find.byType(TextButton),
            find.byType(TextFormField),
          ]) {
            for (final element in target.evaluate()) {
              final size = tester.getSize(find.byWidget(element.widget));
              expect(size.width, greaterThanOrEqualTo(AppLayout.hitTarget));
              expect(size.height, greaterThanOrEqualTo(AppLayout.hitTarget));
            }
          }
          await expectLater(
            find.byKey(boundary),
            matchesGoldenFile('goldens/add_code_recovery_$name.png'),
          );
        });
      }
    }
  }
}

void _tap() {}

class _Frame extends StatelessWidget {
  const _Frame(this.size, this.frame);
  final Size size;
  final AddCodeFrame frame;
  @override
  Widget build(BuildContext context) => SizedBox(
    width: size.width,
    child: Column(
      children: [
        SizedBox(
          height: AppLayout.hitTarget,
          child: Center(child: Text(frame.name)),
        ),
        SizedBox.fromSize(
          size: size,
          child: MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(size: size, padding: EdgeInsets.zero),
            child: ClipRect(
              child: AddCodeScreen(
                screen: frame,
                deviceCode: 'K7F2-9QXD-M4PA-7RHT',
                sas: '4f2a91c37de0',
                remaining: const Duration(minutes: 9, seconds: 41),
                onPrimary: _tap,
                onServer: _tap,
                onMismatch: _tap,
                onCopy: _tap,
                onPaste: _tap,
                onCancel: _tap,
                onDone: _tap,
                onNewCode: _tap,
                onRemove: _tap,
              ),
            ),
          ),
        ),
      ],
    ),
  );
}
