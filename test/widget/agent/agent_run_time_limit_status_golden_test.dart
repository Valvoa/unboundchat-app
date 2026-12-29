// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart' show AsyncData;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/agent/data/providers/agent_memory_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_history_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_workspace_revisions_provider.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_run_detail_sheet.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_run_history_sheet.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/facade/agent_runtime_facade_impl.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';
import '../../unit/features/agent/presentation/runtime_v2/runtime_session_fixtures.dart';
import 'runtime_activity_test_support.dart';

const _boundary = ValueKey('agent-run-time-limit-status');

/// One search, then the work time limit.
final _rows = [
  userRow(1, 'Find studies on the four-day workweek.'),
  assistantRow(
    2,
    '',
    calls: [
      call('c1', 'web_search', {'query': 'four-day workweek trial results'}),
    ],
  ),
  toolRow(3, 'c1', 'web_search', '{"results":[]}', secondsAfter: 4),
];

/// The run the facade stores when a time-limit closing ends with [closing].
AgentRunTimelineState _stored(TurnClosing closing) {
  final terminal = runtimeTurnTerminal(
    TurnOutcome(
      reason: TurnStopReason.budgetExhausted,
      finalText: 'Closing line.',
      iterationsUsed: 9,
      toolCallCount: 4,
      reviewMemory: false,
      reviewSkills: false,
      closing: closing,
    ),
  );
  return v2Timeline(
    terminal.status,
    reason: terminal.statusReason,
    extraMetadata: const {'v2ToolCallCount': 4},
    elapsed: const Duration(minutes: 10, seconds: 4),
  );
}

void main() {
  setUpAll(loadDesignGoldenFonts);

  for (final (name, closing, locales) in [
    ('no_answer', TurnClosing.canned, const [Locale('en'), Locale('ru')]),
    ('answer', TurnClosing.model, const [Locale('en')]),
  ]) {
    for (final locale in locales) {
      for (final brightness in Brightness.values) {
        for (final formFactor in DesignGoldenFormFactor.values) {
          for (final textScale in [1.0, 2.0]) {
            // Large text is checked in light mode on both form factors.
            if (textScale > 1 && brightness == Brightness.dark) continue;
            final scale = textScale > 1 ? '_large_text' : '';
            testWidgets('$name ${locale.languageCode} ${brightness.name} '
                '${formFactor.name}$scale run header, banner and history', (
              tester,
            ) async {
              await initTestPreferences();
              prepareDesignGoldenViewport(tester, formFactor);
              tester.view.physicalSize =
                  Size(formFactor.logicalSize.width, 1600) * 2;
              final (:overrides, :db) = createTestOverrides();
              addTearDown(db.close);
              final timeline = _stored(closing);
              final run = timeline.run!;
              final repository = AgentRunRepository(db);
              final detail = AgentRunDetailState.fromRun(repository, run);
              final entry = AgentRunHistoryEntry.fromRun(repository, run);
              final l10n = lookupAppLocalizations(locale);
              await pumpDesignGolden(
                tester,
                brightness: brightness,
                formFactor: formFactor,
                locale: locale,
                textScale: textScale,
                overrides: [
                  ...overrides,
                  ...runtimeActivityOverrides(rows: _rows),
                  agentRunStepsProvider(run.id).overrideWithValue(
                    AsyncData([
                      AgentRunStep(
                        id: 1,
                        runId: run.id,
                        stepIndex: 1,
                        title: 'web_search',
                        capability: 'web_search',
                        status: AgentRunStepStatus.completed,
                        startedAt: fixtureStart,
                        completedAt: fixtureStart,
                        createdAt: fixtureStart,
                        updatedAt: fixtureStart,
                      ),
                    ]),
                  ),
                  agentRunWorkspaceRevisionsProvider((
                    run.id,
                    run.syncId!,
                    0,
                  )).overrideWithValue(
                    const AsyncData(
                      AgentRunWorkspaceRevisionPage(
                        items: [],
                        total: 0,
                        identity: LocalDataIdentity.guest(),
                        generation: 0,
                      ),
                    ),
                  ),
                  agentRunDetailProvider(
                    run.id,
                  ).overrideWithValue(AsyncData(detail)),
                  agentRunTimelineProvider(
                    run.syncId!,
                  ).overrideWithValue(AsyncData(timeline)),
                  liveConversationProvider(7).overrideWithValue(
                    AsyncData(
                      buildTestConversation(id: 7, title: 'Workweek study'),
                    ),
                  ),
                  agentMemoriesProvider.overrideWith(
                    (_, _) => Stream.value([]),
                  ),
                  agentConversationRunHistoryProvider(
                    7,
                  ).overrideWithValue(AsyncData([entry])),
                ],
                home: Scaffold(
                  body: SingleChildScrollView(
                    child: Builder(
                      builder: (context) => RepaintBoundary(
                        key: _boundary,
                        child: ColoredBox(
                          color: context.chroma.surface,
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              SizedBox(
                                height: 560 * textScale,
                                child: AgentRunDetailSheet(runId: run.id),
                              ),
                              Divider(
                                height: 1,
                                color: context.chroma.borderSubtle,
                              ),
                              SizedBox(
                                height: 360 * textScale,
                                child: const AgentRunHistorySheet(
                                  conversationId: 7,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              );
              final noAnswer = closing == TurnClosing.canned;
              // The header, the stop line and the history row tell one story.
              // A budget stop draws its stop line instead of a state banner.
              expect(
                find.text(
                  noAnswer
                      ? l10n.runtimeActivityStatusStopped
                      : l10n.agentChatRunStatusCompleted,
                ),
                findsWidgets,
              );
              expect(find.text(l10n.agentChatRunStatusFailed), findsNothing);
              expect(
                find.text(
                  noAnswer
                      ? l10n.agentRuntimeTimeCapNoSummary
                      : l10n.runtimeBudgetPartial,
                ),
                findsWidgets,
              );
              await expectLater(
                find.byKey(_boundary),
                matchesGoldenFile(
                  'goldens/agent_run_time_limit_status_${name}_'
                  '${locale.languageCode}_${brightness.name}_'
                  '${formFactor.name}$scale.png',
                ),
              );
              await tester.pumpWidget(const SizedBox.shrink());
              await tester.pump(Duration.zero);
            });
          }
        }
      }
    }
  }
}
