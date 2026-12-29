// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/typography.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_budget_stop.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_run_problems.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_turn_phase.dart';
import 'package:unboundchat/services/agent/trace/agent_trace.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';

const _boundary = ValueKey('runtime-stop-problems-golden');

void main() {
  setUpAll(loadDesignGoldenFonts);
  for (final brightness in Brightness.values) {
    for (final form in DesignGoldenFormFactor.values) {
      testWidgets('budget stop and Problems ${brightness.name} ${form.name}', (
        tester,
      ) async {
        await initTestPreferences();
        prepareDesignGoldenViewport(tester, form);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: form,
          tickerModeEnabled: true,
          overrides: [agentTraceReaderProvider.overrideWithValue(_Trace())],
          home: Scaffold(
            body: SingleChildScrollView(
              child: Align(
                alignment: Alignment.topCenter,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 760),
                  child: Builder(
                    builder: (context) => RepaintBoundary(
                      key: _boundary,
                      child: ColoredBox(
                        color: context.chroma.canvas,
                        child: Padding(
                          padding: const EdgeInsets.all(AppSpacing.l),
                          child: RuntimeContinuationScope(
                            send: (_, _) async => true,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                Text(
                                  'I found two useful sources. The last page could not be opened.',
                                  style: AppTypography.chatBody.copyWith(
                                    color: context.chroma.textPrimary,
                                  ),
                                ),
                                const RuntimeBudgetStop(
                                  status: RuntimeTurnStatus(
                                    RuntimeTurnPhase.timeCapSummary,
                                  ),
                                  conversationId: 7,
                                ),
                                const RuntimeRunProblems(runId: 'preview-run'),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await expectLater(
          find.byKey(_boundary),
          matchesGoldenFile(
            'goldens/runtime_stop_problems_${brightness.name}_${form.name}.png',
          ),
        );
      });
    }
  }
}

class _Trace implements AgentTraceReader {
  @override
  Future<List<AgentTraceRecord>> forRun(String id) async => [
    _problem(
      id,
      1,
      'web_extract',
      'http_403',
      'The site refused access to this page.',
      12000,
      640,
    ),
    _problem(
      id,
      2,
      'browser_navigate_to_the_latest_release_status_page',
      'timeout',
      'The page did not finish loading before the tool deadline. Its result is unknown.',
      24100,
      10000,
    ),
    _problem(
      id,
      3,
      'example-model',
      'model_empty_response',
      'The provider returned no usable answer.',
      35000,
      2250,
      kind: AgentTraceKind.modelResult,
    ),
    // The call cut at the work time limit: still cancelled, read as the limit.
    _problem(
      id,
      4,
      'example-model',
      'budget_exhausted',
      'Model attempt ended: budget_exhausted.',
      47500,
      12500,
      kind: AgentTraceKind.modelResult,
      status: AgentTraceStatus.cancelled,
    ),
  ];

  @override
  Future<List<AgentTraceRecord>> forConversation(String id) async => forRun(id);
}

AgentTraceRecord _problem(
  String id,
  int seq,
  String name,
  String code,
  String message,
  int offset,
  int duration, {
  AgentTraceKind kind = AgentTraceKind.toolResult,
  AgentTraceStatus? status,
}) => AgentTraceRecord(
  runId: id,
  seq: seq,
  at: DateTime.utc(2026),
  elapsedMs: offset,
  kind: kind,
  status:
      status ??
      (code == 'timeout' ? AgentTraceStatus.timeout : AgentTraceStatus.error),
  name: name,
  faultCode: code,
  errorMessage: message,
  durationMs: duration,
);
