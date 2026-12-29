// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/presentation/widgets/security_key_dialog.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/shake.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);

  testWidgets('short security key shakes and cannot submit', (tester) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: const Scaffold(body: SecurityKeyDialog(title: 'Security key')),
      ),
    );
    await tester.enterText(find.byType(TextField).first, 'abc');
    await tester.tap(find.text('OK'));
    await tester.pump();
    expect(find.byType(SecurityKeyDialog), findsOneWidget);
    expect(
      find.text('Security key must be at least 8 characters'),
      findsOneWidget,
    );
    await tester.pump(const Duration(milliseconds: 40));
    await tester.pump(const Duration(milliseconds: 40));
    final transform = tester.widget<Transform>(
      find
          .descendant(
            of: find.byType(ShakeTransition),
            matching: find.byType(Transform),
          )
          .first,
    );
    expect(transform.transform.storage[12], isNot(0));
    expect(find.byType(SecurityKeyDialog), findsOneWidget);
  });

  testWidgets('confirm mismatch belongs to confirm field and clears on edit', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: const Scaffold(
          body: SecurityKeyDialog(title: 'Security key', confirmMode: true),
        ),
      ),
    );
    await tester.enterText(find.byType(TextField).first, 'abcdefgh');
    await tester.enterText(find.byType(TextField).last, 'abcdefgX');
    await tester.tap(find.text('OK'));
    await tester.pump();
    final error = find.text('Security keys do not match');
    expect(error, findsOneWidget);
    expect(
      tester.getTopLeft(error).dy,
      greaterThan(tester.getTopLeft(find.byType(TextField).last).dy),
    );
    await tester.enterText(find.byType(TextField).last, 'abcdefgh');
    await tester.pump();
    expect(error, findsNothing);
  });

  for (final factor in DesignGoldenFormFactor.values) {
    for (final brightness in Brightness.values) {
      final size = factor == DesignGoldenFormFactor.mobile
          ? 'phone'
          : 'desktop';
      final mode = brightness == Brightness.light ? 'light' : 'dark';
      testWidgets('security key $size $mode golden', (tester) async {
        prepareDesignGoldenViewport(tester, factor);
        await pumpDesignGolden(
          tester,
          home: const Scaffold(
            body: Center(
              child: Dialog(child: SecurityKeyDialog(title: 'Security key')),
            ),
          ),
          brightness: brightness,
          formFactor: factor,
        );
        await expectLater(
          find.byType(Scaffold),
          matchesGoldenFile('goldens/security_key_${mode}_$size.png'),
        );
      });
    }
  }
}
