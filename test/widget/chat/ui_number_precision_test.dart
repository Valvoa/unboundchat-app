// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_validation.dart'
    as validation;
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_calc.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_form.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_number_slider.dart';

import '../../helpers/test_app.dart';

void main() {
  test('accepted finite numbers round trip through input display', () {
    for (final source in [
      '0',
      '-0.0',
      '0.000001',
      '-2.123456789012345',
      '0.12345678901234568',
      '5e-324',
      '1.7976931348623157e308',
    ]) {
      final value = validation.number(source);
      for (final step in [null, 1.0, 0.000001, 1e-7]) {
        final text = formatUiInputNumber(
          value,
          min: -double.maxFinite,
          max: double.maxFinite,
          defaultValue: value,
          step: step,
        );
        final displayed = double.parse(text);
        expect(displayed, value, reason: '$source, step=$step: $text');
        expect(displayed.isNegative, value.isNegative);
      }
    }
  });

  testWidgets('calculator text and semantics preserve fine input precision', (
    tester,
  ) async {
    final block =
        parseUiBlock(
              '{"type":"calc","inputs":[{"id":"x","label":"Input",'
              '"min":0,"max":1,"default":0.123456,"step":0.000001}],'
              '"outputs":[{"label":"Result","formula":"x"}]}',
            )
            as UiCalcBlock;
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(body: UiCalc(block: block)),
      ),
    );
    void expectDisplay() {
      final slider = tester.widget<Slider>(find.byType(Slider));
      expect(double.parse(slider.label!), slider.value);
      expect(
        double.parse(slider.semanticFormatterCallback!(slider.value)),
        slider.value,
      );
      expect(
        double.parse(
          tester.widget<TextField>(find.byType(TextField)).controller!.text,
        ),
        slider.value,
      );
    }

    expectDisplay();
    tester.widget<Slider>(find.byType(Slider)).onChanged!(0.654321);
    await tester.pump();
    expectDisplay();
  });

  testWidgets('form displays the fine value it sends', (tester) async {
    final block =
        parseUiBlock(
              '{"type":"form","fields":[{"id":"x","label":"Input",'
              '"kind":"slider","min":0,"max":1,"default":0.123456}]}',
            )
            as UiFormBlock;
    final sent = <String>[];
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: UiForm(
            block: block,
            onSend: (text) async {
              sent.add(text);
              return true;
            },
          ),
        ),
      ),
    );
    expect(find.text('Input: 0.123456'), findsOneWidget);
    final slider = tester.widget<Slider>(find.byType(Slider));
    expect(double.parse(slider.label!), slider.value);
    expect(slider.semanticFormatterCallback!(slider.value), '0.123456');
    await tester.tap(find.byType(FilledButton));
    await tester.pump();
    expect(sent.single, contains('Input: 0.123456'));
  });
}
