// SPDX-License-Identifier: MIT
// Actual facade turn driver for controlled qualification, never model inference.
import 'dart:async';

import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';

import 'evaluation_turn_wait.dart';
import 'research_evaluation_harness.dart';

class EvaluationTwoUserTurns {
  EvaluationTwoUserTurns(this.harness, this.chat, {this.budget})
    : clock = Stopwatch()..start();

  final ResearchEvaluationHarness harness;
  final int chat;
  // Live evaluations may supply a shared budget. Controlled tests use their
  // enclosing test timeout, so host scheduling cannot exhaust a local deadline.
  final Duration? budget;
  final Stopwatch clock;
  final List<Map<String, Object?>> receipts = [];
  int? firstRunId;

  Duration get remaining {
    final value = budget! - clock.elapsed;
    if (value <= Duration.zero) {
      throw TimeoutException('two_user_turn_shared_deadline');
    }
    return value;
  }

  Future<int> run({required String text, required bool deny}) {
    final work = _run(text: text, deny: deny);
    return budget == null ? work : work.timeout(remaining);
  }

  Future<int> _run({required String text, required bool deny}) async {
    if (text.trim().isEmpty || (firstRunId == null) != deny) {
      throw StateError('two_user_turn_order');
    }
    final sent = await harness.facade.send(
      RuntimeSendRequest(
        conversationId: chat,
        isNewConversation: false,
        text: text,
        model: evaluationModel,
        identity: harness.db.localDataIdentity,
      ),
    );
    if (sent.status != RuntimeSendStatus.started) {
      throw StateError('two_user_turn_not_started');
    }
    final pause = await waitForEvaluationPermission(harness, chat);
    final actualRun = pause.runId;
    if (!deny && actualRun == firstRunId) {
      throw StateError('two_user_turn_real_run_identity');
    }
    if (pause.permissionCategory != 'workspace_artifact_write') {
      throw StateError('two_user_turn_unexpected_permission');
    }
    if (budget != null) remaining;
    final update = deny
        ? await harness.permissions.denyForRun(
            runId: actualRun,
            category: AgentPermissionCategory.workspaceArtifactWrite,
            scope: pause.permissionScope,
          )
        : await harness.permissions.allowOnceForRun(
            runId: actualRun,
            category: AgentPermissionCategory.workspaceArtifactWrite,
            scope: pause.permissionScope,
          );
    if (!update.applied) {
      throw StateError('two_user_turn_permission_stale');
    }
    receipts.add({
      'run_id': actualRun,
      'tool_call_id': pause.toolCallId,
      'payload_digest': pause.payloadDigest,
      'decision': deny ? 'deny' : 'allow_once',
      'permission_update_applied': true,
    });
    await waitForEvaluationTurnSettled(harness, chat, actualRun);
    firstRunId ??= actualRun;
    return actualRun;
  }
}
