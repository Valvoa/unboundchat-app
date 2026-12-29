// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_view.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/types/tabs/inline_answer.dart';

import '../../fixtures/media_blocks.dart';
import '../../helpers/test_app.dart';

void main() {
  for (final width in [320.0, 390.0, 760.0]) {
    for (final brightness in Brightness.values) {
      testWidgets(
        'media blocks at $width ${brightness.name} handle scale, RTL and accent extremes',
        (tester) async {
          tester.view.physicalSize = Size(width, 1400);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          for (final accent in AccentPresets.all.map(
            (preset) => preset.color,
          )) {
            for (final rtl in [false, true]) {
              for (final entry in mediaExamples.entries) {
                final block = parseUiBlock(
                  jsonEncode({
                    'type': entry.key,
                    ...entry.value,
                    'title':
                        'A long title that must stay readable in a small window',
                  }),
                );
                await tester.pumpWidget(
                  createTestApp(
                    overrides: const [],
                    locale: Locale(rtl ? 'ar' : 'en'),
                    theme: AppTheme.fromSeed(accent, brightness),
                    child: Scaffold(
                      body: MediaQuery(
                        data: const MediaQueryData(
                          textScaler: TextScaler.linear(2),
                          disableAnimations: true,
                        ),
                        child: Directionality(
                          textDirection: rtl
                              ? TextDirection.rtl
                              : TextDirection.ltr,
                          child: SingleChildScrollView(
                            child: UiBlockView(
                              key: ValueKey((entry.key, rtl, accent)),
                              block: block,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                );
                await tester.pumpAndSettle();
                expect(
                  tester.takeException(),
                  isNull,
                  reason: '${entry.key} $width $rtl',
                );
              }
            }
          }
        },
      );
    }
  }

  testWidgets('tabs and FAQ support keyboard focus with reduced motion', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();

    try {
      for (final type in ['tabs', 'faq']) {
        await tester.pumpWidget(
          createTestApp(
            overrides: const [],
            child: Scaffold(
              body: MediaQuery(
                data: const MediaQueryData(disableAnimations: true),
                child: UiBlockView(
                  key: ValueKey(type),
                  block: parseUiBlock(
                    jsonEncode({'type': type, ...mediaExamples[type]!}),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
        if (type == 'faq') expect(find.byType(UiInlineAnswer), findsNothing);
        expect(tester.takeException(), isNull);
      }
    } finally {
      semantics.dispose();
    }
  });
}
