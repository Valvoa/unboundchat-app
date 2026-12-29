// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input/agent_autonomy_chip.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  testWidgets(
    'semantic activation opens permissions and retains mode selection',
    (tester) async {
      await initTestPreferences();
      final (:overrides, :db) = createTestOverrides();
      addTearDown(db.close);
      await tester.pumpWidget(
        createTestApp(
          overrides: overrides,
          child: const Scaffold(body: AgentAutonomyChip(conversationId: null)),
        ),
      );
      await tester.pumpAndSettle();
      final chip = find.byKey(const ValueKey('agent.autonomy.chip'));
      expect(tester.getSize(chip).height, greaterThanOrEqualTo(44));
      expect(tester.getSize(chip).width, greaterThanOrEqualTo(44));
      final node = tester.getSemantics(
        find.descendant(
          of: chip,
          matching: find.byWidgetPredicate(
            (widget) => widget is Semantics && widget.properties.button == true,
          ),
        ),
      );
      expect(node.flagsCollection.isButton, true);
      expect(node.getSemanticsData().hasAction(SemanticsAction.tap), true);
      node.owner!.performAction(node.id, SemanticsAction.tap);
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('agent.autonomy.ask_every_time')),
      );
      await tester.pumpAndSettle();
      expect(
        ProviderScope.containerOf(
          tester.element(chip),
        ).read(pendingAgentAutonomyProvider),
        AgentAutonomyMode.askEveryTime,
      );
    },
  );

  for (final theme in [AppTheme.light, AppTheme.dark]) {
    testWidgets('mode chip opens and saves this chat at large text scale', (
      tester,
    ) async {
      await initTestPreferences();
      final (:overrides, :db) = createTestOverrides();
      addTearDown(db.close);
      final conversation = await insertTestConversation(db);
      await tester.pumpWidget(
        createTestApp(
          overrides: overrides,
          theme: theme,
          child: MediaQuery(
            data: const MediaQueryData(
              size: Size(390, 844),
              textScaler: TextScaler.linear(2),
            ),
            child: Scaffold(
              body: AgentAutonomyChip(conversationId: conversation.id),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byKey(const ValueKey('agent.autonomy.chip')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('agent.autonomy.chip')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('agent.autonomy.ask_every_time')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const ValueKey('agent.autonomy.ask_every_time')),
      );
      await tester.pumpAndSettle();
      final stored = (await db.select(db.conversations).get()).singleWhere(
        (item) => item.id == conversation.id,
      );
      expect(jsonDecode(stored.agentSettings!)['autonomy'], 'ask_every_time');
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('a new chat holds the picked mode as pending composer state', (
    tester,
  ) async {
    await initTestPreferences();
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    await tester.pumpWidget(
      createTestApp(
        overrides: overrides,
        child: const Scaffold(
          body: Align(
            alignment: Alignment.bottomRight,
            child: AgentAutonomyChip(conversationId: null),
          ),
        ),
      ),
    );
    await tester.pump();
    final chip = find.byKey(const ValueKey('agent.autonomy.chip'));
    // Before the chat exists the chip works and shows the default.
    expect(
      find.descendant(of: chip, matching: find.text('Semi-auto')),
      findsOneWidget,
    );
    await tester.tap(chip);
    await tester.pumpAndSettle();
    expect(
      find.text('Applies to this chat from your first message.'),
      findsOneWidget,
    );
    final fullCard = find.byKey(
      const ValueKey('agent.autonomy.fully_autonomous'),
    );
    await tester.ensureVisible(fullCard);
    await tester.pumpAndSettle();
    await tester.tap(fullCard);
    await tester.pumpAndSettle();
    final container = ProviderScope.containerOf(tester.element(chip));
    expect(
      container.read(pendingAgentAutonomyProvider),
      AgentAutonomyMode.fullyAutonomous,
    );
    expect(find.text('This chat: Fully autonomous'), findsOneWidget);
    // Nothing is written until the chat is created on first send.
    expect(await db.select(db.conversations).get(), isEmpty);

    final defaultCard = find.byKey(const ValueKey('agent.autonomy.default'));
    await tester.ensureVisible(defaultCard);
    await tester.pumpAndSettle();
    await tester.tap(defaultCard);
    await tester.pumpAndSettle();
    expect(container.read(pendingAgentAutonomyProvider), isNull);
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: chip, matching: find.text('Semi-auto')),
      findsOneWidget,
    );
  });
}
