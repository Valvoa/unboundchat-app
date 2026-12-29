// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/shared/widgets/open_rail/pixel_progress.dart';

void main() {
  testWidgets('progress announces a clamped percentage', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: PixelProgress(value: 1.4, semanticLabel: 'Download'),
        ),
      ),
    );
    expect(tester.getSemantics(find.byType(PixelProgress)).value, '100%');
    expect(find.byType(DecoratedBox), findsNWidgets(24));
  });

  testWidgets('lit cells start at the right in RTL', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Directionality(
          textDirection: TextDirection.rtl,
          child: Scaffold(
            body: SizedBox(
              width: 100,
              child: PixelProgress(value: .25, cells: 4),
            ),
          ),
        ),
      ),
    );
    final cells = find.byType(AnimatedScale);
    expect(
      tester.getCenter(cells.first).dx,
      greaterThan(tester.getCenter(cells.last).dx),
    );
  });
}
