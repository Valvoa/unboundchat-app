// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart'
    show chatNowProvider;
import 'package:unboundchat/core/config/layout_class.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_view.dart';
import '../helpers/design_golden_harness.dart';
import '../helpers/screenshot_capture.dart';
import '../widget/chat/booking/booking_fixtures.dart';

const _output = 'build/blocks_booking';
const _capture = ValueKey('booking-capture');
void main() {
  final index = <String>[
    '# Travel paperwork blocks',
    '',
    'Representative fixtures, not live bookings, contacts or flight status. '
        'Casa Ejemplo tomorrow means 15 February 2027 in the fixed fixture. '
        'Clock fixed to 14 February 2027, noon UTC (device offset UTC). English, default navy accent, DPR 2, text scale 1. '
        '390 = phone; 760 = desktop. All frames use reduced motion.',
    '',
  ];
  setUpAll(loadDesignGoldenFonts);
  tearDownAll(() async {
    await Directory(_output).create(recursive: true);
    await File('$_output/index.md').writeAsString('${index.join('\n')}\n');
  });
  for (final brightness in Brightness.values) {
    for (final width in [390, 760]) {
      for (final fixture in bookingFixtures.entries) {
        final name = '${brightness.name}_${width}_${fixture.key}';
        testWidgets(name, (tester) async {
          tester.view.devicePixelRatio = 2;
          tester.view.physicalSize = Size(width * 2, 1800);
          AppLayoutClass.debugOverride = width == 390
              ? AppLayoutClass.phone
              : AppLayoutClass.desktop;
          addTearDown(() {
            tester.view.resetDevicePixelRatio();
            tester.view.resetPhysicalSize();
            AppLayoutClass.debugOverride = null;
          });
          final block = parseUiBlock(jsonEncode(fixture.value));
          expect(block, isNot(isA<UiBlockInvalid>()));
          await pumpDesignGolden(
            tester,
            brightness: brightness,
            overrides: [
              chatNowProvider.overrideWithValue(DateTime.utc(2027, 2, 14, 12)),
            ],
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
                        child: UiBlockView(block: block),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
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
