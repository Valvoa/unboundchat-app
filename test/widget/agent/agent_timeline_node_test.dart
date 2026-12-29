// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_timeline_node.dart';

import '../../helpers/test_app.dart';

void main() {
  testWidgets('a running node pulses and reduced motion keeps its mark', (
    tester,
  ) async {
    Future<void> show({required bool reduce}) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(
            body: Builder(
              builder: (context) => MediaQuery(
                data: MediaQuery.of(
                  context,
                ).copyWith(disableAnimations: reduce),
                child: const AgentTimelineNode(
                  color: Colors.blue,
                  running: true,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
    }

    await show(reduce: false);
    final animatedNode = find.descendant(
      of: find.byType(AgentTimelineNode),
      matching: find.byType(AnimatedBuilder),
    );
    expect(animatedNode, findsOneWidget);
    final firstOpacity = tester
        .widget<Opacity>(
          find
              .descendant(of: animatedNode, matching: find.byType(Opacity))
              .first,
        )
        .opacity;
    await tester.pump(const Duration(milliseconds: 300));
    final laterOpacity = tester
        .widget<Opacity>(
          find
              .descendant(of: animatedNode, matching: find.byType(Opacity))
              .first,
        )
        .opacity;
    expect(laterOpacity, isNot(firstOpacity));
    await show(reduce: true);
    expect(animatedNode, findsNothing);
    expect(find.byType(DecoratedBox), findsWidgets);
  });
}
