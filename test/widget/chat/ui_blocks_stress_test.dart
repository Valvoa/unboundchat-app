// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_view.dart';
import '../../helpers/test_app.dart';
import 'ui_blocks_fixtures.dart';

Object? _longLabels(Object? value) {
  const labels = {
    'title',
    'label',
    'name',
    'prompt',
    'subtitle',
    'badge',
    'note',
    'detail',
    'meta',
  };
  if (value is List) return value.map(_longLabels).toList();
  if (value is Map<String, dynamic>) {
    return value.map(
      (key, value) => MapEntry(
        key,
        labels.contains(key) && value is String
            ? List.filled(10, '$value long label').join(' ')
            : _longLabels(value),
      ),
    );
  }
  return value;
}

void main() {
  testWidgets('twelve columns scroll with a visible scrollbar', (tester) async {
    await tester.binding.setSurfaceSize(const Size(412, 915));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      createTestApp(
        overrides: [],
        child: Scaffold(
          body: UiBlockView(
            block: UiTableBlock(
              columns: List.generate(
                12,
                (i) => UiTableColumn(label: 'Column $i'),
              ),
              rows: [List.generate(12, (i) => 'Value $i')],
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    final bar = tester.widget<Scrollbar>(find.byType(Scrollbar));
    expect(bar.thumbVisibility, isTrue);
    expect(bar.controller!.position.maxScrollExtent, greaterThan(0));
    await tester.dragFrom(
      tester.getCenter(find.byType(Scrollbar)),
      const Offset(-180, 0),
    );
    await tester.pumpAndSettle();
    expect(bar.controller!.offset, greaterThan(0));
    expect(tester.takeException(), isNull);
  });

  for (final brightness in Brightness.values) {
    for (final width in [320.0, 900.0]) {
      testWidgets('long labels $brightness at $width and 1.5 text scale', (
        tester,
      ) async {
        await tester.binding.setSurfaceSize(Size(width, 1000));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        for (final accent in [AccentPresets.all.first, AccentPresets.all[5]]) {
          for (final entry in uiBlockSources.entries) {
            final source = jsonEncode(_longLabels(jsonDecode(entry.value)));
            await tester.pumpWidget(
              createTestApp(
                overrides: [],
                theme: AppTheme.fromSeed(accent.color, brightness),
                child: MediaQuery(
                  data: const MediaQueryData(
                    textScaler: TextScaler.linear(1.5),
                    disableAnimations: true,
                  ),
                  child: Scaffold(
                    body: SingleChildScrollView(
                      child: UiBlockView(
                        key: ValueKey(entry.key),
                        block: parseUiBlock(source),
                        onSend: (_) async => true,
                      ),
                    ),
                  ),
                ),
              ),
            );
            await tester.pump();
            expect(
              tester.takeException(),
              isNull,
              reason: '${entry.key} ${accent.name}',
            );
          }
        }
      });
    }
  }
}
