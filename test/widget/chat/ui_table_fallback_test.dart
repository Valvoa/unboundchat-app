// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/code_bubble.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_view.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_unavailable.dart';

import '../../helpers/test_app.dart';
import '../../unit/features/chat/ui_blocks/large_table_fixture.dart';

void main() {
  Future<void> pump(WidgetTester tester, String source) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: SingleChildScrollView(
            child: UiBlockView(block: parseUiBlock(source)),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  for (final limit in ['rows', 'bytes']) {
    testWidgets('table above $limit limit keeps first rows readable', (
      tester,
    ) async {
      final source = limit == 'rows'
          ? largeTableSource(rows: 101)
          : largeTableSource().padRight(512 * 1024 + 1);
      await pump(tester, source);
      expect(find.text('Preview truncated'), findsOneWidget);
      expect(find.byType(UiBlockUnavailable), findsNothing);
      final preview = tester
          .widget<SelectableText>(find.byType(SelectableText))
          .data!;
      expect(preview, contains('Reference | Customer | Destination'));
      expect(preview, contains('ORDER-001'));
      expect(preview, contains('ORDER-020'));
      expect(preview, isNot(contains('ORDER-021')));
      expect(find.text('Source'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('source stays complete and can be opened with the keyboard', (
    tester,
  ) async {
    final source = jsonEncode({
      'type': 'table',
      'columns': [
        {'label': 'Reference'},
      ],
      'rows': List.generate(101, (i) => ['ORDER-$i']),
    });
    await pump(tester, source);
    expect(find.byType(CodeBubble), findsNothing);
    await tester.ensureVisible(find.text('Source'));
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(tester.widget<CodeBubble>(find.byType(CodeBubble)).code, source);
    expect(tester.takeException(), isNull);
  });

  for (final width in [320.0, 800.0, 1400.0]) {
    for (final brightness in Brightness.values) {
      testWidgets(
        'table text fallback fits $width $brightness with large type',
        (tester) async {
          await tester.binding.setSurfaceSize(Size(width, 900));
          addTearDown(() => tester.binding.setSurfaceSize(null));
          final semantics = tester.ensureSemantics();
          try {
            for (final accent in [
              AccentPresets.all.first,
              AccentPresets.all[5],
            ]) {
              await tester.pumpWidget(
                createTestApp(
                  overrides: const [],
                  theme: AppTheme.fromSeed(accent.color, brightness),
                  child: MediaQuery(
                    data: const MediaQueryData(
                      textScaler: TextScaler.linear(2),
                      disableAnimations: true,
                    ),
                    child: Scaffold(
                      body: SingleChildScrollView(
                        child: UiBlockView(
                          block: parseUiBlock(largeTableSource(rows: 101)),
                        ),
                      ),
                    ),
                  ),
                ),
              );
              await tester.pump();
              expect(find.text('Preview truncated'), findsOneWidget);
              expect(find.byType(SelectableText), findsOneWidget);
              expect(tester.takeException(), isNull);
            }
          } finally {
            semantics.dispose();
          }
        },
      );
    }
  }

  testWidgets('malformed table and other rejected kinds stay unavailable', (
    tester,
  ) async {
    for (final source in [
      '{"type":"table","rows":[',
      largeTableSource().replaceFirst('"ORDER-001"', 'true'),
      jsonEncode({
        'type': 'stats',
        'items': List.filled(5, {'label': 'A', 'value': '1'}),
      }),
    ]) {
      await pump(tester, source);
      expect(find.byType(UiBlockUnavailable), findsOneWidget);
      expect(find.text("Couldn't display this visual"), findsOneWidget);
      expect(find.text('Preview truncated'), findsNothing);
    }
  });
}
