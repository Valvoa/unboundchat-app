// SPDX-License-Identifier: MIT
import 'package:drift/native.dart';
import 'package:drift/drift.dart' show Migrator;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/database/migrations/migration_v54.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_pause_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/tools/tool_models.dart';

void main() {
  late AppDatabase db;
  late AgentRunRepository runs;
  final now = DateTime.utc(2026, 9, 24, 10);
  const category = AgentPermissionCategory.workspaceContentRead;

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    runs = AgentRunRepository(db);
  });

  tearDown(() async => db.close());

  Future<AgentRun> waitingRun() async {
    final state = const AgentPermissionState(askFirst: {category})
        .requestConfirmation(
          category: category,
          capabilityName: 'agent_test_read',
          requestedAt: now,
        );
    final run = await runs.createRun(
      query: 'private placeholder',
      title: 'waiting',
      metadata: {agentPermissionsMetadataKey: state.toJson()},
    );
    await runs.updateRun(id: run.id, status: AgentRunStatus.running);
    return runs.getRun(run.id);
  }

  AgentPauseRecord pauseFor(AgentRun run) {
    final arguments = <String, dynamic>{'file_id': 'one'};
    return AgentPauseRecord(
      runId: run.id,
      accountNamespace: 'guest',
      capability: 'agent_test_read',
      arguments: arguments,
      argumentsDigest: AgentPauseRepository.digestArguments(arguments),
      payloadDigest: AgentPauseRepository.digestArguments(arguments),
      permissionCategory: category.jsonName,
      permissionScope: null,
      deadline: now.add(AgentPermissionRequest.maximumWait),
      stepId: 7,
      toolCallId: 'tool-1',
      continuation: {
        'version': 1,
        'pendingTools': [
          const ToolCall(
            id: 'tool-1',
            name: 'agent_test_read',
            arguments: {'file_id': 'one'},
          ).toJson(),
        ],
      },
    );
  }

  test('restart keeps a valid local permission wait', () async {
    final run = await waitingRun();
    await runs.pauses.save(pauseFor(run));

    final reconciled = await runs.reconcileInterruptedActiveRuns(
      safeMessage: AgentRunLifecycle.interruptedSafeMessage,
      clock: () => now.add(const Duration(minutes: 1)),
    );

    expect(reconciled, 0);
    expect((await runs.getRun(run.id)).status, AgentRunStatus.running);
    expect((await runs.pauses.get(run.id))!.arguments, {'file_id': 'one'});
  });

  test('synced waiting run without local pause is interrupted', () async {
    final run = await waitingRun();
    final reconciled = await runs.reconcileInterruptedActiveRuns(
      safeMessage: AgentRunLifecycle.interruptedSafeMessage,
      clock: () => now.add(const Duration(minutes: 1)),
    );
    expect(reconciled, 1);
    expect((await runs.getRun(run.id)).status, AgentRunStatus.failed);
  });

  test('restart after deadline expires and clears local pause', () async {
    final run = await waitingRun();
    await runs.pauses.save(pauseFor(run));
    final approval = await AgentPermissionService(
      runs,
      clock: () => now.add(const Duration(minutes: 1)),
    ).allowOnceForRun(runId: run.id, category: category);
    expect(approval.applied, isTrue);
    await runs.reconcileInterruptedActiveRuns(
      safeMessage: AgentRunLifecycle.interruptedSafeMessage,
      clock: () => now.add(AgentPermissionRequest.maximumWait),
    );
    final settled = await runs.getRun(run.id);
    expect(settled.status, AgentRunStatus.cancelled);
    expect(
      runs.decodeMetadata(settled.metadata)[AgentRunLifecycle.statusReason],
      AgentRunLifecycle.permissionWaitExpired,
    );
    expect(await runs.pauses.get(run.id), isNull);
  });

  test('payload arguments altered after save cannot keep the wait', () async {
    final run = await waitingRun();
    await runs.pauses.save(pauseFor(run));
    await db.customStatement(
      'UPDATE agent_permission_pauses SET arguments_json = ? WHERE run_id = ?',
      ['{"file_id":"changed"}', run.id],
    );
    await runs.reconcileInterruptedActiveRuns(
      safeMessage: AgentRunLifecycle.interruptedSafeMessage,
      clock: () => now.add(const Duration(minutes: 1)),
    );
    final settled = await runs.getRun(run.id);
    expect(settled.status, AgentRunStatus.failed);
    expect(
      runs.decodeMetadata(settled.metadata)[AgentRunLifecycle.statusReason],
      'permission_payload_changed',
    );
    expect(await runs.pauses.get(run.id), isNull);
  });

  test('payload digest altered after save is refused', () async {
    final run = await waitingRun();
    await runs.pauses.save(pauseFor(run));
    await db.customStatement(
      'UPDATE agent_permission_pauses SET payload_digest = ? WHERE run_id = ?',
      [''.padRight(64, '0'), run.id],
    );
    await runs.reconcileInterruptedActiveRuns(
      safeMessage: AgentRunLifecycle.interruptedSafeMessage,
      clock: () => now.add(const Duration(minutes: 1)),
    );
    final settled = await runs.getRun(run.id);
    expect(settled.status, AgentRunStatus.failed);
    expect(
      runs.decodeMetadata(settled.metadata)[AgentRunLifecycle.statusReason],
      'permission_payload_changed',
    );
    expect(await runs.pauses.get(run.id), isNull);
  });

  test('wrong account plus approval after restart is refused', () async {
    final run = await waitingRun();
    await runs.pauses.save(pauseFor(run));
    final approval = await AgentPermissionService(
      runs,
      clock: () => now.add(const Duration(minutes: 1)),
    ).allowOnceForRun(runId: run.id, category: category);
    expect(approval.applied, isTrue);
    await db.customStatement(
      'UPDATE agent_permission_pauses SET account_namespace = ? WHERE run_id = ?',
      ['other-account', run.id],
    );
    await runs.reconcileInterruptedActiveRuns(
      safeMessage: AgentRunLifecycle.interruptedSafeMessage,
      clock: () => now.add(const Duration(minutes: 1)),
    );
    final settled = await runs.getRun(run.id);
    expect(settled.status, AgentRunStatus.failed);
    expect(
      runs.decodeMetadata(settled.metadata)[AgentRunLifecycle.statusReason],
      'permission_account_changed',
    );
    expect(await runs.pauses.get(run.id), isNull);
  });

  test('deny after restart settles and removes the pause', () async {
    final run = await waitingRun();
    await runs.pauses.save(pauseFor(run));
    final decision = await AgentPermissionService(
      runs,
      clock: () => now.add(const Duration(minutes: 1)),
    ).denyForRun(runId: run.id, category: category);
    expect(decision.applied, isTrue);
    await runs.reconcileInterruptedActiveRuns(
      safeMessage: AgentRunLifecycle.interruptedSafeMessage,
      clock: () => now.add(const Duration(minutes: 1)),
    );
    final settled = await runs.getRun(run.id);
    expect(settled.status, AgentRunStatus.cancelled);
    expect(
      runs.decodeMetadata(settled.metadata)[AgentRunLifecycle.statusReason],
      'permission_denied',
    );
    expect(await runs.pauses.get(run.id), isNull);
  });

  test('claimed call is never retried after another restart', () async {
    final run = await waitingRun();
    await runs.pauses.save(pauseFor(run));
    final approval = await AgentPermissionService(
      runs,
      clock: () => now.add(const Duration(minutes: 1)),
    ).allowOnceForRun(runId: run.id, category: category);
    expect(approval.applied, isTrue);
    final approvedRun = await runs.getRun(run.id);
    final capturedPause = (await runs.pauses.get(run.id))!;
    final admission = LocalDataWorkAdmissionBarrier(db.localDataIdentity);
    final generation = admission.captureGeneration(db.localDataIdentity);
    bool ownerIsCurrent() => admission.graphGeneration == generation;
    Future<bool> claim() => runs.pauses.claimForResume(
      expectedRun: approvedRun,
      expectedPause: capturedPause,
      now: now.add(const Duration(minutes: 1)),
      clock: () => now.add(const Duration(minutes: 1)),
      canWrite: ownerIsCurrent,
    );
    expect(await claim(), isTrue);
    expect(await claim(), isFalse);
    await runs.reconcileInterruptedActiveRuns(
      safeMessage: AgentRunLifecycle.interruptedSafeMessage,
      clock: () => now.add(const Duration(minutes: 1)),
    );
    final settled = await runs.getRun(run.id);
    expect(settled.status, AgentRunStatus.failed);
    expect(
      runs.decodeMetadata(settled.metadata)[AgentRunLifecycle.statusReason],
      'permission_resume_unknown',
    );
  });

  for (final refusal in ['expired deadline', 'replaced owner']) {
    test('approved pause refuses $refusal without recording a claim', () async {
      final run = await waitingRun();
      await runs.pauses.save(pauseFor(run));
      final approval = await AgentPermissionService(
        runs,
        clock: () => now.add(const Duration(minutes: 1)),
      ).allowOnceForRun(runId: run.id, category: category);
      expect(approval.applied, isTrue);
      final approvedRun = await runs.getRun(run.id);
      final capturedPause = (await runs.pauses.get(run.id))!;
      final admission = LocalDataWorkAdmissionBarrier(db.localDataIdentity);
      final generation = admission.captureGeneration(db.localDataIdentity);
      if (refusal == 'replaced owner') {
        await admission.closeAndWait();
        admission.open(db.localDataIdentity);
      }
      expect(
        await runs.pauses.claimForResume(
          expectedRun: approvedRun,
          expectedPause: capturedPause,
          now: now.add(const Duration(minutes: 1)),
          clock: () => refusal == 'expired deadline'
              ? capturedPause.deadline
              : now.add(const Duration(minutes: 1)),
          canWrite: () => admission.graphGeneration == generation,
        ),
        isFalse,
      );
      expect((await runs.pauses.get(run.id))?.claimedAt, isNull);
      expect((await runs.getRun(run.id)).status, AgentRunStatus.running);
    });
  }

  test('direct run settlement also deletes the local pause', () async {
    final run = await waitingRun();
    await runs.pauses.save(pauseFor(run));
    await db.customStatement('UPDATE agent_runs SET status = ? WHERE id = ?', [
      'completed',
      run.id,
    ]);
    expect(await runs.pauses.get(run.id), isNull);
  });

  test('v54 migration creates the local pause table', () async {
    await db.customStatement('DROP TABLE agent_permission_pauses');
    expect(await db.tableExists('agent_permission_pauses'), isFalse);
    await migrateToV54(Migrator(db), db);
    expect(await db.tableExists('agent_permission_pauses'), isTrue);
    await migrateToV54(Migrator(db), db);
  });

  test('pause table is local only', () async {
    final run = await waitingRun();
    await runs.pauses.save(pauseFor(run));
    expect(await runs.pauses.get(run.id), isNotNull);
    expect(await db.select(db.syncQueue).get(), isEmpty);
  });
}
