// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/scenario_keys.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/features/agent/domain/agent_live_trace.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_run_timeline.dart';
import 'package:unboundchat/features/chat/presentation/widgets/lightweight_markdown.dart';

import '../_harness/scenario_harness.dart';
import 'agent_scenario_helpers.dart';

void main() {
  group('Live agent model stream scenario', () {
    setUp(() async {
      await initTestPreferences();
    });

    testWidgets(
      'shows latest-turn reasoning and progressively growing answer',
      (tester) async {
        final (overrides: overrides, db: db) = createTestOverrides();
        final liveTrace = StreamController<AgentRunLiveTraceSnapshot>();
        final timeline = StreamController<AgentRunTimelineState>();
        final state = scenarioTimelineState(AgentRunFeatureStatus.running);
        timeline.add(state);

        try {
          await pumpScreen(
            tester,
            child: const Scaffold(body: AgentRunTimeline(runSyncId: 'run-1')),
            overrides: [
              ...overrides,
              ...scenarioTimelineOverrides(
                state,
                timelineStream: timeline.stream,
                liveTraceStream: liveTrace.stream,
              ),
            ],
          );

          liveTrace.add(
            _snapshot(
              const AgentModelStreamDelta(
                kind: AgentModelStreamDeltaKind.modelReasoning,
                turnIndex: 0,
                textDelta: 'Checking the available evidence.',
              ),
            ),
          );
          await tester.pump();
          await tester.pump();

          expect(
            find.byKey(const ValueKey(ScenarioKeys.agentThinkingStrip)),
            findsOneWidget,
          );
          expect(find.text('Thinking...'), findsOneWidget);
          await tester.tap(
            find.byKey(const ValueKey(ScenarioKeys.agentThinkingStrip)),
          );
          await tester.pump();
          await tester.pump();
          expect(
            find.widgetWithText(
              SelectableText,
              'Checking the available evidence.',
            ),
            findsOneWidget,
          );

          liveTrace.add(
            _snapshot(
              const AgentModelStreamDelta(
                kind: AgentModelStreamDeltaKind.modelReasoning,
                turnIndex: 0,
                textDelta: 'Checking the available evidence.',
              ),
              const AgentModelStreamDelta(
                kind: AgentModelStreamDeltaKind.finalAnswerDelta,
                turnIndex: 0,
                textDelta: 'A growing ',
              ),
            ),
          );
          await tester.pump();
          await tester.pump();
          expect(_streamingMarkdown(tester).content, 'A growing ');

          liveTrace.add(
            _snapshot(
              const AgentModelStreamDelta(
                kind: AgentModelStreamDeltaKind.modelReasoning,
                turnIndex: 0,
                textDelta: 'Checking the available evidence.',
              ),
              const AgentModelStreamDelta(
                kind: AgentModelStreamDeltaKind.finalAnswerDelta,
                turnIndex: 0,
                textDelta: 'A growing ',
              ),
              const AgentModelStreamDelta(
                kind: AgentModelStreamDeltaKind.finalAnswerDelta,
                turnIndex: 0,
                textDelta: 'answer.',
              ),
            ),
          );
          await tester.pump();
          await tester.pump();
          expect(_streamingMarkdown(tester).content, 'A growing answer.');

          liveTrace.add(
            AgentRunLiveTraceSnapshot(
              runSyncId: 'run-1',
              entries: const [],
              modelDeltas: const [
                AgentModelStreamDelta(
                  kind: AgentModelStreamDeltaKind.modelReasoning,
                  turnIndex: 0,
                  textDelta: 'Checking the available evidence.',
                ),
                AgentModelStreamDelta(
                  kind: AgentModelStreamDeltaKind.finalAnswerDelta,
                  turnIndex: 0,
                  textDelta: 'A growing answer.',
                ),
              ],
              currentModelTurnIndex: 1,
              updatedAt: DateTime(2026, 7, 10, 12),
            ),
          );
          await tester.pump();
          await tester.pump();

          expect(
            find.byKey(const ValueKey(ScenarioKeys.agentThinkingStrip)),
            findsNothing,
          );
          expect(
            find.byKey(const ValueKey(ScenarioKeys.agentStreamingAnswer)),
            findsNothing,
          );

          liveTrace.add(
            _snapshot(
              const AgentModelStreamDelta(
                kind: AgentModelStreamDeltaKind.modelReasoning,
                turnIndex: 0,
                textDelta: 'Checking the available evidence.',
              ),
              const AgentModelStreamDelta(
                kind: AgentModelStreamDeltaKind.finalAnswerDelta,
                turnIndex: 1,
                textDelta: 'New turn answer.',
              ),
            ),
          );
          await tester.pump();
          await tester.pump();

          expect(
            find.byKey(const ValueKey(ScenarioKeys.agentThinkingStrip)),
            findsNothing,
          );
          expect(_streamingMarkdown(tester).content, 'New turn answer.');

          timeline.add(
            scenarioTimelineState(
              AgentRunFeatureStatus.completed,
              resultMarkdown: 'Authoritative final answer.',
            ),
          );
          await tester.pump();
          await tester.pump();

          expect(
            find.byKey(const ValueKey(ScenarioKeys.agentStreamingAnswer)),
            findsNothing,
          );
          expect(find.text('Authoritative final answer.'), findsOneWidget);
        } finally {
          await liveTrace.close();
          await timeline.close();
          await db.close();
        }
      },
    );
  });
}

AgentRunLiveTraceSnapshot _snapshot(
  AgentModelStreamDelta first, [
  AgentModelStreamDelta? second,
  AgentModelStreamDelta? third,
]) {
  return AgentRunLiveTraceSnapshot(
    runSyncId: 'run-1',
    entries: const [],
    modelDeltas: [first, ?second, ?third],
    updatedAt: DateTime(2026, 7, 10, 12),
  );
}

LightweightMarkdown _streamingMarkdown(WidgetTester tester) {
  final answer = find.byKey(const ValueKey(ScenarioKeys.agentStreamingAnswer));
  return tester.widget<LightweightMarkdown>(
    find.descendant(of: answer, matching: find.byType(LightweightMarkdown)),
  );
}
