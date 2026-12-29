// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/layout_class.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_message_segments.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_skeleton.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_unavailable.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_view.dart';
import '../helpers/design_golden_harness.dart';
import '../helpers/screenshot_capture.dart';
import '../widget/chat/ui_blocks_fixtures.dart';
import '../widget/chat/ui_blocks_info_fixtures.dart';

const _output = 'build/blocks_info';
const _captureKey = ValueKey('blocks-info');
Future<void> _loadFonts() => loadDesignGoldenFonts();
Map<String, String> _fixtures() => {
  for (final entry in infoBlockPayloads.entries)
    entry.key:
        'Representative trip notes.\n\n```ui\n${jsonEncode(entry.value)}\n```',
  for (final kind in ['tip', 'note', 'important', 'success'])
    'callout_$kind':
        '```ui\n${jsonEncode({...infoBlockPayloads['callout']!, 'kind': kind})}\n```',
  for (final entry in uiBlockSources.entries.where((e) => e.key != 'compare'))
    entry.key: '```ui\n${entry.value}\n```',
};

void main() {
  final index = <String>[
    '# Info and decision block screenshots',
    '',
    'Representative fixtures through the shipped TextBubble. '
        'Default deep-navy accent, English, text scale 1, DPR 2. '
        '390 = phone, 760 = desktop. Full answer height; '
        'native inner scrolling stays intact. No committed goldens.',
    '',
    'Representative fixture data; no live prices, ratings or schedules claimed. '
        'Covers approved mockup section 4 and the restyled v1 cards.',
    '',
  ];
  final failures = <String>[];
  setUpAll(_loadFonts);
  tearDownAll(() async {
    await Directory(_output).create(recursive: true);
    await File('$_output/index.md').writeAsString(
      [
        ...index,
        '',
        '## Render errors',
        '',
        if (failures.isEmpty) 'None.' else ...failures,
        '',
      ].join('\n'),
    );
  });
  for (final brightness in Brightness.values) {
    for (final width in [390, 760]) {
      for (final entry in _fixtures().entries) {
        final name = '${brightness.name}_${width}_${entry.key}';
        testWidgets(name, (tester) async {
          final segments = splitUiSegments(entry.value);
          final blocks = segments.whereType<UiBlockSegment>().toList();
          if (entry.key != 'visual_invalid') {
            expect(
              blocks.map((s) => s.block).whereType<UiBlockInvalid>(),
              isEmpty,
            );
          }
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
                    key: _captureKey,
                    child: ColoredBox(
                      color: context.chroma.canvas,
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            TextBubble.content(
                              content: entry.value,
                              isUser: false,
                              // Mirrors the newest completed answer. No database
                              // or network access is needed.
                              onUiBlockSend: (_) async => true,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(find.byType(UiBlockView), findsNWidgets(blocks.length));
          expect(
            find.byType(UiBlockUnavailable),
            entry.key == 'visual_invalid' ? findsOneWidget : findsNothing,
          );
          expect(
            find.byType(UiBlockSkeleton),
            entry.key == 'visual_pending' ? findsOneWidget : findsNothing,
          );
          final errors = <String>[];
          for (
            var error = tester.takeException();
            error != null;
            error = tester.takeException()
          ) {
            errors.add(error.toString());
          }
          final boundary = tester.renderObject<RenderRepaintBoundary>(
            find.byKey(_captureKey),
          );
          // Engine image callbacks run on real time. Join the entire capture
          // through runAsync so the binding drains its fake-clock microtasks.
          final dimensions = await tester.runAsync(() async {
            final image = await boundary.toImage(pixelRatio: 2);
            try {
              expect(image.width, width * 2);
              await writeScreenshotPng(image, '$_output/$name.png');
              return '${image.width}×${image.height}';
            } finally {
              image.dispose();
            }
          });
          index.add('- [$name.png]($name.png) — $dimensions px');
          failures.addAll(errors.map((error) => '- $name: $error'));
          expect(errors, isEmpty, reason: 'See $_output/$name.png');
        });
      }
    }
  }
}
