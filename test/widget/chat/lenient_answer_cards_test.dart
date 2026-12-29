// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/types/chart/ui_chart.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/types/score/ui_score.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_unavailable.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_view.dart';

import '../../helpers/test_app.dart';
import '../../unit/features/chat/ui_blocks/eval_rejection_fixtures.dart';

void main() {
  for (final dark in [false, true]) {
    for (final type in ['chart', 'score']) {
      testWidgets(
        'exact rejected $type renders in ${dark ? 'dark' : 'light'}',
        (tester) async {
          final semantics = tester.ensureSemantics();
          try {
            await tester.pumpWidget(
              createTestApp(
                overrides: const [],
                theme: dark ? AppTheme.dark : AppTheme.light,
                child: Scaffold(
                  body: SingleChildScrollView(
                    child: UiBlockView(block: parseUiBlock(evalSource(type))),
                  ),
                ),
              ),
            );
            await tester.pump();
            expect(find.byType(UiBlockUnavailable), findsNothing);
            expect(
              find.byType(type == 'chart' ? UiChart : UiScore),
              findsOneWidget,
            );
            if (type == 'chart') {
              expect(
                find.bySemanticsLabel(RegExp('Заказы: Январь 12 заказов')),
                findsOneWidget,
              );
            } else {
              expect(find.text('Тенерифе'), findsOneWidget);
            }
            expect(tester.takeException(), isNull);
          } finally {
            semantics.dispose();
          }
        },
      );
    }
  }

  testWidgets('a date-only kickoff shows the day without a midnight time', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: UiBlockView(
            block: parseUiBlock(
              '{"type":"score","status":"scheduled","start":"2026-10-25",'
              '"home":{"name":"Tenerife"},"away":{"name":"Levante"}}',
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.byType(UiScore), findsOneWidget);
    expect(find.textContaining('2026'), findsWidgets);
    expect(find.textContaining('00:00'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
