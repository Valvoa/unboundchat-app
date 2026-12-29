// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart' show AsyncData;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_history_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_schedule_provider.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_run_history_sheet.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  final job = AgentScheduleJob(
    id: 1,
    jobUuid: '11111111-1111-4111-8111-111111111111',
    name: 'Morning news and calendar brief',
    prompt: 'Summarize my day',
    scheduleExpr: 'every monday tuesday wednesday thursday friday at 07:30',
    scheduleKind: 'dayTime',
    timeZone: 'Europe/Zagreb',
    paused: false,
    skillsJson: '[]',
    conversationId: 1,
    deliver: 'origin',
    attachToSession: true,
    continuity: false,
    contextFromJson: '[]',
    noAgent: false,
    nextDueAt: DateTime.utc(2026, 9, 28, 5, 30),
    lastRunAt: DateTime.utc(2026, 9, 25, 5, 30),
    lastOutcome: 'started',
    legacyScheduleId: 'legacy-1',
    createdBy: 'migration',
    createdAt: DateTime.utc(2026, 9, 25),
    updatedAt: DateTime.utc(2026, 9, 25),
  );
  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      testWidgets('run history ${brightness.name} ${formFactor.name}', (
        tester,
      ) async {
        await initTestPreferences();
        prepareDesignGoldenViewport(tester, formFactor);
        final (:overrides, :db) = createTestOverrides();
        addTearDown(db.close);
        final now = DateTime(2026, 9, 28, 9, 12);
        final entries = [
          for (final (index, title) in [
            'Find a flat in Split under €900',
            'Summarize unread newsletters',
            'Compare three quotes',
          ].indexed)
            AgentRunHistoryEntry(
              run: AgentRun(
                id: index + 1,
                title: title,
                query: title,
                runType: 'agent_orchestrator',
                status: AgentRunStatus.completed,
                createdAt: now.subtract(Duration(days: index)),
                updatedAt: now.subtract(Duration(days: index)),
                completedAt: now.subtract(Duration(days: index)),
                syncId: 'history-${index + 1}',
                localRevision: 0,
                pendingSync: false,
                isDeleted: false,
              ),
              status: AgentRunFeatureStatus.completed,
              permissionState: AgentPermissionState.empty,
              querySummary: title,
              queryByteCount: title.length,
              safeError: null,
              parentRunSyncId: null,
              continuationKind: null,
              continuationSummary: null,
              refinementSummary: null,
              continuationState: null,
              continuationTextByteCount: 0,
              copiedWorkspaceFileCount: 0,
              copiedSourceCount: 0,
            ),
        ];
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          overrides: [
            ...overrides,
            agentConversationRunHistoryProvider(
              1,
            ).overrideWithValue(AsyncData(entries)),
          ],
          home: Builder(
            builder: (context) => Scaffold(
              backgroundColor: context.chroma.canvas,
              body: Center(
                child: RepaintBoundary(
                  key: const ValueKey('run-history-golden'),
                  child: SizedBox(
                    width: formFactor.isDesktop ? 600 : double.infinity,
                    height: formFactor.isDesktop ? 620 : 720,
                    child: ColoredBox(
                      color: context.chroma.surface,
                      child: const AgentRunHistorySheet(conversationId: 1),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.text('Find a flat in Split under €900'), findsOneWidget);
        await expectLater(
          find.byKey(const ValueKey('run-history-golden')),
          matchesGoldenFile(
            'goldens/run_history_${brightness.name}_${formFactor.name}.png',
          ),
        );
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(Duration.zero);
      });
      testWidgets('scheduled history ${brightness.name} ${formFactor.name}', (
        tester,
      ) async {
        prepareDesignGoldenViewport(tester, formFactor);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          tickerModeEnabled: true,
          overrides: [
            agentConversationRunHistoryProvider.overrideWith(
              (_, _) => Stream.value(const <AgentRunHistoryEntry>[]),
            ),
            agentScheduleJobsProvider.overrideWith((_) => Stream.value([job])),
          ],
          home: Builder(
            builder: (context) => Scaffold(
              backgroundColor: context.chroma.canvas,
              body: Center(
                child: RepaintBoundary(
                  key: const ValueKey('scheduled-history-golden'),
                  child: SizedBox(
                    width: formFactor.isDesktop ? 600 : double.infinity,
                    height: formFactor.isDesktop ? 620 : 720,
                    child: ColoredBox(
                      color: context.chroma.surface,
                      child: const AgentRunHistorySheet(conversationId: 1),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Scheduled'));
        await tester.pumpAndSettle();
        expect(
          find
              .byType(Text)
              .evaluate()
              .map((item) => (item.widget as Text).data)
              .toList(),
          contains('Morning news and calendar brief'),
        );
        expect(tester.takeException(), isNull);
        await expectLater(
          find.byKey(const ValueKey('scheduled-history-golden')),
          matchesGoldenFile(
            'goldens/agent_schedule_history_${brightness.name}_${formFactor.name}.png',
          ),
        );
      });
    }
  }
}
