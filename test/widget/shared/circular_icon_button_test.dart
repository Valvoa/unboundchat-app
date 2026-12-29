// SPDX-License-Identifier: MIT
import 'dart:ui' show Tristate;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/shared/widgets/circular_icon_button.dart';

void main() {
  testWidgets('the outer two pixels of the 48 px target respond to taps', (
    tester,
  ) async {
    var taps = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: Scaffold(
          body: Center(
            child: CircularIconButton(
              icon: Icons.close,
              tooltip: 'Close',
              onPressed: () => taps++,
            ),
          ),
        ),
      ),
    );
    final topLeft = tester.getTopLeft(find.byType(CircularIconButton));
    await tester.tapAt(topLeft + const Offset(2, 2));
    expect(taps, 1);
  });

  testWidgets('icon control exposes its button role and enabled state', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: const Scaffold(
          body: CircularIconButton(icon: Icons.close, tooltip: 'Close'),
        ),
      ),
    );
    final button = find.byWidgetPredicate(
      (widget) => widget is Semantics && widget.properties.button == true,
    );
    expect(button, findsOneWidget);
    final node = tester.getSemantics(button);
    expect(node.flagsCollection.isButton, isTrue);
    expect(node.flagsCollection.isEnabled, Tristate.isFalse);
    handle.dispose();
  });
}
