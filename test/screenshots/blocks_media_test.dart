// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_view.dart';

import '../fixtures/media_blocks.dart';
import '../helpers/design_golden_harness.dart';
import '../helpers/screenshot_capture.dart';
import '../helpers/test_app.dart';

const _output = 'build/blocks_media';
const _capture = ValueKey('media-capture');

// Representative sample data, never a live schedule or availability claim.
final _examples = {
  ...mediaExamples,
  'checklist': {
    'title': 'Pack for Tenerife',
    'groups': [
      {
        'name': 'Beach day',
        'items': [
          {'text': 'Water bottle and sunscreen', 'checked': true},
          {'text': 'Hat and light towel'},
          {'text': 'Save the bus route offline', 'checked': true},
        ],
      },
      {
        'name': 'Mountain morning',
        'items': [
          {'text': 'Warm layer for the early start'},
          {'text': 'Comfortable walking shoes'},
        ],
      },
    ],
  },
  'faq': {
    'items': [
      {
        'q': 'What should I pack for a day out?',
        'a':
            'Bring water, sunscreen and a light layer. Keep your booking and '
            'route saved offline so they are easy to find.',
      },
      {
        'q': 'Can I keep the afternoon flexible?',
        'a': 'Yes. Leave room for a break.',
      },
      {
        'q': 'Where can I check the route?',
        'a': 'Use the source link in your plan.',
      },
    ],
  },
  'recipe': {
    'title': 'Tortilla for a slow lunch',
    'servings': 4,
    'time': '30 min',
    'ingredients': [
      {'qty': 500, 'unit': 'g', 'name': 'potatoes, thinly sliced'},
      {'qty': 6, 'name': 'eggs'},
      {'qty': 2, 'unit': 'tbsp', 'name': 'olive oil'},
      {'qty': 0.5, 'unit': 'tsp', 'name': 'salt'},
      {'qty': 'to taste', 'name': 'black pepper'},
    ],
    'steps': [
      'Cook the potatoes gently in olive oil until soft.',
      'Beat the eggs with salt, then fold in the potatoes.',
      'Cook over a low heat, turn carefully and let it rest before serving.',
    ],
  },
  'event': {
    ...mediaExamples['event']!,
    'title': 'Morning coastal walk',
    'notes':
        'Bring water and a light layer. Meet at the point agreed in our chat.',
    'url': 'https://example.org/our-walk',
  },
  'links': {
    'items': [
      {
        'title': 'Tenerife visitor guide',
        'url': 'https://www.webtenerife.com/',
        'description': 'Start with the island visitor guide.',
      },
      {
        'title': 'Our saved walking route',
        'url': 'https://example.org/our-route',
        'description': 'Representative source shared in this sample chat.',
      },
    ],
  },
};

void main() {
  final index = <String>[
    '# Media blocks',
    '',
    'Representative fixtures. No live availability or image provenance is claimed.',
    'Remote images keep the shipped tap-to-load consent step.',
    '',
  ];
  setUpAll(() async {
    await initTestPreferences();
    await loadDesignGoldenFonts();
  });
  tearDownAll(() {
    Directory(_output).createSync(recursive: true);
    File('$_output/index.md').writeAsStringSync('${index.join('\n')}\n');
  });

  for (final brightness in Brightness.values) {
    for (final width in [390.0, 760.0]) {
      for (final entry in _examples.entries) {
        final name = '${entry.key}_${brightness.name}_${width.toInt()}';
        testWidgets(name, (tester) async {
          tester.view.physicalSize = Size(width, 1200);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          final payload = {'type': entry.key, ...entry.value};
          if (entry.key == 'gallery') {
            payload['images'] = List.generate(
              8,
              (i) => {
                'url': 'https://example.org/coast-$i.png',
                'caption': 'Tenerife coast ${i + 1}',
              },
            );
          }
          final theme = AppTheme.fromSeed(
            AccentPresets.defaultSeed,
            brightness,
          );
          await tester.pumpWidget(
            createTestApp(
              overrides: const [],
              theme: theme,
              child: Scaffold(
                body: SingleChildScrollView(
                  child: RepaintBoundary(
                    key: _capture,
                    child: ColoredBox(
                      color: theme.extension<AppChroma>()!.canvas,
                      child: Padding(
                        padding: const EdgeInsets.all(AppSpacing.l),
                        child: UiBlockView(
                          block: parseUiBlock(jsonEncode(payload)),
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
          final boundary = tester.renderObject<RenderRepaintBoundary>(
            find.byKey(_capture),
          );
          await tester.runAsync(() async {
            final image = await boundary.toImage(pixelRatio: 2);
            try {
              await writeScreenshotPng(image, '$_output/$name.png');
              index.add(
                '- [$name]($name.png) — ${image.width} × ${image.height}',
              );
            } finally {
              image.dispose();
            }
          });
        });
      }
    }
  }
}
