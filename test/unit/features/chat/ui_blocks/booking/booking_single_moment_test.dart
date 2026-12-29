// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/types/booking/booking.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_invalid.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';

void main() {
  Map<String, Object?> carReturn({required String end}) => {
    'type': 'booking',
    'kind': 'car',
    'title': 'DemoCar Demoport — car return',
    'start': '2027-02-16T08:40:00+01:00',
    'end': end,
  };

  test('an end equal to the start is a single moment, not an error', () {
    // GPT-6.1 Sol wrote exactly this for a car return in the 1.5.168 eval.
    final block = parseUiBlock(
      jsonEncode(carReturn(end: '2027-02-16T08:40:00+01:00')),
    );
    expect(block, isA<UiBookingBlock>());
    expect((block as UiBookingBlock).end, isNull);
  });

  test('an end before the start is still rejected', () {
    final block = parseUiBlock(
      jsonEncode(carReturn(end: '2027-02-16T07:40:00+01:00')),
    );
    expect(block, isA<UiBlockInvalid>());
  });
}
