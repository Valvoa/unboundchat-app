// SPDX-License-Identifier: MIT
// Controlled evaluations wait for persisted lifecycle state. Their enclosing
// test timeout bounds slow SQL/native work without imposing a second deadline.
import 'dart:async';

import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_pause_repository.dart';

import 'research_evaluation_harness.dart';

Future<AgentPauseRecord> waitForEvaluationPermission(
  ResearchEvaluationHarness harness,
  int chat,
) async {
  while (true) {
    final session = await harness.sessions.getChatSession(chat);
    final run = session?.activeTurnRunId;
    if (run != null) {
      final pause = await harness.runs.pauses.get(run);
      if (pause != null) return pause;
    }
    if (!harness.facade.isTurnInProgress(chat)) {
      throw StateError('evaluation_turn_ended_without_permission');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<void> waitForEvaluationTurnSettled(
  ResearchEvaluationHarness harness,
  int chat,
  int runId,
) async {
  final terminal = await harness.runs
      .watchRun(runId)
      .firstWhere(
        (run) =>
            run != null &&
            const {
              AgentRunStatus.completed,
              AgentRunStatus.failed,
              AgentRunStatus.cancelled,
            }.contains(run.status),
      );
  // Run status commits before the facade finishes its session bookkeeping.
  // Wait for both before inspecting the ledger or starting the next USER turn.
  while (harness.facade.isTurnInProgress(chat) ||
      (await harness.sessions.getChatSession(chat))?.activeTurnRunId == runId) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  if (terminal!.status != AgentRunStatus.completed) {
    throw StateError('evaluation_turn_terminal_${terminal.status.name}');
  }
}
