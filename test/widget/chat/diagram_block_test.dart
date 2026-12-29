// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/diagram_block.dart';

import '../../helpers/test_app.dart';

void main() {
  setUp(() async {
    await initTestPreferences();
  });

  testWidgets('malformed inline SVG shows the diagram fallback', (
    tester,
  ) async {
    const malformedSvg = '<svg><path d="M0 0"></svg';

    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Builder(
          builder: (context) => Scaffold(
            body: DiagramBlockWidget(
              code: malformedSvg,
              type: DiagramType.svg,
              colorScheme: Theme.of(context).colorScheme,
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('Failed to render diagram'), findsOneWidget);
    expect(find.text(malformedSvg), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
