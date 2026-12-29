// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_turn_phase.dart';

import '../../../../../helpers/sync_fixtures.dart';
import '../../../../../helpers/test_database.dart';

void main() {
  for (final status in [AgentRunStatus.completed, AgentRunStatus.failed]) {
    test(
      'stop reason names survive database, JSON and sync (${status.name})',
      () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final runs = AgentRunRepository(db);
        final encryption = await initTestEncryption();
        for (final raw in [
          ...TurnStopReason.values.map((reason) => reason.name),
          'futureUnknownReason',
        ]) {
          final run = await runs.createRun(
            query: '',
            title: 'Round trip',
            runType: 'agent_v2',
            metadata: {'agentRuntimeVersion': 2},
          );
          await runs.markRunTerminalIfActive(
            id: run.id,
            status: status,
            metadataPatch: {'statusReason': raw},
          );
          final stored = await runs.getRun(run.id);
          // AgentRun JSON is also the untyped metadata shape kept by snapshots.
          final restored = AgentRun.fromJson(
            jsonDecode(jsonEncode(stored.toJson())) as Map<String, dynamic>,
          );
          expect(jsonDecode(restored.metadata!)['statusReason'], raw);
          final encrypted = await encryption.encryptAgentRun(
            restored,
            const [],
          );
          final wire = await encryption.decryptAgentRun(encrypted);
          final metadata = runs.decodeMetadata(wire['metadata'] as String?);
          expect(metadata['statusReason'], raw);
          final timeline = AgentRunTimelineState.fromRun(
            syncId: stored.syncId!,
            run: stored,
            steps: const [],
            permissionState: AgentPermissionState.empty,
            metadata: metadata,
            now: stored.updatedAt,
          );
          expect(timeline.statusReason, raw);
          final decoded = RuntimeTurnStatus.fromTimeline(timeline);
          if (raw == 'futureUnknownReason') {
            expect(
              decoded.phase,
              status == AgentRunStatus.completed
                  ? RuntimeTurnPhase.completed
                  : RuntimeTurnPhase.failed,
            );
            if (status == AgentRunStatus.failed) {
              expect(decoded.failureReason, RuntimeFailureReason.unknown);
            }
          }
        }
      },
    );
  }
}
