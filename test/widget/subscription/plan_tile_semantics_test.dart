// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'dart:ui' show Tristate;
import 'package:unboundchat/features/subscription/presentation/widgets/subscription_widgets.dart';

import '../../helpers/test_app.dart';

void main() {
  testWidgets('selected plan reports its state and can be changed', (
    tester,
  ) async {
    var chosen = false;
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: PlanTile(
            label: 'Yearly',
            price: '€39.99',
            sub: 'per year',
            active: true,
            onTap: () => chosen = true,
          ),
        ),
      ),
    );
    expect(
      tester.getSemantics(find.byType(PlanTile)).flagsCollection.isSelected,
      Tristate.isTrue,
    );
    await tester.tap(find.text('Yearly'));
    expect(chosen, isTrue);
  });
}
