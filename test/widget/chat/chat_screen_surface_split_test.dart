// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('chat screen support widgets live in their own part', () {
    final surfaces = File(
      'lib/features/chat/presentation/screens/chat_screen_surfaces.dart',
    ).readAsStringSync();
    expect(surfaces.split('\n').length - 1, lessThanOrEqualTo(1300));
  });
}
