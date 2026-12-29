// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/database/database_provider.dart';
import '../../../../services/agent/runtime/contracts/session_store.dart';
import '../../../../services/agent/runtime/session/drift_session_store.dart';
import '../../domain/runtime/session_message.dart';

/// Whether an edited or regenerated v2 turn may be sent again.
enum RuntimeResendStatus {
  /// No tool ran from the turn onward; its session rows can be rewound.
  allowed,

  /// A tool ran in the turn or after it. Its side effects cannot be undone,
  /// so the history stays as it is.
  usedTools,

  /// The turn is no longer an active session row, e.g. it was compacted into
  /// a summary. There is nothing exact to rewind to.
  turnNotFound,
}

/// The checked outcome of [RuntimeResendRewinder.plan].
class RuntimeResendPlan {
  const RuntimeResendPlan._(this.status, {this.sessionId, this.fromSeq});

  /// The session rows from [fromSeq] onward will be replaced.
  const RuntimeResendPlan.allowed({
    required int sessionId,
    required int fromSeq,
  }) : this._(
         RuntimeResendStatus.allowed,
         sessionId: sessionId,
         fromSeq: fromSeq,
       );

  /// The turn cannot be sent again.
  const RuntimeResendPlan.refused(RuntimeResendStatus status) : this._(status);

  /// Why the resend is or is not possible.
  final RuntimeResendStatus status;

  /// The chat session that owns the turn, when [isAllowed].
  final int? sessionId;

  /// The sequence number of the turn's user row, when [isAllowed].
  final int? fromSeq;

  /// Whether the turn may be rewound and sent again.
  bool get isAllowed => status == RuntimeResendStatus.allowed;
}

/// Checks and applies the v2 edit/regenerate rule: a turn can be sent again
/// only when no turn from it onward used tools. Rewinding deactivates the
/// session rows instead of deleting them, so the audit trail stays intact.
class RuntimeResendRewinder {
  /// Creates a rewinder over [sessions].
  const RuntimeResendRewinder(this._sessions);

  final SessionStore _sessions;

  /// Finds the session row for [userMessageId] and checks the rule.
  ///
  /// The chat's session is opened and caught up with its transcript first
  /// (D31), so a chat that never ran on this device still keeps the history
  /// that precedes the resent turn.
  Future<RuntimeResendPlan> plan({
    required int conversationId,
    required int userMessageId,
  }) async {
    final session = await _sessions.openChatSession(conversationId);
    await _sessions.importChatHistory(session.id, conversationId);
    final rows = await _sessions.activeMessages(session.id);
    final index = rows.indexWhere(
      (row) =>
          row.role == SessionRole.user && row.chatMessageId == userMessageId,
    );
    if (index < 0) {
      return const RuntimeResendPlan.refused(RuntimeResendStatus.turnNotFound);
    }
    for (final row in rows.skip(index)) {
      if (row.role == SessionRole.tool || row.toolCalls.isNotEmpty) {
        return const RuntimeResendPlan.refused(RuntimeResendStatus.usedTools);
      }
    }
    return RuntimeResendPlan.allowed(
      sessionId: session.id,
      fromSeq: rows[index].seq,
    );
  }

  /// The run [conversationId] can continue from its saved session instead of
  /// being sent again: a turn that failed on a model or provider error, or
  /// one the app closed under. Continuing replays no tool call, so it is the
  /// retry for a failed turn that used tools.
  Future<String?> resumableRunSyncId(int conversationId) async {
    final session = await _sessions.getChatSession(conversationId);
    final value = session?.state['interruptedRunSyncId'];
    return value is String ? value : null;
  }

  /// Deactivates the planned turn's user row and everything after it.
  Future<int> rewind(RuntimeResendPlan plan) {
    if (!plan.isAllowed) {
      throw StateError('Only an allowed resend plan can be rewound');
    }
    return _sessions.rewindAfter(plan.sessionId!, plan.fromSeq! - 1);
  }
}

/// The v2 resend rewinder for the signed-in account's database.
final runtimeResendRewinderProvider = Provider<RuntimeResendRewinder>(
  (ref) =>
      RuntimeResendRewinder(DriftSessionStore(ref.watch(databaseProvider))),
);
