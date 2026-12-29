// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_view.dart';
import '../helpers/design_golden_harness.dart';
import '../helpers/screenshot_capture.dart';
import '../widget/chat/news_fixtures.dart';

const output = 'build/blocks_news';
void main() {
  final index = <String>[
    '# News, quote and score — visual proof',
    '',
    'Representative Russian and English data. These are layout samples, not '
        'verified news, an authenticated AP quote, or live results. '
        'Remote images remain unopened. Kickoff uses the viewer’s local time. '
        'Deep-navy accent, reduced motion, text scale 1 (2 for `_2x`), DPR 2.',
    '',
  ];
  setUpAll(loadDesignGoldenFonts);
  tearDownAll(() {
    Directory(output).createSync(recursive: true);
    File('$output/index.md').writeAsStringSync('${index.join('\n')}\n');
  });
  for (final brightness in Brightness.values) {
    for (final width in [390, 760]) {
      final cases = [
        for (final entry in newsBlockFixtures.entries)
          (entry.key, entry.value, 1.0),
        if (width == 390)
          ('news_breaking_ru', newsBlockFixtures['news_breaking_ru']!, 2.0),
      ];
      for (final entry in cases) {
        final name =
            '${entry.$1}_${brightness.name}_$width'
            '${entry.$3 == 1 ? '' : '_2x'}';
        testWidgets(name, (tester) async {
          const capture = ValueKey('news-capture');
          tester.view.devicePixelRatio = 2;
          tester.view.physicalSize = Size(
            width * 2,
            entry.$3 == 1 ? 2400 : 4800,
          );
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          final block = parseUiBlock(jsonEncode(entry.$2));
          expect(block, isNot(isA<UiBlockInvalid>()));
          await pumpDesignGolden(
            tester,
            brightness: brightness,
            formFactor: width == 390
                ? DesignGoldenFormFactor.mobile
                : DesignGoldenFormFactor.desktop,
            home: Scaffold(
              body: SingleChildScrollView(
                child: RepaintBoundary(
                  key: capture,
                  child: Builder(
                    builder: (context) => ColoredBox(
                      color: context.chroma.canvas,
                      child: Padding(
                        padding: const EdgeInsets.all(AppSpacing.l),
                        child: Localizations.override(
                          context: context,
                          locale: Locale(
                            entry.$1.endsWith('_ru') ? 'ru' : 'en',
                          ),
                          child: MediaQuery(
                            data: MediaQuery.of(
                              context,
                            ).copyWith(textScaler: TextScaler.linear(entry.$3)),
                            child: UiBlockView(block: block),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
          expect(tester.takeException(), isNull);
          final boundary = tester.renderObject<RenderRepaintBoundary>(
            find.byKey(capture),
          );
          await tester.runAsync(() async {
            final image = await boundary.toImage(pixelRatio: 2);
            try {
              await writeScreenshotPng(image, '$output/$name.png');
            } finally {
              image.dispose();
            }
          });
          index.add('- [$name]($name.png)');
        });
      }
    }
  }
}
