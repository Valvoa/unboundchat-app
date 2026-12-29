// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_memory_store_repository.dart';
import 'package:unboundchat/features/agent/presentation/hub/runtime_assistant_hub.dart';
import 'package:unboundchat/features/agent/presentation/hub/runtime_hub_keys.dart';

import '../../widget/agent/hub/runtime_hub_test_support.dart';
import '../_harness/scenario_harness.dart';

void main() {
  group('Agent runtime v2 memory hub scenario', () {
    setUp(() async => initTestPreferences());

    testWidgets('adds a memory and shows it in the bounded store', (
      tester,
    ) async {
      final (:overrides, :db) = createTestOverrides();
      final memory = DriftMemoryRepository(db);
      try {
        await pumpScreen(
          tester,
          child: const RuntimeAssistantHubScreen(
            initialTab: RuntimeHubTab.memory,
          ),
          overrides: runtimeHubFixtureOverrides(
            overrides,
            memoryRepository: memory,
          ),
        );
        expectScreenRendered(tester, screenName: 'Assistant memory hub');
        expect(
          find.byKey(ValueKey(RuntimeHubKeys.store('memory'))),
          findsOneWidget,
        );
        await tester.tap(
          find.byKey(ValueKey(RuntimeHubKeys.storeAdd('memory'))),
        );
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey(RuntimeHubKeys.entryField)),
          'Use metric units.',
        );
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey(RuntimeHubKeys.entrySave)));
        await tester.pumpAndSettle();
        expect((await memory.loadState()).memoryEntries, ['Use metric units.']);
        expect(find.text('Use metric units.'), findsOneWidget);
        await drainAnimations(tester);
      } finally {
        await db.close();
      }
    });
  });
}
