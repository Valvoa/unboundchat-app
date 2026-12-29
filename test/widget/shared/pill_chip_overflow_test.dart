// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/pill_chip.dart';

import '../../helpers/test_app.dart';

void main() {
  testWidgets('long label fits a narrow chip without overflow', (tester) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: const Scaffold(
          body: SizedBox(
            width: 90,
            child: PillChip(label: 'A very long filter name'),
          ),
        ),
      ),
    );
    expect(tester.takeException(), isNull);
    expect(tester.getSize(find.byType(PillChip)).width, lessThanOrEqualTo(90));
  });
}
