// SPDX-License-Identifier: MIT
import '../../../../core/database/tables.dart' show AgentRunStatus;
import '../../../../features/agent/data/repositories/agent_run_repository.dart';
import '../../../../features/agent/domain/runtime/session_message.dart';
import '../contracts/session_store.dart';
import '../loop/native_discovery_progress.dart';

/// Releases a chat whose parked run was settled outside the turn loop.
///
/// Deny, expiry, Cancel or a refused resume write only a terminal run status;
/// that drops the pause row while the session still names the run. Closes the
/// run's unanswered calls and clears the marker and its batch progress so the
/// next send can start.
/// A session without a marker, or whose run is still queued or running, is
/// left alone.
Future<void> releaseSettledParkedRun(
  SessionStore sessions,
  AgentRunRepository runs,
  AgentSessionRecord session,
) async {
  final runId = session.activeTurnRunId;
  if (runId == null) return;
  final sessionId = session.id;
  final run = await runs.getRun(runId);
  if (run.status case AgentRunStatus.queued || AgentRunStatus.running) return;
  final rows = await sessions.activeMessages(sessionId);
  final assistantIndex = rows.lastIndexWhere(
    (row) => row.role == SessionRole.assistant,
  );
  if (assistantIndex >= 0) {
    final answered = rows
        .skip(assistantIndex + 1)
        .where((row) => row.role == SessionRole.tool)
        .map((row) => row.toolCallId)
        .toSet();
    final drafts = [
      for (final call in rows[assistantIndex].toolCalls)
        if (!answered.contains(call.id))
          SessionMessageDraft(
            role: SessionRole.tool,
            kind: SessionMessageKind.syntheticToolResult,
            content: const [
              SessionTextPart(
                '{"skipped":true,"note":"Not run: the approval request was closed before it ran."}',
              ),
            ],
            toolCallId: call.id,
            toolName: call.name,
            turnRunId: runId,
          ),
    ];
    if (drafts.isNotEmpty) await sessions.append(sessionId, drafts);
  }
  final batch = session.state[NativeDiscoveryProgress.stateKey];
  await sessions.patchSession(
    sessionId,
    AgentSessionStatePatch(
      clearActiveTurn: true,
      stateRemovals: {
        if (batch is Map && batch['turnRunId'] == runId)
          NativeDiscoveryProgress.stateKey,
      },
    ),
  );
}
