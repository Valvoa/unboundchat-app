// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_header.dart';
import 'package:unboundchat/features/e2e/presentation/widgets/agent_identity_scope.dart';

import '../../helpers/test_app.dart';

void main() {
  setUp(initTestPreferences);
  testWidgets('agent header speaks title, identity, status and picker hint', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    final connection = ValueNotifier<({bool? connected, bool catchingUp})>((
      connected: true,
      catchingUp: false,
    ));
    addTearDown(connection.dispose);
    var opened = 0;
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: AgentIdentityScope(
          profile: AgentProfile.hermesDefaults,
          name: 'home server',
          child: Scaffold(
            body: HermesChatHeader(
              title: 'Reply with QAD_READY_29',
              engineLabel: 'Hermes · home server',
              connectionListenable: connection,
              onEnginePicker: () => opened++,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    final heading = find.bySemanticsLabel(
      'Reply with QAD_READY_29, Hermes · home server',
    );
    expect(heading, findsOneWidget);
    final node = tester.getSemantics(heading);
    expect(node.value, 'Connected');
    final semantics = tester.widgetList<Semantics>(
      find.descendant(
        of: find.byType(HermesChatHeader),
        matching: find.byType(Semantics),
      ),
    );
    expect(
      semantics.any(
        (s) => s.properties.hintOverrides?.onTapHint == 'Choose agent or model',
      ),
      isTrue,
    );
    expect(find.bySemanticsLabel('Choose a model'), findsNothing);
    await tester.tap(find.text('Reply with QAD_READY_29'));
    await tester.pump();
    expect(opened, 1);
    connection.value = (connected: false, catchingUp: false);
    await tester.pump();
    expect(tester.getSemantics(heading).value, 'Not Connected');
    handle.dispose();
  });
}
