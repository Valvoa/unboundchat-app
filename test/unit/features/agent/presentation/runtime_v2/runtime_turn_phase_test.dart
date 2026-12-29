// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'package:flutter/widgets.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_activity_labels.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_turn_phase.dart';

AgentRunTimelineState timeline(
  AgentRunStatus status, {
  String? reason,
  bool pendingPermission = false,
}) {
  final now = DateTime(2026, 9, 27);
  final metadata = <String, dynamic>{
    'agentRuntimeVersion': 2,
    'statusReason': ?reason,
  };
  final run = AgentRun(
    id: 41,
    title: 'Chat',
    query: 'Agent request (4 bytes)',
    runType: 'agent_v2',
    status: status,
    metadata: jsonEncode(metadata),
    createdAt: now,
    updatedAt: now,
    syncId: 'run-41',
    localRevision: 0,
    pendingSync: false,
    isDeleted: false,
  );
  var permissions = AgentPermissionState.empty;
  if (pendingPermission) {
    permissions = permissions.requestConfirmation(
      category: AgentPermissionCategory.workspaceMetadataList,
      capabilityName: 'agent_ask_user',
      requestedAt: now.toUtc(),
      scope: 'q-abc',
    );
  }
  return AgentRunTimelineState.fromRun(
    syncId: 'run-41',
    run: run,
    steps: const [],
    permissionState: permissions,
    metadata: metadata,
    now: now,
  );
}

void main() {
  test('free-tier refusal uses the existing specific explanation', () {
    final status = RuntimeTurnStatus.fromTimeline(
      timeline(AgentRunStatus.failed, reason: 'freeTierRejected'),
    );
    final l10n = lookupAppLocalizations(const Locale('ru'));
    expect(status.failureReason, RuntimeFailureReason.freeTierRejected);
    expect(
      runtimeFailureExplanation(l10n, status.failureReason),
      l10n.freeTierUnavailableError,
    );
  });
  test('live runs are working or waiting on the user', () {
    expect(
      RuntimeTurnStatus.fromTimeline(timeline(AgentRunStatus.running)).phase,
      RuntimeTurnPhase.working,
    );
    final waiting = RuntimeTurnStatus.fromTimeline(
      timeline(AgentRunStatus.running, pendingPermission: true),
    );
    expect(waiting.phase, RuntimeTurnPhase.waitingForUser);
    expect(waiting.isActive, isTrue);
  });

  test('terminal reasons map to honest phases', () {
    RuntimeTurnPhase phase(AgentRunStatus status, String? reason) =>
        RuntimeTurnStatus.fromTimeline(timeline(status, reason: reason)).phase;
    expect(
      phase(AgentRunStatus.completed, 'completed'),
      RuntimeTurnPhase.completed,
    );
    expect(
      phase(AgentRunStatus.completed, 'iterationCapSummary'),
      RuntimeTurnPhase.iterationCapSummary,
    );
    expect(
      phase(AgentRunStatus.failed, 'iterationCapNoSummary'),
      RuntimeTurnPhase.iterationCapNoSummary,
    );
    expect(
      phase(AgentRunStatus.failed, 'interrupted'),
      RuntimeTurnPhase.interrupted,
    );
    expect(
      phase(AgentRunStatus.cancelled, 'cancelled'),
      RuntimeTurnPhase.cancelled,
    );
    expect(
      phase(AgentRunStatus.failed, 'modelFailed'),
      RuntimeTurnPhase.failed,
    );
  });

  test('time caps have their own terminal phases', () {
    expect(
      RuntimeTurnStatus.fromTimeline(
        timeline(AgentRunStatus.completed, reason: 'timeCapSummary'),
      ).phase.name,
      'timeCapSummary',
    );
    expect(
      RuntimeTurnStatus.fromTimeline(
        timeline(AgentRunStatus.failed, reason: 'timeCapNoSummary'),
      ).phase.name,
      'timeCapNoSummary',
    );
  });

  for (final reason in ['budgetExhausted', 'watchdogSettled']) {
    for (final status in [AgentRunStatus.completed, AgentRunStatus.failed]) {
      test('$reason $status offers a continuation', () {
        expect(
          RuntimeTurnStatus.fromTimeline(
            timeline(status, reason: reason),
          ).isBudgetStop,
          isTrue,
        );
      });
    }
    test('user cancellation wins over stale $reason', () {
      expect(
        RuntimeTurnStatus.fromTimeline(
          timeline(AgentRunStatus.cancelled, reason: reason),
        ).isBudgetStop,
        isFalse,
      );
    });
  }

  test('the shared time-limit stop check agrees with the phase', () {
    // Every reason a run can store, plus the legacy aliases and an unknown.
    final reasons = <String?>{
      null,
      for (final reason in TurnStopReason.values) reason.name,
      'apiKeyRejected',
      'modelUnavailable',
      'invalidRequest',
      'freeTierRejected',
      'freeTierContextOverflow',
      'iteration_cap',
      'persistence_failed',
      'something_new',
    };
    for (final status in AgentRunStatus.values) {
      if (status == AgentRunStatus.queued || status == AgentRunStatus.running) {
        continue;
      }
      for (final reason in reasons) {
        expect(
          agentRunStoppedAtTimeLimit(status, reason),
          RuntimeTurnStatus.fromTimeline(
                timeline(status, reason: reason),
              ).phase ==
              RuntimeTurnPhase.timeCapNoSummary,
          reason: '${status.name}/$reason',
        );
      }
    }
    expect(
      agentRunStoppedAtTimeLimit(AgentRunStatus.failed, 'timeCapNoSummary'),
      isTrue,
    );
    expect(
      agentRunStoppedAtTimeLimit(AgentRunStatus.completed, 'timeCapSummary'),
      isFalse,
    );
  });

  test('failures keep their real reason', () {
    RuntimeFailureReason? reason(String raw) => RuntimeTurnStatus.fromTimeline(
      timeline(AgentRunStatus.failed, reason: raw),
    ).failureReason;
    expect(reason('modelFailed'), RuntimeFailureReason.model);
    expect(reason('invalidRequest'), RuntimeFailureReason.invalidRequest);
    expect(reason('contextOverflow'), RuntimeFailureReason.context);
    expect(
      reason('freeTierContextOverflow'),
      RuntimeFailureReason.freeTierContext,
    );
    expect(reason('contentPolicy'), RuntimeFailureReason.contentPolicy);
    expect(reason('persistenceFailed'), RuntimeFailureReason.storage);
    expect(reason('guardrailHalt'), RuntimeFailureReason.repeating);
    expect(reason('budgetBlocked'), RuntimeFailureReason.budget);
    expect(reason('budget_exceeded'), RuntimeFailureReason.budget);
    expect(reason('account_changed'), RuntimeFailureReason.account);
    expect(reason('consentBlocked'), RuntimeFailureReason.consent);
    expect(reason('background_lease'), RuntimeFailureReason.background);
    expect(reason('something_new'), RuntimeFailureReason.unknown);
  });
}
