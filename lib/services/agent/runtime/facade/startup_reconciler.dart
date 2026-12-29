// SPDX-License-Identifier: MIT
import '../../../../core/database/tables.dart';
import '../../../../features/agent/data/repositories/agent_run_repository.dart';
import '../../../../features/chat/domain/repositories/message_repository.dart';
import '../../../../features/agent/domain/runtime/session_message.dart';
import '../../agent_run_lifecycle.dart';
import '../contracts/capability_gateway.dart';
import '../contracts/session_store.dart';
import '../session/session_tail_repair.dart';

/// Closes interrupted v2 turns while leaving approved saved waits resumable.
class RuntimeStartupReconciler {
  const RuntimeStartupReconciler({
    required this.runs,
    required this.sessions,
    required this.gateway,
    this.messages,
    this.interruptedNotice,
    this.interruptedStageNotice,
    this.activeRunIds = const {},
  });
  final AgentRunRepository runs;
  final SessionStore sessions;
  final RuntimeCapabilityGateway gateway;
  final MessageRepository? messages;
  final String Function()? interruptedNotice;

  /// Localized explanation using the last persisted work stage.
  final String Function(String stage)? interruptedStageNotice;
  final Set<int> activeRunIds;

  Future<void> reconcile() async {
    final repair = SessionTailRepair(sessions);
    for (final run in await runs.getActiveRuns()) {
      final metadata = runs.decodeMetadata(run.metadata);
      if (metadata['agentRuntimeVersion'] != 2) continue;
      if (activeRunIds.contains(run.id)) continue;
      if (await runs.pauses.get(run.id) != null) continue;
      await runs.withRetiredExecutionOwner(run, () async {
        final current = await runs.getRun(run.id);
        if (current.status != AgentRunStatus.queued &&
            current.status != AgentRunStatus.running) {
          return;
        }
        final uuid = metadata['sessionUuid'];
        final session = uuid is String
            ? await sessions.getSessionByUuid(uuid)
            : null;
        if (session != null) {
          await repair.repair(session.id, gateway);
          await sessions.patchSession(
            session.id,
            AgentSessionStatePatch(
              stateUpdates: {'interruptedRunSyncId': run.syncId},
            ),
          );
        }
        final rows = session == null
            ? const <SessionMessage>[]
            : await sessions.messagesForRun(session.id, run.id);
        final assistantId = run.assistantMessageId;
        if (assistantId != null && messages != null) {
          final stage = metadata['lastStage'];
          final notice = stage is String
              ? interruptedStageNotice?.call(stage) ??
                    [
                      interruptedNotice?.call(),
                      stage,
                    ].whereType<String>().join('\n\n')
              : interruptedNotice?.call();
          if (notice != null) {
            await messages!.updateContent(assistantId, notice);
          }
          await messages!.updateStatus(assistantId, MessageStatus.interrupted);
        }
        await runs.markRunTerminalIfActive(
          id: run.id,
          status: AgentRunStatus.failed,
          metadataPatch: {
            AgentRunLifecycle.statusReason: 'interrupted',
            'interruptionSource': 'process_death',
            if (metadata['lastStage'] case final String stage)
              'interruptedStage': stage,
            'v2ToolCallCount': rows
                .where((row) => row.role == SessionRole.tool)
                .length,
          },
        );
      });
    }
  }
}
