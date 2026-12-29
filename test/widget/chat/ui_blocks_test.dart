// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_surface.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_choices.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_form.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_calc.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_table.dart';

import '../../helpers/test_app.dart';
import 'ui_blocks_fixtures.dart';
import '../../unit/features/chat/ui_blocks/large_table_fixture.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_view.dart';

void main() {
  Future<void> pump(WidgetTester tester, Widget child) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: SingleChildScrollView(child: UiBlockSurface(child: child)),
        ),
      ),
    );
    await tester.pump();
  }

  testWidgets('60-row CSV visual renders every row as a native table', (
    tester,
  ) async {
    await pump(tester, UiBlockView(block: parseUiBlock(largeTableSource())));
    expect(find.byType(UiTable), findsOneWidget);
    expect(
      tester.widget<DataTable>(find.byType(DataTable)).rows,
      hasLength(60),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('choice sends reply or label and null callback disables', (
    tester,
  ) async {
    final block = UiChoicesBlock(
      options: const [
        UiChoiceOption(label: 'One', reply: 'First'),
        UiChoiceOption(label: 'Two'),
      ],
    );
    final sent = <String>[];
    await pump(
      tester,
      UiChoices(
        block: block,
        onSend: (text) async {
          sent.add(text);
          return true;
        },
      ),
    );
    await tester.tap(find.text('One'));
    await tester.pump();
    await tester.tap(find.text('Two'));
    expect(sent, ['First']);
    await pump(tester, UiChoices(block: block));
    expect(
      tester
          .widgetList<OutlinedButton>(find.byType(OutlinedButton))
          .every((button) => button.onPressed == null),
      isTrue,
    );
  });

  testWidgets('choice blocks duplicate taps and stays usable after refusal', (
    tester,
  ) async {
    final pending = Completer<bool>();
    var calls = 0;
    await pump(
      tester,
      UiChoices(
        block: UiChoicesBlock(
          options: const [
            UiChoiceOption(label: 'Retry'),
            UiChoiceOption(label: 'Other'),
          ],
        ),
        onSend: (_) {
          calls++;
          return pending.future;
        },
      ),
    );
    await tester.tap(find.text('Retry'));
    await tester.pump();
    await tester.tap(find.text('Other'));
    expect(calls, 1);
    pending.complete(false);
    await tester.pump();
    expect(
      tester
          .widget<OutlinedButton>(find.widgetWithText(OutlinedButton, 'Retry'))
          .onPressed,
      isNotNull,
    );
  });

  testWidgets('form requires a valid number and composes one reply', (
    tester,
  ) async {
    final block = UiFormBlock(
      title: 'Plan',
      fields: [
        UiFormField(
          id: 'count',
          label: 'Count',
          kind: UiFormFieldKind.number,
          min: 1,
          max: 10,
          isRequired: true,
        ),
      ],
    );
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
    );
    expect(
      tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
      isNull,
    );
    await tester.enterText(find.byType(TextFormField), '20');
    await tester.pump();
    expect(
      tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
      isNull,
    );
    await tester.enterText(find.byType(TextFormField), '4');
    await tester.pump();
    await tester.tap(find.byType(FilledButton));
    expect(sent, ['Plan\nCount: 4']);
  });

  testWidgets('calculator slider updates output and numeric field', (
    tester,
  ) async {
    final block =
        parseUiBlock(
              '{"type":"calc","inputs":[{"id":"x","label":"Input","min":0,"max":10,"default":2}],"outputs":[{"label":"Double","formula":"x*2"}]}',
            )
            as UiCalcBlock;
    await pump(tester, UiCalc(block: block));
    expect(find.text('4.00'), findsOneWidget);
    tester.widget<Slider>(find.byType(Slider)).onChanged!(5);
    await tester.pump();
    expect(find.text('10.00'), findsOneWidget);
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      '5',
    );
  });

  testWidgets('table cycles ascending descending and source order', (
    tester,
  ) async {
    final block = UiTableBlock(
      columns: const [UiTableColumn(label: 'Count')],
      rows: [
        [3],
        [1],
        [2],
      ],
    );
    await pump(tester, UiTable(block: block));
    List<int> order() => tester
        .widget<DataTable>(find.byType(DataTable))
        .rows
        .map((row) => (row.key! as ValueKey<int>).value)
        .toList();
    expect(order(), [0, 1, 2]);
    for (final expected in [
      [1, 2, 0],
      [0, 2, 1],
      [0, 1, 2],
    ]) {
      await tester.tap(find.byTooltip('Count'));
      await tester.pump();
      expect(order(), expected);
    }
  });
  testWidgets(
    'calculator empty and nonfinite edits restore the last valid value',
    (tester) async {
      final block =
          parseUiBlock(
                '{"type":"calc","inputs":[{"id":"x","label":"Input","min":0,"max":10,"step":1,"default":2}],"outputs":[{"label":"Double","formula":"x*2"}]}',
              )
              as UiCalcBlock;
      await pump(tester, UiCalc(block: block));
      await tester.enterText(find.byType(TextField), '7');
      for (final invalid in ['', 'NaN', 'Infinity', '-Infinity', 'oops']) {
        await tester.enterText(find.byType(TextField), invalid);
        tester.widget<TextField>(find.byType(TextField)).onEditingComplete!();
        await tester.pump();
        expect(
          tester.widget<TextField>(find.byType(TextField)).controller!.text,
          '7',
        );
        expect(tester.widget<Slider>(find.byType(Slider)).value, 7);
        expect(find.text('14.00'), findsOneWidget);
      }
      await tester.enterText(find.byType(TextField), '100');
      tester.widget<TextField>(find.byType(TextField)).onEditingComplete!();
      await tester.pump();
      expect(tester.widget<Slider>(find.byType(Slider)).value, 10);
    },
  );
  testWidgets('historical form disables every control', (tester) async {
    await pump(
      tester,
      SizedBox(
        width: 320,
        child: UiForm(block: fixtureBlock('form') as UiFormBlock),
      ),
    );
    expect(
      tester
          .widgetList<TextFormField>(find.byType(TextFormField))
          .every((field) => !field.enabled),
      isTrue,
    );
    expect(
      tester
          .widget<DropdownButtonFormField<String>>(
            find.byType(DropdownButtonFormField<String>),
          )
          .onChanged,
      isNull,
    );
    expect(
      tester.widget<SwitchListTile>(find.byType(SwitchListTile)).onChanged,
      isNull,
    );
    expect(tester.widget<Slider>(find.byType(Slider)).onChanged, isNull);
    expect(
      tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
      isNull,
    );
  });
  testWidgets(
    'form keeps select slider toggle and optional values in one reply',
    (tester) async {
      final block =
          parseUiBlock(
                '{"type":"form","title":"Trip","fields":[{"id":"route","label":"Route","kind":"select","options":["Rail","Road"],"default":"Rail"},{"id":"days","label":"Days","kind":"slider","min":1,"max":7,"default":3,"unit":"d"},{"id":"return","label":"Return","kind":"toggle","default":true},{"id":"note","label":"Note","kind":"text"}]}',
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
      );
      await tester.tap(find.byType(FilledButton));
      expect(sent, ['Trip\nRoute: Rail\nDays: 3 d\nReturn: Yes']);
    },
  );
  testWidgets('calculator supports finite endpoints whose span overflows', (
    tester,
  ) async {
    final block =
        parseUiBlock(
              '{"type":"calc","inputs":[{"id":"x","label":"Input","min":-1e308,"max":1e308,"step":1e-300,"default":0}],"outputs":[{"label":"Value","formula":"x"}]}',
            )
            as UiCalcBlock;
    await pump(tester, UiCalc(block: block));
    tester.widget<Slider>(find.byType(Slider)).onChanged!(0.5);
    await tester.pump();
    expect(tester.widget<Slider>(find.byType(Slider)).value, 0.5);
    expect(tester.takeException(), isNull);
  });
}
