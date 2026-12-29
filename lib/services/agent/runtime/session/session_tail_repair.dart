// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../../../../features/agent/domain/agent_capability.dart';
import '../../../../features/agent/domain/runtime/session_message.dart';
import '../contracts/capability_gateway.dart';
import '../contracts/session_store.dart';

/// Closes unfinished tool calls after an interrupted turn.
class SessionTailRepair {
  const SessionTailRepair(this._store);
  final SessionStore _store;

  /// Closes open call pairs after a crash. This never runs a tool again.
  Future<List<SessionMessage>> repair(
    int sessionId,
    RuntimeCapabilityGateway gateway,
  ) async {
    final rows = await _store.activeMessages(sessionId);
    final assistantIndex = rows.lastIndexWhere(
      (row) => row.role == SessionRole.assistant,
    );
    if (assistantIndex < 0 || !rows[assistantIndex].hasToolCalls) {
      await _store.patchSession(
        sessionId,
        const AgentSessionStatePatch(clearActiveTurn: true),
      );
      return const [];
    }
    final assistant = rows[assistantIndex];
    final settled = rows
        .skip(assistantIndex + 1)
        .where((row) => row.role == SessionRole.tool)
        .map((row) => row.toolCallId)
        .toSet();
    final manifest = (await _store.getSession(
      sessionId,
    ))?.frozenPrompt?.surface;
    final drafts = <SessionMessageDraft>[];
    for (final call in assistant.toolCalls) {
      if (settled.contains(call.id)) continue;
      final binding = manifest?.tools
          .where((tool) => tool.name == call.name)
          .firstOrNull;
      final readOnly =
          binding != null &&
          binding.kernelNames.isNotEmpty &&
          binding.kernelNames.every(
            (name) =>
                gateway.definition(name)?.purity ==
                AgentCapabilityPurity.pureRead,
          );
      drafts.add(
        SessionMessageDraft(
          role: SessionRole.tool,
          kind: SessionMessageKind.syntheticToolResult,
          content: [
            SessionTextPart(
              jsonEncode(
                readOnly
                    ? {
                        'interrupted': true,
                        'note':
                            'The app stopped before this finished. It is safe to call again.',
                      }
                    : {
                        'interrupted': true,
                        'outcome': 'unknown',
                        'note':
                            'The app stopped while this action was running. Its outcome is unknown — verify the current state before retrying it. Do not assume it succeeded or failed.',
                      },
              ),
            ),
          ],
          toolCallId: call.id,
          toolName: call.name,
          turnRunId: assistant.turnRunId,
          effect: readOnly ? SessionEffect.none : SessionEffect.unknown,
          display: SessionDisplayMetadata(
            outcome: readOnly
                ? SessionToolOutcome.cancelled
                : SessionToolOutcome.unknown,
          ),
        ),
      );
    }
    if (drafts.isNotEmpty) {
      drafts.add(
        const SessionMessageDraft(
          role: SessionRole.notice,
          kind: SessionMessageKind.notice,
          content: [SessionTextPart('turn_interrupted')],
        ),
      );
    }
    final inserted = await _store.append(sessionId, drafts);
    await _store.patchSession(
      sessionId,
      const AgentSessionStatePatch(clearActiveTurn: true),
    );
    return inserted;
  }
}
