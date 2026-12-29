// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_run_timeline.dart';

import '../../helpers/test_app.dart';

void main() {
  setUp(initTestPreferences);

  for (final allow in [true, false]) {
    for (final change in ['run', 'category', 'capability', 'scope', 'time']) {
      testWidgets(
        'late decision allow=$allow cannot settle replacement $change',
        (tester) async {
          final completed = Completer<bool>();
          final original = AgentPermissionRequest(
            category: AgentPermissionCategory.codeExecution,
            capabilityName: 'v2_execute_code',
            requestedAt: DateTime(2026, 11, 6),
            scope: 'original',
          );
          final replacement = AgentPermissionRequest(
            category: change == 'category'
                ? AgentPermissionCategory.workspaceMetadataList
                : original.category,
            capabilityName: change == 'capability'
                ? 'replacement'
                : original.capabilityName,
            requestedAt: change == 'time'
                ? original.requestedAt.add(const Duration(seconds: 1))
                : original.requestedAt,
            scope: change == 'scope' ? 'replacement' : original.scope,
          );
          var request = original;
          var runId = 41;
          late StateSetter rebuild;
          final decisions = <(AgentPermissionRequest, bool)>[];
          await tester.pumpWidget(
            createTestApp(
              overrides: const [],
              child: Scaffold(
                body: StatefulBuilder(
                  builder: (context, setState) {
                    rebuild = setState;
                    final shown = request;
                    return AgentPermissionRequestRow(
                      runId: runId,
                      request: shown,
                      onDecision: (allow) {
                        decisions.add((shown, allow));
                        return identical(shown, original)
                            ? completed.future
                            : Future.value(true);
                      },
                    );
                  },
                ),
              ),
            ),
          );
          await tester.tap(
            find.text(allow ? 'Allow this request for this task' : 'Deny'),
          );
          await tester.pump();
          rebuild(() {
            request = replacement;
            if (change == 'run') runId++;
          });
          await tester.pump();
          completed.complete(true);
          await tester.pump();
          expect(find.text('Allow this request for this task'), findsOneWidget);
          expect(find.text('Deny'), findsOneWidget);
          expect(decisions, [(original, allow)]);
          await tester.tap(find.text('Deny'));
          await tester.pump();
          expect(decisions.last, (replacement, false));
          expect(find.text('Allow this request for this task'), findsNothing);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(seconds: 1));
        },
      );
    }
  }
}
