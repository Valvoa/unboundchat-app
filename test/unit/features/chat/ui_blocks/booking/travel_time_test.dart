// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/types/booking/travel_fields.dart';

void main() {
  test('source clock survives a missing hour in the device timezone', () {
    // Zagreb skips 02:30 on this date, but that clock exists in the source UTC
    // zone. Its printed hour must not be moved by the device's DST rules.
    final wall = travelWallTime('2026-03-29T02:30:00Z');
    expect(
      [wall.year, wall.month, wall.day, wall.hour, wall.minute],
      [2026, 3, 29, 2, 30],
    );
  });
  test('date-only travel facts keep their calendar day', () {
    final wall = travelWallTime('2027-02-15');
    expect(
      [wall.year, wall.month, wall.day, wall.hour, wall.minute],
      [2027, 2, 15, 0, 0],
    );
  });
}
