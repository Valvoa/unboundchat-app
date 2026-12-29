// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_calc_engine.dart';

void main() {
  final block =
      parseUiBlock('''{
    "type":"calc", "inputs":[
      {"id":"x","label":"X","min":0,"max":10,"default":3,"step":1}],
    "outputs":[
      {"label":"Twice","formula":"x*2","unit":"kg"},
      {"label":"Whole","formula":"x/3","decimals":0},
      {"label":"Precise","formula":"x/3","decimals":6},
      {"label":"Bad","formula":"x/0"}]
  }''')
          as UiCalcBlock;
  test('defaults, output order, decimals and invalid arithmetic', () {
    expect(evaluateUiCalc(block, {}), ['6.00', '1', '1.000000', '—']);
    expect(evaluateUiCalc(block, {'x': 1}), ['2.00', '0', '0.333333', '—']);
  });
  test('inputs clamp at both bounds without changing supplied values', () {
    final values = <String, num>{'x': -1};
    expect(evaluateUiCalc(block, values).first, '0.00');
    expect(values['x'], -1);
    expect(evaluateUiCalc(block, {'x': 11}).first, '20.00');
    expect(evaluateUiCalc(block, {'x': double.infinity}).first, '20.00');
    expect(evaluateUiCalc(block, {'x': double.negativeInfinity}).first, '0.00');
    expect(evaluateUiCalc(block, {'x': 1.25}).first, '2.50');
    expect(evaluateUiCalc(block, {'x': double.nan}), ['—', '—', '—', '—']);
  });
  test('overflow is an em dash and rounded negative zero loses its sign', () {
    final special =
        parseUiBlock('''{
      "type":"calc", "inputs":[{"id":"x","label":"X","min":-1,"max":1,"default":0}],
      "outputs":[{"label":"Huge","formula":"10^999"},
        {"label":"Small","formula":"x/1000"}]
    }''')
            as UiCalcBlock;
    expect(evaluateUiCalc(special, {'x': -1}), ['—', '0.00']);
  });
  test('only declared inputs are read and output lists cannot be mutated', () {
    expect(evaluateUiCalc(block, {'ignored': double.nan}).first, '6.00');
    expect(() => evaluateUiCalc(block, {}).add('bad'), throwsUnsupportedError);
  });
}
