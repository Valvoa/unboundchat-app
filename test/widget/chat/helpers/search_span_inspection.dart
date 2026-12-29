// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// Inspect inline marks without depending on a separate widget for each hit.
List<TextSpan> searchSpans(WidgetTester tester, String text) {
  final matches = <TextSpan>[];
  for (final rich in tester.widgetList<RichText>(find.byType(RichText))) {
    rich.text.visitChildren((span) {
      if (span is TextSpan &&
          span.text == text &&
          span.style?.backgroundColor != null) {
        matches.add(span);
      }
      return true;
    });
  }
  return matches;
}
