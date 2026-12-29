// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/features/settings/presentation/widgets/stats_charts.dart';

void main() {
  test('message totals keep grouping with their plural label', () {
    expect(AppLocalizationsEn().syncProgressMessages(1749), '1,749 messages');
  });

  testWidgets('compact tokens use one decimal', (tester) async {
    late BuildContext ctx;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) {
            ctx = context;
            return const SizedBox();
          },
        ),
      ),
    );
    expect(StatsNumberFormat.tokens(ctx, 2160), '2.2K');
    expect(StatsNumberFormat.tokens(ctx, 2199), '2.2K');
  });

  testWidgets('spend uses cents and keeps tiny charges visible', (
    tester,
  ) async {
    late BuildContext ctx;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) {
            ctx = context;
            return const SizedBox();
          },
        ),
      ),
    );
    expect(StatsNumberFormat.money(ctx, 8.1799), r'$8.18');
    expect(StatsNumberFormat.money(ctx, 0.0001), r'<$0.01');
    expect(StatsNumberFormat.money(ctx, 0), r'$0.00');
    expect(StatsNumberFormat.money(ctx, 0.005), r'$0.01');
  });

  final today = DateTime(2026, 9, 28);
  final activity = {today: 10};

  Future<void> showChart(WidgetTester tester, {bool reduced = false}) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: MediaQuery(
          data: MediaQueryData(disableAnimations: reduced),
          child: Scaffold(
            body: PixelActivityChart(data: activity, today: today),
          ),
        ),
      ),
    );
  }

  double cellOpacity(WidgetTester tester) => tester
      .widget<Opacity>(
        find.descendant(
          of: find.byKey(const ValueKey('chart_cell_0_0')),
          matching: find.byType(Opacity),
        ),
      )
      .opacity;

  testWidgets('activity cells enter and settle', (tester) async {
    await showChart(tester);
    expect(cellOpacity(tester), 0);
    await tester.pump(const Duration(milliseconds: 1200));
    expect(cellOpacity(tester), 1);
  });

  testWidgets('reduced motion shows settled cells on the first frame', (
    tester,
  ) async {
    await showChart(tester, reduced: true);
    expect(cellOpacity(tester), 1);
  });

  test('pixel chart rounds each column to fourteen cells', () {
    expect(PixelActivityChart.cellCount(0, 100), 0);
    expect(PixelActivityChart.cellCount(25, 100), 4);
    expect(PixelActivityChart.cellCount(50, 100), 7);
    expect(PixelActivityChart.cellCount(100, 100), 14);
    expect(PixelActivityChart.cellCount(0, 0), 0);
  });

  test('provider names use the display form', () {
    expect(providerDisplayName('openai'), 'OpenAI');
    expect(providerDisplayName('meta-llama'), 'Meta Llama');
    expect(providerDisplayName('self-hosted'), 'Self-hosted');
  });

  testWidgets('stat count reaches exact value and starts again on change', (
    tester,
  ) async {
    var value = 178480;
    late StateSetter update;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) {
              update = setState;
              return CountUpStatNumber(value: value);
            },
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 900));
    expect(find.text('178,480'), findsOneWidget);

    update(() => value = 24);
    await tester.pump();
    expect(find.text('0'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 900));
    expect(find.text('24'), findsOneWidget);
  });
}
