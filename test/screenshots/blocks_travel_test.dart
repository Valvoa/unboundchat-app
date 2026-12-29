// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/layout_class.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_view.dart';
import '../helpers/design_golden_harness.dart';
import '../helpers/screenshot_capture.dart';
import '../widget/chat/travel_fixtures.dart';

const _output = 'build/blocks_travel';
const _capture = ValueKey('travel-capture');
void main() {
  final index = <String>[
    '# Travel blocks',
    '',
    'Representative fixtures, not live opening hours, ratings, phone numbers or forecasts. '
        'Open Rail, English, deep navy, DPR 2, reduced motion. '
        'Remote images remain behind the standard tap-to-load control. '
        '390 = phone; 760 = desktop.',
    '',
  ];
  setUpAll(loadDesignGoldenFonts);
  tearDownAll(() async {
    await Directory(_output).create(recursive: true);
    await File('$_output/index.md').writeAsString('${index.join('\n')}\n');
  });
  final fixtures = {
    ...travelFixtures,
    'places_expanded': travelPlaces,
    'places_remote_expanded': travelFixtures['places_remote']!,
  };
  for (final brightness in Brightness.values) {
    for (final width in [390, 760]) {
      for (final entry in fixtures.entries) {
        final name = '${brightness.name}_${width}_${entry.key}';
        testWidgets(name, (tester) async {
          tester.view.devicePixelRatio = 2;
          tester.view.physicalSize = Size(width * 2, 1800);
          AppLayoutClass.debugOverride = width == 390
              ? AppLayoutClass.phone
              : AppLayoutClass.desktop;
          addTearDown(() {
            tester.view.resetPhysicalSize();
            tester.view.resetDevicePixelRatio();
            AppLayoutClass.debugOverride = null;
          });
          await pumpDesignGolden(
            tester,
            brightness: brightness,
            formFactor: width == 390
                ? DesignGoldenFormFactor.mobile
                : DesignGoldenFormFactor.desktop,
            home: Builder(
              builder: (context) => Scaffold(
                backgroundColor: context.chroma.canvas,
                body: SingleChildScrollView(
                  child: RepaintBoundary(
                    key: _capture,
                    child: ColoredBox(
                      color: context.chroma.canvas,
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: UiBlockView(
                          block: parseUiBlock(jsonEncode(entry.value)),
                          initialState: entry.key == 'places_expanded'
                              ? {
                                  'expanded': [1],
                                }
                              : entry.key == 'places_remote_expanded'
                              ? {
                                  'expanded': [0],
                                }
                              : const {},
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          if (entry.key.endsWith('_expanded')) {
            expect(find.text('Route'), findsOneWidget);
          }
          expect(tester.takeException(), isNull, reason: name);
          final boundary = tester.renderObject<RenderRepaintBoundary>(
            find.byKey(_capture),
          );
          final dimensions = await tester.runAsync(() async {
            final image = await boundary.toImage(pixelRatio: 2);
            try {
              await writeScreenshotPng(image, '$_output/$name.png');
              return '${image.width}×${image.height}';
            } finally {
              image.dispose();
            }
          });
          index.add('- [$name]($name.png) — $dimensions px');
        });
      }
    }
  }
}
