// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/widgets.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/services/agent/agent_orchestrator_models.dart';
import 'package:unboundchat/services/agent/agent_run_notification_service.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/facade/agent_runtime_facade_impl.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<List<String>> finish({
    required String runType,
    required Map<String, dynamic> finalMetadata,
    AgentRunStatus finalStatus = AgentRunStatus.completed,
    String? waitingProgress,
    List<String>? bodies,
    AgentRunNotificationStrings? strings,
  }) async {
    final runs = StreamController<List<AgentRun>>(sync: true);
    final payloads = <String>[];
    final service = AgentRunNotificationService(
      runs: runs.stream,
      decodeMetadata: (raw) => raw == null
          ? <String, dynamic>{}
          : (jsonDecode(raw) as Map).cast<String, dynamic>(),
      notify: (_, body, payload) async {
        payloads.add(payload);
        bodies?.add(body);
      },
      isForeground: () => false,
      isSupportedPlatform: () => true,
    );
    if (strings != null) service.setLocalizedStrings(strings);
    await service.initialize();
    final start = {'agentRuntimeVersion': 2, 'v2ToolCallCount': 0};
    runs.add([_run(runType, AgentRunStatus.running, start)]);
    await service.flushPendingNotifications();
    runs.add([_run(runType, AgentRunStatus.running, start)]);
    await service.flushPendingNotifications();
    if (waitingProgress != null) {
      runs.add([
        _run(runType, AgentRunStatus.running, start, progress: waitingProgress),
      ]);
      await service.flushPendingNotifications();
    }
    runs.add([_run(runType, finalStatus, finalMetadata)]);
    await service.flushPendingNotifications();
    await service.dispose();
    await runs.close();
    return payloads;
  }

  test('a v2 plain chat answer does not notify when it finishes', () async {
    expect(
      await finish(
        runType: 'agent_v2',
        finalMetadata: {'agentRuntimeVersion': 2, 'v2ToolCallCount': 0},
      ),
      isEmpty,
    );
    expect(
      await finish(
        runType: 'agent_v2',
        finalStatus: AgentRunStatus.failed,
        finalMetadata: {'agentRuntimeVersion': 2, 'v2ToolCallCount': 0},
      ),
      isEmpty,
    );
  });

  test('a v2 turn that used tools notifies like any run', () async {
    expect(
      await finish(
        runType: 'agent_v2',
        finalMetadata: {'agentRuntimeVersion': 2, 'v2ToolCallCount': 4},
      ),
      ['agentRun:sync-1'],
    );
  });

  test('a v2 turn waiting on approval still asks for input', () async {
    expect(
      await finish(
        runType: 'agent_v2',
        waitingProgress: AgentOrchestratorProgress.waitingForPermission,
        finalMetadata: {'agentRuntimeVersion': 2, 'v2ToolCallCount': 1},
      ),
      ['agentRun:sync-1', 'agentRun:sync-1'],
    );
  });

  for (final summary in [true, false]) {
    test('a time cap notification uses the time text ($summary)', () async {
      final bodies = <String>[];
      await finish(
        runType: 'agent_v2',
        finalStatus: summary ? AgentRunStatus.completed : AgentRunStatus.failed,
        finalMetadata: {
          'agentRuntimeVersion': 2,
          'v2ToolCallCount': 4,
          'statusReason': summary ? 'timeCapSummary' : 'timeCapNoSummary',
        },
        bodies: bodies,
      );
      expect(bodies, [
        summary
            ? 'Reached the time limit. The answer sums up the work so far.'
            : 'The turn reached its time limit without an answer.',
      ]);
    });
  }

  for (final reason in [
    TurnStopReason.budgetExhausted,
    TurnStopReason.timeCapSummary,
  ]) {
    for (final closing in [TurnClosing.canned, TurnClosing.model]) {
      test(
        'a ${closing.name} time-limit closing at ${reason.name} '
        '${closing == TurnClosing.canned ? 'says it has no answer' : 'sums up the work'}',
        () async {
          // The final row is the one the facade stores for this outcome.
          final terminal = runtimeTurnTerminal(
            TurnOutcome(
              reason: reason,
              finalText: 'The closing line.',
              iterationsUsed: 9,
              toolCallCount: 4,
              reviewMemory: false,
              reviewSkills: false,
              closing: closing,
            ),
          );
          final bodies = <String>[];
          await finish(
            runType: 'agent_v2',
            finalStatus: terminal.status,
            finalMetadata: {
              'agentRuntimeVersion': 2,
              'v2ToolCallCount': 4,
              'statusReason': terminal.statusReason,
            },
            bodies: bodies,
          );
          expect(bodies, [
            closing == TurnClosing.canned
                ? 'The turn reached its time limit without an answer.'
                : 'Reached the time limit. The answer sums up the work so far.',
          ]);
        },
      );
    }
  }

  test('time cap notification uses the chosen locale', () async {
    final l10n = lookupAppLocalizations(const Locale('de'));
    final bodies = <String>[];
    await finish(
      runType: 'agent_v2',
      finalMetadata: {
        'agentRuntimeVersion': 2,
        'v2ToolCallCount': 4,
        'statusReason': 'timeCapSummary',
      },
      bodies: bodies,
      strings: AgentRunNotificationStrings(
        finished: l10n.agentRunNotificationFinished,
        needsInput: l10n.agentRunNotificationNeedsInput,
        failed: l10n.agentRunNotificationFailed,
        timeCapSummary: l10n.runtimeActivityTimeCapSummary,
        timeCapNoSummary: l10n.agentRuntimeTimeCapNoSummary,
        channelName: l10n.agentRunNotificationChannelName,
        channelDescription: l10n.agentRunNotificationChannelDescription,
      ),
    );
    expect(bodies, [
      'Zeitlimit erreicht. Die Antwort fasst die bisherige Arbeit zusammen.',
    ]);
  });

  test('background learning runs never notify', () async {
    expect(
      await finish(
        runType: 'agent_v2_review',
        waitingProgress: AgentOrchestratorProgress.waitingForPermission,
        finalMetadata: {'agentRuntimeVersion': 2, 'v2ToolCallCount': 2},
      ),
      isEmpty,
    );
  });
}

AgentRun _run(
  String runType,
  AgentRunStatus status,
  Map<String, dynamic> metadata, {
  String? progress,
}) {
  final now = DateTime.utc(2026, 9, 27);
  return AgentRun(
    id: 1,
    title: 'Plan the trip',
    query: 'Agent request (12 bytes)',
    runType: runType,
    status: status,
    progressLabel: progress,
    metadata: jsonEncode(metadata),
    createdAt: now,
    updatedAt: now,
    syncId: 'sync-1',
    localRevision: 0,
    pendingSync: false,
    isDeleted: false,
  );
}
