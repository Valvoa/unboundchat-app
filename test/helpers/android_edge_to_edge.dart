// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// Adds Android system-bar and cutout insets to an existing screen harness.
Widget androidEdgeToEdge({required Widget child, required EdgeInsets insets}) =>
    Builder(
      builder: (context) => MediaQuery(
        data: MediaQuery.of(
          context,
        ).copyWith(padding: insets, viewPadding: insets),
        child: child,
      ),
    );

/// Checks that a visible control stays clear of the system bars and cutout.
void expectInsideAndroidSafeRect(
  WidgetTester tester,
  Finder finder, {
  required EdgeInsets insets,
}) {
  final viewport = tester.view.physicalSize / tester.view.devicePixelRatio;
  final safe = Rect.fromLTRB(
    insets.left,
    insets.top,
    viewport.width - insets.right,
    viewport.height - insets.bottom,
  );
  final rect = tester.getRect(finder);
  expect(safe.contains(rect.topLeft), isTrue, reason: '$rect exceeds $safe');
  expect(
    safe.contains(rect.bottomRight),
    isTrue,
    reason: '$rect exceeds $safe',
  );
}
