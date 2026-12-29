// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/shared/widgets/google_sign_in_button.dart';

import '../../helpers/test_app.dart';

void main() {
  for (final style in GoogleSignInStyle.values) {
    testWidgets('$style keeps a large translated label readable and tappable', (
      tester,
    ) async {
      var taps = 0;
      const label = 'Mit Google Drive verbinden';
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(
            body: Center(
              child: SizedBox(
                width: 280,
                child: MediaQuery(
                  data: const MediaQueryData(textScaler: TextScaler.linear(2)),
                  child: GoogleSignInButton(
                    style: style,
                    label: label,
                    onPressed: () => taps++,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      final button = tester.getRect(find.byType(GoogleSignInButton));
      final text = tester.getRect(find.text(label));
      expect(text.left, greaterThanOrEqualTo(button.left));
      expect(text.right, lessThanOrEqualTo(button.right));
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
      expect(taps, 1);
      expect(tester.takeException(), isNull);
    });
  }
}
