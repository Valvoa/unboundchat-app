// SPDX-License-Identifier: MIT
part of 'drift_session_store.dart';

/// Accepts a replacement only after the facade has finished startup admission.
extension ChatResendAcceptance on DriftSessionStore {
  /// Atomically rewinds a still tool-free turn and commits its edited user row.
  Future<void> acceptChatResend(
    int sessionId,
    int userMessageId, {
    required FrozenPrompt prompt,
    required void Function() requireCurrent,
    required Future<void> Function() commitVisible,
  }) => _db.transaction(() async {
    requireCurrent();
    final active = await activeMessages(sessionId);
    final index = active.indexWhere(
      (row) =>
          row.role == SessionRole.user && row.chatMessageId == userMessageId,
    );
    if (index < 0 ||
        active
            .skip(index)
            .any(
              (row) => row.role == SessionRole.tool || row.toolCalls.isNotEmpty,
            )) {
      throw StateError('Resend transcript is no longer replayable');
    }
    await rewindAfter(sessionId, active[index].seq - 1);
    await commitVisible();
    // Rewind invalidates prior model usage, but this admitted turn already
    // owns its prepared prompt. Keep that prompt for continuation/recovery.
    await freezePrompt(sessionId, prompt);
    await patchSession(
      sessionId,
      const AgentSessionStatePatch(stateRemovals: {'interruptedRunSyncId'}),
    );
    requireCurrent();
  });
}
