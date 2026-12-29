// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:unboundchat/core/config/spacing.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/typography.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_calc.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_compare.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_form.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_number_slider.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_stats.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_steps.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_table.dart';

import '../../helpers/test_app.dart';
import 'ui_blocks_fixtures.dart';

void main() {
  Future<void> pump(WidgetTester tester, Widget child, double width) async {
    tester.view.physicalSize = const Size(1100, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(width: width, child: child),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
  }

  test('input precision preserves values and trims zeros', () {
    String display(
      double value,
      double? step, {
      double min = 0,
      double initial = 1,
    }) => formatUiInputNumber(
      value,
      min: min,
      max: 10,
      defaultValue: initial,
      step: step,
    );
    expect(display(2, 1), '2');
    expect(display(2.5, .25), '2.5');
    expect(display(2.125, .125), '2.125');
    expect(display(2.123456, .000001), '2.123456');
    expect(display(2.123456, 1e-7), '2.123456');
    expect(display(2.5, null), '2.5');
    expect(display(2, .01), '2');
  });

  test('input precision includes the origin, endpoints, default and value', () {
    for (final (value, min, max, initial, step, expected) in [
      (0.5, 0.5, 10.5, 0.5, 1.0, '0.5'),
      (1.5, 0.5, 10.5, 0.5, 1.0, '1.5'),
      (1.125, 0.125, 10.0, 1.0, 1.0, '1.125'),
      (10.25, 0.0, 10.25, 1.0, 1.0, '10.25'),
      (1.25, 0.0, 10.0, 1.25, 1.0, '1.25'),
      (1.75, 0.0, 10.0, 1.0, 1.0, '1.75'),
      (-1.5, -2.5, 10.5, -0.5, 1.0, '-1.5'),
      (0.15, 0.05, 10.0, 0.05, 0.1, '0.15'),
    ]) {
      expect(
        formatUiInputNumber(
          value,
          min: min,
          max: max,
          defaultValue: initial,
          step: step,
        ),
        expected,
      );
    }
  });

  testWidgets('calculator displays fractional values with an integral step', (
    tester,
  ) async {
    final block =
        parseUiBlock(
              '{"type":"calc","inputs":[{"id":"x","label":"Input",'
              '"min":0.5,"max":10.5,"default":0.5,"step":1}],'
              '"outputs":[{"label":"Double","formula":"x*2"}]}',
            )
            as UiCalcBlock;
    await pump(tester, UiCalc(block: block), 380);
    for (final value in [0.5, 1.5, 10.5]) {
      tester.widget<Slider>(find.byType(Slider)).onChanged!(value);
      await tester.pump();
      final slider = tester.widget<Slider>(find.byType(Slider));
      expect(slider.value, value);
      expect(slider.label, '$value');
      expect(slider.semanticFormatterCallback!(value), '$value');
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        '$value',
      );
      expect(find.text((value * 2).toStringAsFixed(2)), findsOneWidget);
    }
    await tester.enterText(find.byType(TextField), '2,5');
    tester.widget<TextField>(find.byType(TextField)).onEditingComplete!();
    await tester.pump();
    expect(tester.widget<Slider>(find.byType(Slider)).value, 2.5);
    expect(find.text('5.00'), findsOneWidget);
  });

  testWidgets('form slider labels match fractional saved values', (
    tester,
  ) async {
    final block =
        parseUiBlock(
              '{"type":"form","fields":[{"id":"days","label":"Days",'
              '"kind":"slider","min":0.5,"max":10.5,"default":0.5,"step":1}]}',
            )
            as UiFormBlock;
    final sent = <String>[];
    await pump(
      tester,
      UiForm(
        block: block,
        onSend: (text) async {
          sent.add(text);
          return true;
        },
      ),
      380,
    );
    expect(find.text('Days: 0.5'), findsOneWidget);
    tester.widget<Slider>(find.byType(Slider)).onChanged!(1.7);
    await tester.pump();
    final slider = tester.widget<Slider>(find.byType(Slider));
    expect(slider.value, 1.5);
    expect(slider.semanticFormatterCallback!(1.5), '1.5');
    expect(find.text('Days: 1.5'), findsOneWidget);
    await tester.tap(find.byType(FilledButton));
    await tester.pump();
    expect(sent.single, contains('Days: 1.5'));
  });

  for (final width in [380.0, 519.0, 520.0, 900.0]) {
    testWidgets('stats use equal top-aligned columns at $width', (
      tester,
    ) async {
      await pump(
        tester,
        UiStats(block: fixtureBlock('stats') as UiStatsBlock),
        width,
      );
      final labels = ['Time', 'Cost', 'Changes', 'Distance'];
      final positions = [
        for (final label in labels) tester.getTopLeft(find.text(label)),
      ];
      expect(positions[0].dy, positions[1].dy);
      expect(
        positions[2].dy,
        width < 520 ? greaterThan(positions[0].dy) : positions[0].dy,
      );
      final tiles = find.descendant(
        of: find.byType(Wrap),
        matching: find.byType(SizedBox),
      );
      final widths = tester
          .widgetList<SizedBox>(tiles)
          .map((tile) => tile.width)
          .whereType<double>()
          .toSet();
      expect(widths.length, 1);
      expect(
        tester.getTopLeft(find.text('Time')).dy,
        lessThan(tester.getTopLeft(find.text('2 h')).dy),
      );
    });
  }

  for (final width in [380.0, 900.0]) {
    testWidgets('compare keeps separate cards at $width with a text badge', (
      tester,
    ) async {
      await pump(
        tester,
        UiCompare(block: fixtureBlock('compare') as UiCompareBlock),
        width,
      );
      final first = tester.getRect(
        find.byKey(const ValueKey('compare-card-0')),
      );
      final second = tester.getRect(
        find.byKey(const ValueKey('compare-card-1')),
      );
      expect(second.left, greaterThan(first.right));
      expect(second.top, first.top);
      expect(second.width, closeTo(first.width, .01));
      final scroll = tester
          .stateList<ScrollableState>(find.byType(Scrollable))
          .singleWhere((state) => state.axisDirection == AxisDirection.right);
      expect(scroll.position.maxScrollExtent, width < 440 ? greaterThan(0) : 0);
      final badge = find.text('SUGGESTED');
      expect(
        tester.widget<Text>(badge).style!.fontSize,
        AppTypography.tagMono.fontSize,
      );
      expect(find.byType(Chip), findsNothing);
      expect(
        find.ancestor(of: badge, matching: find.byType(TextButton)),
        findsNothing,
      );
    });
  }

  testWidgets('numeric table headings stay near their right-aligned values', (
    tester,
  ) async {
    await pump(
      tester,
      UiTable(block: fixtureBlock('table') as UiTableBlock),
      900,
    );
    double inkRight(String label) {
      final paragraph = tester.renderObject<RenderParagraph>(
        find.descendant(of: find.text(label), matching: find.byType(RichText)),
      );
      final box = paragraph
          .getBoxesForSelection(
            TextSelection(baseOffset: 0, extentOffset: label.length),
          )
          .last;
      return paragraph.localToGlobal(Offset(box.right, 0)).dx;
    }

    expect(inkRight('COST'), greaterThan(inkRight('30') - AppLayout.hitTarget));
  });

  testWidgets('small tables fill width and wide tables still scroll', (
    tester,
  ) async {
    await pump(
      tester,
      UiTable(block: fixtureBlock('table') as UiTableBlock),
      900,
    );
    expect(tester.getSize(find.byType(DataTable)).width, 900);
    final roomy = tester
        .stateList<ScrollableState>(find.byType(Scrollable))
        .singleWhere((state) => state.axisDirection == AxisDirection.right);
    expect(roomy.position.maxScrollExtent, 0);
    expect(
      tester.widget<Scrollbar>(find.byType(Scrollbar)).thumbVisibility,
      false,
    );
    await pump(
      tester,
      UiTable(block: fixtureBlock('table') as UiTableBlock),
      100,
    );
    final horizontal = tester
        .widgetList<Scrollable>(find.byType(Scrollable))
        .singleWhere((w) => w.axisDirection == AxisDirection.right);
    final state = tester.state<ScrollableState>(find.byWidget(horizontal));
    expect(state.position.maxScrollExtent, greaterThan(0));
    expect(
      tester.widget<Scrollbar>(find.byType(Scrollbar)).thumbVisibility,
      true,
    );
    await tester.drag(find.byWidget(horizontal), const Offset(-80, 0));
    await tester.pumpAndSettle();
    expect(state.position.pixels, greaterThan(0));
  });

  testWidgets('step detail is smaller and muted', (tester) async {
    await pump(
      tester,
      UiSteps(block: fixtureBlock('steps') as UiStepsBlock),
      380,
    );
    final detail = tester.widget<Text>(find.text('Compare the travel times.'));
    expect(detail.style!.fontSize, AppTypography.supporting.fontSize);
    expect(
      detail.style!.color,
      tester.element(find.byType(UiSteps)).chroma.textSecondary,
    );
  });

  testWidgets('form slider shows whole days in text and semantics', (
    tester,
  ) async {
    await pump(
      tester,
      UiForm(
        block: fixtureBlock('form') as UiFormBlock,
        onSend: (_) async => true,
      ),
      380,
    );
    expect(find.text('Days: 1'), findsOneWidget);
    final slider = tester.widget<Slider>(find.byType(Slider));
    expect(slider.semanticFormatterCallback!(1), '1');
    slider.onChanged!(2);
    await tester.pump();
    expect(find.text('Days: 2'), findsOneWidget);
  });
}
