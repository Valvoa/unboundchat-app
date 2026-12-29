// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/agent/data/providers/agent_engagement_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/providers/agent_memory_provider.dart';
import 'package:unboundchat/features/agent/domain/agent_memory.dart';
import 'package:unboundchat/features/agent/presentation/hub/runtime_assistant_hub.dart';
import 'package:unboundchat/features/agent/presentation/hub/runtime_hub_tab_bar.dart';
import 'package:unboundchat/features/assistant_hub/presentation/screens/assistant_hub_screen.dart';

import '../../helpers/service_failure_logs.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';
import '../agent/hub/runtime_hub_test_support.dart';

void main() {
  Future<void> pumpHub(
    WidgetTester tester, {
    void Function(String)? recordFeature,
    AssistantHubTab? initialTab,
    AgentMemoryFilter filter = const AgentMemoryFilter(),
    Stream<List<AgentMemory>> Function(AgentMemoryFilter)? memories,
  }) async {
    await initTestPreferences();
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    tester.view.physicalSize = const Size(900, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...runtimeHubFixtureOverrides(overrides),
          if (recordFeature != null)
            agentEngagementProvider.overrideWithValue(recordFeature),
          if (memories != null)
            agentMemoriesProvider.overrideWith((_, filter) => memories(filter)),
        ],
        child: AssistantHubScreen(
          initialTab: initialTab,
          initialMemoryFilter: filter,
        ),
      ),
    );
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
  }

  Future<void> disposeTree(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  }

  testWidgets('opening and selecting hub tabs records fixed screen counters', (
    tester,
  ) async {
    final features = <String>[];
    await pumpHub(
      tester,
      initialTab: AssistantHubTab.memories,
      recordFeature: features.add,
    );
    expect(features, ['assistant_memory_opened']);
    final tabs = tester.widget<RuntimeHubTabBar<RuntimeHubTab>>(
      find.byType(RuntimeHubTabBar<RuntimeHubTab>),
    );
    tabs.onChanged(RuntimeHubTab.skills);
    await tester.pump();
    expect(features, ['assistant_memory_opened', 'assistant_skills_opened']);
    await disposeTree(tester);
  });

  testWidgets('shows Identity, Skills and Memory with Identity selected', (
    tester,
  ) async {
    await pumpHub(tester);
    final tabs = tester.widget<RuntimeHubTabBar<RuntimeHubTab>>(
      find.byType(RuntimeHubTabBar<RuntimeHubTab>),
    );
    expect(tabs.items.map((item) => item.value), RuntimeHubTab.values);
    expect(tabs.value, RuntimeHubTab.identity);
    expect(find.text('Identity'), findsOneWidget);
    expect(find.text('Skills'), findsOneWidget);
    expect(find.text('Memory'), findsOneWidget);
    expect(find.byType(RuntimeAssistantHubScreen), findsOneWidget);
    await disposeTree(tester);
  });

  testWidgets('initialTab opens the requested v2 surface', (tester) async {
    await pumpHub(tester, initialTab: AssistantHubTab.memories);
    final tabs = tester.widget<RuntimeHubTabBar<RuntimeHubTab>>(
      find.byType(RuntimeHubTabBar<RuntimeHubTab>),
    );
    expect(tabs.value, RuntimeHubTab.memory);
    expect(
      tester.widget<IndexedStack>(find.byType(IndexedStack)).index,
      RuntimeHubTab.memory.index,
    );
    await disposeTree(tester);
  });

  testWidgets('provenance link shows only matching archived facts', (
    tester,
  ) async {
    final logs = captureServiceFailureLogs();
    final requested = <AgentMemoryFilter>[];
    const filter = AgentMemoryFilter(sourceAgentRunId: 42);
    await pumpHub(
      tester,
      initialTab: AssistantHubTab.memories,
      filter: filter,
      memories: (filter) {
        requested.add(filter);
        return Stream.value([_coffeeMemory]);
      },
    );
    expect(requested, [filter]);
    expect(find.text('Coffee order'), findsOneWidget);
    expect(find.text('Hosting choice'), findsNothing);
    expect(find.text('Newsletter cadence'), findsNothing);
    expect(find.text(hubMemory.memoryEntries.first), findsNothing);
    expect(
      logs,
      contains(
        allOf(
          contains('event=ui.navigation_stack.observed'),
          contains('action=memory_provenance'),
          contains('filterEnabled=true'),
          contains('phase=ready'),
          contains('count=1'),
          contains('runId=42'),
        ),
      ),
    );
    await tester.tap(find.text('Skills'));
    await tester.pump();
    await tester.tap(find.text('Memory'));
    await tester.pump();
    expect(find.text('Coffee order'), findsOneWidget);
    expect(find.text('Hosting choice'), findsNothing);
    await disposeTree(tester);
  });

  testWidgets('empty provenance results never fall back to the full archive', (
    tester,
  ) async {
    await pumpHub(
      tester,
      initialTab: AssistantHubTab.memories,
      filter: const AgentMemoryFilter(sourceAgentRunId: 99),
      memories: (_) => Stream.value([]),
    );
    expect(find.text('Coffee order'), findsNothing);
    expect(find.text('Hosting choice'), findsNothing);
    expect(find.text(hubMemory.memoryEntries.first), findsNothing);
    await disposeTree(tester);
  });

  testWidgets('archive matching requires the original creation time', (
    tester,
  ) async {
    await pumpHub(
      tester,
      initialTab: AssistantHubTab.memories,
      filter: const AgentMemoryFilter(sourceAgentRunId: 42),
      memories: (_) => Stream.value([
        _coffeeMemory.copyWith(createdAt: DateTime.utc(2026, 3, 3, 8)),
      ]),
    );
    expect(find.text('Coffee order'), findsNothing);
    await disposeTree(tester);
  });

  testWidgets('provenance query failure is logged and can be retried', (
    tester,
  ) async {
    final logs = captureServiceFailureLogs();
    var requests = 0;
    await pumpHub(
      tester,
      initialTab: AssistantHubTab.memories,
      filter: const AgentMemoryFilter(sourceAgentRunId: 42),
      memories: (_) => ++requests == 1
          ? Stream.error(StateError('private-failure-content'))
          : Stream.value([_coffeeMemory]),
    );
    expect(find.text('Retry'), findsOneWidget);
    expect(find.text('Hosting choice'), findsNothing);
    expect(
      logs,
      contains(
        allOf(
          contains('event=agent.runtime_hub_load.degraded'),
          contains('entityKind=memory_archive'),
          contains('errorCode=async_read_failed'),
          contains('errorRuntimeType='),
        ),
      ),
    );
    expect(logs.join(), isNot(contains('private-failure-content')));
    await tester.tap(find.text('Retry'));
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(requests, 2);
    expect(find.text('Coffee order'), findsOneWidget);
    expect(find.text('Hosting choice'), findsNothing);
    await disposeTree(tester);
  });

  testWidgets('switching tabs keeps all three v2 bodies mounted', (
    tester,
  ) async {
    await pumpHub(tester);
    await tester.tap(
      find.descendant(
        of: find.byType(RuntimeHubTabBar<RuntimeHubTab>),
        matching: find.text('Skills'),
      ),
    );
    await tester.pump();
    expect(
      tester
          .widget<RuntimeHubTabBar<RuntimeHubTab>>(
            find.byType(RuntimeHubTabBar<RuntimeHubTab>),
          )
          .value,
      RuntimeHubTab.skills,
    );
    final stack = tester.widget<IndexedStack>(find.byType(IndexedStack));
    expect(stack.index, RuntimeHubTab.skills.index);
    expect(stack.children, hasLength(3));
    await disposeTree(tester);
  });
}

final _coffeeMemory = AgentMemory(
  id: 1,
  memoryUuid: 'coffee',
  type: AgentMemoryType.preference,
  title: 'Coffee order',
  summary: 'Takes coffee black, no sugar.',
  scope: AgentMemoryScope.global,
  sourceKind: AgentMemorySourceKind.agentRun,
  sourceAgentRunId: 42,
  confidence: 1,
  isUserVisible: true,
  includeInHydration: true,
  status: AgentMemoryStatus.active,
  createdAt: DateTime.utc(2026, 3, 2, 8),
  updatedAt: DateTime.utc(2026, 3, 2, 8),
  createdBy: 'agent',
  updatedBy: 'agent',
  isDeleted: false,
  localRevision: 0,
  pendingSync: false,
);
