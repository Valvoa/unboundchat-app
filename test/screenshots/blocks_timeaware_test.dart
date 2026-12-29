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
import 'package:unboundchat/shared/providers/ui_block_clock_provider.dart';
import '../helpers/design_golden_harness.dart';
import '../helpers/screenshot_capture.dart';
import '../widget/chat/ui_timeaware_test.dart' show timeawarePlan;

const _output = 'build/blocks_timeaware';
const _capture = ValueKey('timeaware-capture');
void main() {
  final index = <String>[
    '# Time-aware blocks',
    '',
    'Representative fixtures. Example Park at device-local 2027-02-14 12:40. '
        'Russian stop names; English UI. Open Rail, deep navy, 390 logical pixels, '
        'DPR 2, reduced motion. Event starts in two hours. '
        'No live availability or real booking is asserted.',
    '',
  ];
  setUpAll(loadDesignGoldenFonts);
  tearDownAll(() async {
    await Directory(_output).create(recursive: true);
    await File('$_output/index.md').writeAsString('${index.join('\n')}\n');
  });
  final now = DateTime(2027, 2, 14, 12, 40);
  final fixtures = {
    'dayplan': timeawarePlan,
    'event': {
      'type': 'event',
      'title': 'Вечернее шоу',
      'start': DateTime(2027, 2, 14, 14, 40).toUtc().toIso8601String(),
      'location': 'Example Park',
    },
    'timeline': {
      'type': 'timeline',
      'title': 'Поездка на Примерный',
      'items': [
        {
          'date': '2027-02-13',
          'title': 'Прилёт на Примерный',
          'detail': 'Заселение в отель',
        },
        {
          'date': '2027-02-14',
          'title': 'Example Park',
          'detail': 'День в парке',
        },
        {'date': '2027-02-15', 'title': 'Прогулка по холмам'},
        {'date': '2027-02-16', 'title': 'Возвращение домой'},
      ],
    },
  };
  for (final brightness in Brightness.values) {
    for (final entry in fixtures.entries) {
      final name = '${brightness.name}_390_${entry.key}';
      testWidgets(name, (tester) async {
        tester.view.devicePixelRatio = 2;
        tester.view.physicalSize = const Size(780, 1800);
        AppLayoutClass.debugOverride = AppLayoutClass.phone;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
          AppLayoutClass.debugOverride = null;
        });
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: DesignGoldenFormFactor.mobile,
          overrides: [uiBlockClockProvider.overrideWithValue(() => now)],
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
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: name);
        if (entry.key == 'dayplan') {
          expect(find.text('Now'), findsOneWidget);
          expect(find.text('Next · in 10 min'), findsOneWidget);
        }
        if (entry.key == 'event') expect(find.text('in 2 h'), findsOneWidget);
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
