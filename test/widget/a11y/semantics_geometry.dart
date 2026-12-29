// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void a11yTestWidgets(String description, WidgetTesterCallback body) {
  testWidgets(description, (tester) async {
    final previousPlatform = debugDefaultTargetPlatformOverride;
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final semantics = tester.ensureSemantics();
    try {
      await body(tester);
    } finally {
      try {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 1));
      } finally {
        semantics.dispose();
        debugDefaultTargetPlatformOverride = previousPlatform;
      }
    }
  });
}

/// A node's rectangle is local to its parent, including retained ancestors.
Rect globalSemanticRect(SemanticsNode node) {
  var transform = Matrix4.identity();
  for (
    SemanticsNode? ancestor = node;
    ancestor != null;
    ancestor = ancestor.parent
  ) {
    final local = ancestor.transform;
    if (local != null) transform = local.multiplied(transform);
  }
  return MatrixUtils.transformRect(transform, node.rect);
}

void expectSemanticRectMatchesPaint(
  WidgetTester tester,
  SemanticsNode node,
  Finder painted, {
  required String phase,
}) {
  // RenderView's root transform includes devicePixelRatio. getRect uses
  // logical pixels, so both sides must use the same unit before comparing.
  final inversePixelRatio = 1 / tester.view.devicePixelRatio;
  final semantics = MatrixUtils.transformRect(
    Matrix4.diagonal3Values(inversePixelRatio, inversePixelRatio, 1),
    globalSemanticRect(node),
  );
  final paint = tester.getRect(painted);
  final ancestors = <String>[];
  for (
    SemanticsNode? current = node;
    current != null;
    current = current.parent
  ) {
    ancestors.add(
      'node=${current.id} label=${current.label} '
      'rect=${current.rect} transform=${current.transform}',
    );
  }
  for (final edge in [
    (semantics.left, paint.left),
    (semantics.top, paint.top),
    (semantics.right, paint.right),
    (semantics.bottom, paint.bottom),
  ]) {
    expect(
      edge.$1,
      closeTo(edge.$2, .01),
      reason:
          '$phase: semantics=$semantics, paint=$paint\n${ancestors.join('\n')}',
    );
  }
}
