// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_shell.dart';

void main() {
  test('label kickers are uppercased', () {
    expect(uiBlockKickerText('Trip notes'), 'TRIP NOTES');
    expect(uiBlockKickerText('AEMET'), 'AEMET');
    expect(uiBlockKickerText('Tenerife'), 'TENERIFE');
  });

  test('value kickers keep their case so units stay correct', () {
    expect(uiBlockKickerText('≈ 7 h'), '≈ 7 h');
    expect(uiBlockKickerText('30 min'), '30 min');
    expect(uiBlockKickerText('2 / 5'), '2 / 5');
  });
}
