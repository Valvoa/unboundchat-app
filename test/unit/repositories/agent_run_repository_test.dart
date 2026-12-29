// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_email_draft.dart';
import 'package:unboundchat/features/agent/domain/agent_email_draft_provider_action.dart';
import 'package:unboundchat/features/agent/domain/agent_external_action_draft.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../helpers/test_database.dart';

class _RecordingAgentRunQueueManager extends SyncQueueManager {
  _RecordingAgentRunQueueManager(super.db);

  final operations = <SyncOperation>[];

  @override
  Future<int> enqueueAgentRun({
    required int runId,
    required String syncId,
    required SyncOperation operation,
    bool skipIfExists = false,
  }) async {
    operations.add(operation);
    return operations.length;
  }
}

class _CountingMetadataRepository extends AgentRunRepository {
  _CountingMetadataRepository(super.db);

  var writes = 0;

  @override
  Future<AgentRunMetadataMutationResult> updateActiveRunMetadata({
    required int id,
    required Map<String, dynamic>? Function(Map<String, dynamic> metadata)
    update,
  }) {
    writes++;
    return super.updateActiveRunMetadata(id: id, update: update);
  }
}

/// Holds the search for earlier email sends until [until].
class _SlowEmailSendLookup extends QueryInterceptor {
  late DateTime until;
  var lookups = 0;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    if (args.contains('%email_send%')) {
      lookups++;
      while (DateTime.now().isBefore(until)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }
    return executor.runSelect(statement, args);
  }
}

void main() {
  late AppDatabase db;
  late AgentRunRepository repository;

  setUp(() {
    db = createTestDatabase();
    repository = AgentRunRepository(db);
  });

  tearDown(() async {
    await db.close();
  });

  test('whole-map metadata writes cannot forge observed URL digests', () async {
    final run = await repository.createRun(
      query: 'test',
      title: 'test',
      metadata: {
        agentObservedUrlDigestsMetadataKey: ['a' * 32],
      },
    );
    await repository.updateRun(
      id: run.id,
      metadata: {
        agentObservedUrlDigestsMetadataKey: ['b' * 32],
      },
    );
    final stored = repository.decodeMetadata(
      (await repository.getRun(run.id)).metadata,
    );
    expect(stored[agentObservedUrlDigestsMetadataKey], ['a' * 32]);
  });

  for (final scenario in [
    (
      name: 'normal',
      hours: [1, 12, 24],
      remaining: [23, 12, 0],
      jumps: [0, 0, 0],
    ),
    (
      name: 'one backward',
      hours: [12, 6, 18],
      remaining: [12, 12, 0],
      jumps: [0, 1, 1],
    ),
    (
      name: 'three backward',
      hours: [-1, -2, -3],
      remaining: [24, 24, 0],
      jumps: [1, 2, 3],
    ),
    (name: 'forward', hours: [30], remaining: [0], jumps: [0]),
  ]) {
    test('observed budget survives every restart: ${scenario.name}', () async {
      final start = DateTime.utc(2026, 9, 20);
      final run = await repository.createRun(
        query: 'test',
        title: 'test',
        metadata: {
          agentPermissionsMetadataKey: AgentPermissionState.empty
              .requestConfirmation(
                category: AgentPermissionCategory.browserSubmit,
                capabilityName: 'submit',
                requestedAt: start,
              )
              .toJson(),
        },
      );
      for (var i = 0; i < scenario.hours.length; i++) {
        final restarted = AgentRunRepository(db);
        final now = start.add(Duration(hours: scenario.hours[i]));
        final expired = await restarted.expirePermissionWaitIfActive(
          id: run.id,
          clock: () => now,
        );
        expect(expired, scenario.remaining[i] == 0);
        final stored = await restarted.getRun(run.id);
        final metadata = restarted.decodeMetadata(stored.metadata);
        if (expired) {
          expect(stored.status, AgentRunStatus.cancelled);
          expect(metadata['statusReason'], 'permission_wait_expired');
          expect(stored.localRevision, 1);
        } else {
          final pending = metadata[agentPermissionsMetadataKey]['pending'][0];
          expect(pending['lastObservedAt'], now.toIso8601String());
          expect(
            pending['remainingAtLastObservation'],
            Duration(hours: scenario.remaining[i]).inMicroseconds,
          );
          expect(pending['backwardJumps'], scenario.jumps[i]);
        }
      }
    });
  }

  test(
    'restart expires overdue permission before interrupted recovery',
    () async {
      final run = await repository.createRun(
        query: 'test',
        title: 'test',
        metadata: {
          agentPermissionsMetadataKey: AgentPermissionState.empty
              .requestConfirmation(
                category: AgentPermissionCategory.browserSubmit,
                capabilityName: 'submit',
                requestedAt: DateTime.utc(2020),
              )
              .toJson(),
        },
      );
      final restarted = AgentRunRepository(db);
      await restarted.reconcileInterruptedActiveRuns(
        safeMessage: 'interrupted',
      );
      final stored = await restarted.getRun(run.id);
      expect(stored.status, AgentRunStatus.cancelled);
      expect(
        restarted.decodeMetadata(stored.metadata)['statusReason'],
        'permission_wait_expired',
      );
      expect(stored.errorMessage, isNull);
    },
  );

  test(
    'unexpired legacy orphan is interrupted with the original deadline',
    () async {
      final start = DateTime.utc(2026, 9, 20);
      final permissions = AgentPermissionState.empty
          .requestConfirmation(
            category: AgentPermissionCategory.browserSubmit,
            capabilityName: 'submit',
            requestedAt: start,
          )
          .toJson();
      (permissions['pending'] as List).single.remove('expiresAt');
      final run = await repository.createRun(
        query: 'test',
        title: 'test',
        metadata: {agentPermissionsMetadataKey: permissions},
      );
      final restarted = AgentRunRepository(db);
      await restarted.reconcileInterruptedActiveRuns(
        safeMessage: 'interrupted',
        clock: () => start.add(const Duration(hours: 1)),
      );
      final stored = await restarted.getRun(run.id);
      expect(stored.status, AgentRunStatus.failed);
      final metadata = restarted.decodeMetadata(stored.metadata);
      expect(metadata['statusReason'], 'interrupted');
      expect(
        metadata[agentPermissionsMetadataKey]['pending'][0]['expiresAt'],
        start.add(const Duration(hours: 24)).toIso8601String(),
      );
    },
  );

  test('unreadable metadata fails a waiting run closed', () async {
    final run = await repository.createRun(query: 'test', title: 'test');
    await (db.update(db.agentRuns)..where((t) => t.id.equals(run.id))).write(
      const AgentRunsCompanion(metadata: Value('{not json')),
    );
    // The repair seam rewrites the blob in the same transaction, so it keeps
    // a corrupt run answerable instead of cancelling it.
    expect(
      await repository.expirePermissionWaitIfActive(
        id: run.id,
        clock: () => DateTime.utc(2026, 9, 20),
        expireOnMalformedMetadata: false,
      ),
      isFalse,
    );
    expect((await repository.getRun(run.id)).status, AgentRunStatus.queued);

    expect(
      await repository.expireActivePermissionWaits(
        clock: () => DateTime.utc(2026, 9, 20),
      ),
      1,
    );
    final stored = await repository.getRun(run.id);
    expect(stored.status, AgentRunStatus.cancelled);
    expect(
      repository.decodeMetadata(
        stored.metadata,
      )[AgentRunLifecycle.statusReason],
      AgentRunLifecycle.permissionWaitExpired,
    );
  });

  test('quiet minute polls persist the budget in coarse buckets', () async {
    final start = DateTime.utc(2026, 9, 20);
    final counting = _CountingMetadataRepository(db);
    final run = await counting.createRun(
      query: 'test',
      title: 'test',
      metadata: {
        agentPermissionsMetadataKey: AgentPermissionState.empty
            .requestConfirmation(
              category: AgentPermissionCategory.browserSubmit,
              capabilityName: 'submit',
              requestedAt: start,
            )
            .toJson(),
      },
    );
    const polls = 120;
    for (var minute = 1; minute <= polls; minute++) {
      final now = start.add(Duration(minutes: minute));
      expect(
        await counting.expirePermissionWaitIfActive(
          id: run.id,
          clock: () => now,
        ),
        isFalse,
      );
    }
    expect(counting.writes, lessThanOrEqualTo((polls / 15).ceil()));
    expect(counting.writes, greaterThan(0));
    final pending = AgentPermissionState.fromRunMetadata(
      counting.decodeMetadata((await counting.getRun(run.id)).metadata),
    ).pendingRequests.single;
    // Unpersisted minutes are still charged on the next observation.
    expect(pending.expiresAt, start.add(const Duration(hours: 24)));
    expect(
      pending.remainingAtLastObservation,
      lessThanOrEqualTo(const Duration(hours: 22, minutes: 15)),
    );

    // The final stretch is always material, as is a backward jump.
    final writesBefore = counting.writes;
    for (var minute = 1; minute <= 3; minute++) {
      final now = start.add(Duration(hours: 23, minutes: 55 + minute));
      await counting.expirePermissionWaitIfActive(id: run.id, clock: () => now);
    }
    expect(counting.writes, writesBefore + 3);
    await counting.expirePermissionWaitIfActive(
      id: run.id,
      clock: () => start.add(const Duration(hours: 23, minutes: 50)),
    );
    expect(counting.writes, writesBefore + 4);
    expect((await counting.getRun(run.id)).status, AgentRunStatus.queued);
  });

  test('expired child ends the active family once', () async {
    final parent = await repository.createRun(query: 'parent', title: 'parent');
    final child = await repository.createRun(
      query: 'child',
      title: 'child',
      parentRunId: parent.id,
      metadata: {
        agentPermissionsMetadataKey: AgentPermissionState.empty
            .requestConfirmation(
              category: AgentPermissionCategory.browserSubmit,
              capabilityName: 'submit',
              requestedAt: DateTime.utc(2020),
            )
            .toJson(),
      },
    );
    final sibling = await repository.createRun(
      query: 'sibling',
      title: 'sibling',
      parentRunId: parent.id,
    );
    await repository.expirePermissionWaitIfActive(id: child.id);
    for (final id in [parent.id, child.id, sibling.id]) {
      final stored = await repository.getRun(id);
      expect(stored.status, AgentRunStatus.cancelled);
      expect(stored.localRevision, 1);
      expect(
        repository.decodeMetadata(stored.metadata)['statusReason'],
        'permission_wait_expired',
      );
    }
  });

  test('stale cancellation cannot replace expiry or revive the run', () async {
    final run = await repository.createRun(
      query: 'test',
      title: 'test',
      metadata: {
        agentPermissionsMetadataKey: AgentPermissionState.empty
            .requestConfirmation(
              category: AgentPermissionCategory.browserSubmit,
              capabilityName: 'submit',
              requestedAt: DateTime.utc(2020),
            )
            .toJson(),
      },
    );
    await repository.expirePermissionWaitIfActive(id: run.id);
    await repository.updateRun(
      id: run.id,
      status: AgentRunStatus.running,
      progressLabel: 'cancelling',
      metadata: {'statusReason': 'cancelling'},
    );
    final stored = await repository.getRun(run.id);
    expect(stored.status, AgentRunStatus.cancelled);
    expect(
      repository.decodeMetadata(stored.metadata)['statusReason'],
      'permission_wait_expired',
    );
    await repository.updateMetadata(
      id: run.id,
      update: (metadata) => {
        ...metadata,
        'statusReason': 'cancelled',
        'costSettled': true,
      },
    );
    final settled = repository.decodeMetadata(
      (await repository.getRun(run.id)).metadata,
    );
    expect(settled['statusReason'], 'permission_wait_expired');
    expect(settled['costSettled'], isTrue);
  });

  group('AgentRunRepository', () {
    test(
      'terminal transitions enqueue once and continuations enqueue updates',
      () async {
        final queue = _RecordingAgentRunQueueManager(db);
        final syncingRepository = AgentRunRepository(db, queue);
        final run = await syncingRepository.createRun(
          query: 'Agent request',
          title: 'Terminal sync',
        );

        expect(
          await syncingRepository.markRunTerminalIfActive(
            id: run.id,
            status: AgentRunStatus.completed,
            resultMarkdown: 'Done',
          ),
          isTrue,
        );
        var stored = await syncingRepository.getRun(run.id);
        expect(stored.pendingSync, isTrue);
        expect(stored.localRevision, 1);
        expect(queue.operations, [SyncOperation.create]);

        expect(
          await syncingRepository.markRunTerminalIfActive(
            id: run.id,
            status: AgentRunStatus.failed,
          ),
          isFalse,
        );
        expect(queue.operations, [SyncOperation.create]);

        await syncingRepository.updateRun(
          id: run.id,
          status: AgentRunStatus.running,
        );
        expect(
          await syncingRepository.markRunTerminalIfActive(
            id: run.id,
            status: AgentRunStatus.completed,
            resultMarkdown: 'Continued',
          ),
          isTrue,
        );
        stored = await syncingRepository.getRun(run.id);
        expect(stored.localRevision, 2);
        expect(stored.pendingSync, isTrue);
        expect(queue.operations, [SyncOperation.create, SyncOperation.update]);
      },
    );

    test('preserves permission metadata across run updates', () async {
      final run = await repository.createRun(
        query: 'Agent request (12 bytes)',
        title: 'Agent run',
        metadata: const {
          'safeCount': 1,
          agentPermissionsMetadataKey: {
            'version': 1,
            'grants': ['workspace_content_read'],
            'denials': <String>[],
            'pending': <Object>[],
          },
        },
      );

      await repository.updateRun(
        id: run.id,
        status: AgentRunStatus.running,
        metadata: const {'statusReason': 'started'},
      );

      final updated = await repository.getRun(run.id);
      final metadata = repository.decodeMetadata(updated.metadata);
      final permissions = AgentPermissionState.fromRunMetadata(metadata);

      expect(metadata['statusReason'], 'started');
      expect(metadata['safeCount'], isNull);
      expect(
        permissions.grants,
        contains(AgentPermissionCategory.workspaceContentRead),
      );
    });

    test(
      'creates sanitized external action drafts and preserves them across updates',
      () async {
        final now = DateTime.utc(2026, 6, 8, 12);
        final run = await repository.createRun(
          query: 'Agent request (12 bytes)',
          title: 'Agent run',
        );

        final draft = await repository.createExternalActionDraft(
          runId: run.id,
          provider: 'mail-provider',
          actionType: AgentExternalActionType.emailSend,
          targetSummary:
              'Send to person@example.com via '
              'https://example.com/send?token=secret-token',
          riskLevel: AgentExternalActionRiskLevel.high,
          sanitizedPayloadSummary:
              'subject=Launch token=secret-token body is summarized',
          expiresAt: now.add(const Duration(minutes: 10)),
          now: now,
        );

        await repository.updateRun(
          id: run.id,
          status: AgentRunStatus.running,
          metadata: const {'statusReason': 'started'},
        );

        final updated = await repository.getRun(run.id);
        final metadata = repository.decodeMetadata(updated.metadata);
        final drafts = await repository.listExternalActionDrafts(
          runId: run.id,
          now: now,
        );
        final encoded = updated.metadata ?? '';

        expect(metadata['statusReason'], 'started');
        expect(metadata, contains(agentExternalActionDraftsMetadataKey));
        expect(drafts.single.id, draft.id);
        expect(drafts.single.status, AgentExternalActionDraftStatus.pending);
        expect(drafts.single.targetSummary, contains('[redacted email]'));
        expect(
          drafts.single.targetSummary,
          contains('https://example.com/send'),
        );
        expect(encoded, isNot(contains('person@example.com')));
        expect(encoded, isNot(contains('secret-token')));
      },
    );

    test(
      'confirms, guards, and marks external action drafts executed',
      () async {
        final now = DateTime.utc(2026, 6, 8, 12);
        final bindingHash = agentExternalActionOperationBindingHash(
          provider: 'google-drive',
          actionType: AgentExternalActionType.driveShare,
          payload: const {
            'account_id': 1,
            'item_uuid': 'drive-item-1',
            'recipient_count': 1,
          },
        );
        final otherBindingHash = agentExternalActionOperationBindingHash(
          provider: 'google-drive',
          actionType: AgentExternalActionType.driveShare,
          payload: const {
            'account_id': 1,
            'item_uuid': 'drive-item-2',
            'recipient_count': 1,
          },
        );
        final run = await repository.createRun(
          query: 'Agent request (12 bytes)',
          title: 'Agent run',
        );
        final draft = await repository.createExternalActionDraft(
          runId: run.id,
          provider: 'google-drive',
          actionType: AgentExternalActionType.driveShare,
          targetSummary: '1 selected Drive item',
          riskLevel: AgentExternalActionRiskLevel.high,
          sanitizedPayloadSummary: 'Share link with 1 recipient',
          expiresAt: now.add(const Duration(minutes: 5)),
          operationBindingHash: bindingHash,
          now: now,
        );
        expect(draft.operationBindingHash, bindingHash);
        expect(
          draft.operationBindingVersion,
          agentExternalActionOperationBindingVersion,
        );

        final beforeConfirm = await repository
            .lookupConfirmedExternalActionDraft(
              runId: run.id,
              draftId: draft.id,
              confirmationToken: draft.confirmationToken,
              actionType: AgentExternalActionType.driveShare,
              provider: 'google-drive',
              now: now,
            );
        expect(beforeConfirm.allowed, isFalse);
        expect(
          beforeConfirm.status,
          AgentExternalActionDraftGuardStatus.notConfirmed,
        );

        final wrongToken = await repository.confirmExternalActionDraft(
          runId: run.id,
          draftId: draft.id,
          confirmationToken: 'wrong-token',
          now: now,
        );
        expect(wrongToken.applied, isFalse);
        expect(
          wrongToken.status,
          AgentExternalActionDraftMutationStatus.tokenMismatch,
        );

        final confirmed = await repository.confirmExternalActionDraft(
          runId: run.id,
          draftId: draft.id,
          confirmationToken: draft.confirmationToken,
          now: now,
        );
        expect(confirmed.applied, isTrue);
        expect(
          confirmed.draft!.status,
          AgentExternalActionDraftStatus.confirmed,
        );

        final allowed = await repository.lookupConfirmedExternalActionDraft(
          runId: run.id,
          draftId: draft.id,
          confirmationToken: draft.confirmationToken,
          actionType: AgentExternalActionType.driveShare,
          provider: 'google-drive',
          now: now,
        );
        expect(allowed.allowed, isTrue);

        final missingBinding = await repository.createExternalActionDraft(
          runId: run.id,
          provider: 'google-drive',
          actionType: AgentExternalActionType.driveMove,
          targetSummary: '1 selected Drive item',
          riskLevel: AgentExternalActionRiskLevel.high,
          sanitizedPayloadSummary: 'Move selected item',
          expiresAt: now.add(const Duration(minutes: 5)),
          now: now,
        );
        await repository.confirmExternalActionDraft(
          runId: run.id,
          draftId: missingBinding.id,
          confirmationToken: missingBinding.confirmationToken,
          now: now,
        );
        final missingBindingGuard = await repository
            .lookupConfirmedExternalActionDraft(
              runId: run.id,
              draftId: missingBinding.id,
              confirmationToken: missingBinding.confirmationToken,
              actionType: AgentExternalActionType.driveMove,
              provider: 'google-drive',
              requiredOperationBindingHash: otherBindingHash,
              now: now,
            );
        expect(missingBindingGuard.allowed, isFalse);
        expect(
          missingBindingGuard.status,
          AgentExternalActionDraftGuardStatus.operationBindingMissing,
        );

        final mismatched = await repository.lookupConfirmedExternalActionDraft(
          runId: run.id,
          draftId: draft.id,
          confirmationToken: draft.confirmationToken,
          actionType: AgentExternalActionType.driveShare,
          provider: 'google-drive',
          requiredOperationBindingHash: otherBindingHash,
          now: now,
        );
        expect(mismatched.allowed, isFalse);
        expect(
          mismatched.status,
          AgentExternalActionDraftGuardStatus.operationBindingMismatch,
        );

        final bindingAllowed = await repository
            .lookupConfirmedExternalActionDraft(
              runId: run.id,
              draftId: draft.id,
              confirmationToken: draft.confirmationToken,
              actionType: AgentExternalActionType.driveShare,
              provider: 'google-drive',
              requiredOperationBindingHash: bindingHash,
              now: now,
            );
        expect(bindingAllowed.allowed, isTrue);

        final started = await repository.markExternalActionDraftExecuting(
          runId: run.id,
          draftId: draft.id,
          confirmationToken: draft.confirmationToken,
          actionType: AgentExternalActionType.driveShare,
          provider: 'google-drive',
          requiredOperationBindingHash: bindingHash,
          now: now.add(const Duration(seconds: 1)),
        );
        expect(started.applied, isTrue);
        expect(started.draft!.status, AgentExternalActionDraftStatus.executing);
        expect(
          started.draft!.executionStartedAt,
          now.add(const Duration(seconds: 1)),
        );

        final whileExecuting = await repository
            .lookupConfirmedExternalActionDraft(
              runId: run.id,
              draftId: draft.id,
              confirmationToken: draft.confirmationToken,
              actionType: AgentExternalActionType.driveShare,
              provider: 'google-drive',
              requiredOperationBindingHash: bindingHash,
              now: now.add(const Duration(seconds: 2)),
            );
        expect(whileExecuting.allowed, isFalse);
        expect(
          whileExecuting.status,
          AgentExternalActionDraftGuardStatus.alreadyExecuting,
        );
        final duplicateStart = await repository
            .markExternalActionDraftExecuting(
              runId: run.id,
              draftId: draft.id,
              confirmationToken: draft.confirmationToken,
              actionType: AgentExternalActionType.driveShare,
              provider: 'google-drive',
              requiredOperationBindingHash: bindingHash,
              now: now.add(const Duration(seconds: 2)),
            );
        expect(duplicateStart.applied, isFalse);
        expect(
          duplicateStart.status,
          AgentExternalActionDraftMutationStatus.alreadyExecuting,
        );

        final executed = await repository.markExternalActionDraftExecuted(
          runId: run.id,
          draftId: draft.id,
          confirmationToken: draft.confirmationToken,
          actionType: AgentExternalActionType.driveShare,
          provider: 'google-drive',
          requiredOperationBindingHash: bindingHash,
          now: now.add(const Duration(seconds: 3)),
        );
        expect(executed.applied, isTrue);
        expect(executed.draft!.status, AgentExternalActionDraftStatus.executed);

        final afterExecuted = await repository
            .lookupConfirmedExternalActionDraft(
              runId: run.id,
              draftId: draft.id,
              confirmationToken: draft.confirmationToken,
              actionType: AgentExternalActionType.driveShare,
              provider: 'google-drive',
              requiredOperationBindingHash: bindingHash,
              now: now.add(const Duration(seconds: 4)),
            );
        expect(afterExecuted.allowed, isFalse);
        expect(
          afterExecuted.status,
          AgentExternalActionDraftGuardStatus.alreadyExecuted,
        );

        final replay = await repository.markExternalActionDraftExecuted(
          runId: run.id,
          draftId: draft.id,
          confirmationToken: draft.confirmationToken,
          actionType: AgentExternalActionType.driveShare,
          provider: 'google-drive',
          requiredOperationBindingHash: bindingHash,
          now: now.add(const Duration(seconds: 5)),
        );
        expect(replay.applied, isFalse);
        expect(
          replay.status,
          AgentExternalActionDraftMutationStatus.alreadyExecuted,
        );
      },
    );

    test(
      'settles only the exact claimed attempt as outcome unknown for good',
      () async {
        const emailSend = AgentExternalActionType.emailSend;
        final now = DateTime.utc(2026, 6, 8, 12);
        final run = await repository.createRun(
          query: 'Agent request (12 bytes)',
          title: 'Agent run',
        );
        Future<AgentExternalActionDraft> confirmedDraft() async {
          final draft = await repository.createExternalActionDraft(
            runId: run.id,
            provider: 'gmail',
            actionType: emailSend,
            targetSummary: 'Gmail account 1',
            riskLevel: AgentExternalActionRiskLevel.critical,
            sanitizedPayloadSummary: 'Send reviewed email',
            expiresAt: now.add(const Duration(minutes: 5)),
            now: now,
          );
          await repository.confirmExternalActionDraft(
            runId: run.id,
            draftId: draft.id,
            confirmationToken: draft.confirmationToken,
            now: now,
          );
          return draft;
        }

        Future<AgentExternalActionDraftMutationResult> claim(
          AgentExternalActionDraft draft,
        ) {
          return repository.markExternalActionDraftExecuting(
            runId: run.id,
            draftId: draft.id,
            confirmationToken: draft.confirmationToken,
            actionType: emailSend,
            provider: 'gmail',
            now: now.add(const Duration(seconds: 1)),
          );
        }

        Future<bool> settles(
          AgentExternalActionDraft draft,
          DateTime executionStartedAt, {
          String? confirmationToken,
          AgentExternalActionType actionType = emailSend,
          String provider = 'gmail',
        }) async {
          final result = await repository.markExternalActionDraftOutcomeUnknown(
            runId: run.id,
            draftId: draft.id,
            confirmationToken: confirmationToken ?? draft.confirmationToken,
            actionType: actionType,
            provider: provider,
            executionStartedAt: executionStartedAt,
            now: now.add(const Duration(seconds: 2)),
          );
          return result.applied;
        }

        Future<AgentExternalActionDraftState> storedState() async {
          return AgentExternalActionDraftState.fromRunMetadata(
            repository.decodeMetadata(
              (await repository.getRun(run.id)).metadata,
            ),
          );
        }

        Future<void> expectStored(
          AgentExternalActionDraft draft,
          AgentExternalActionDraftStatus status,
        ) async {
          expect((await storedState()).draftById(draft.id)!.status, status);
        }

        final unclaimed = await confirmedDraft();
        expect(await settles(unclaimed, now), isFalse);
        await expectStored(unclaimed, AgentExternalActionDraftStatus.confirmed);

        final succeeded = await confirmedDraft();
        final succeededClaim = await claim(succeeded);
        await repository.markExternalActionDraftExecuted(
          runId: run.id,
          draftId: succeeded.id,
          confirmationToken: succeeded.confirmationToken,
          actionType: emailSend,
          provider: 'gmail',
          now: now.add(const Duration(seconds: 1)),
        );
        expect(
          await settles(succeeded, succeededClaim.draft!.executionStartedAt!),
          isFalse,
        );
        await expectStored(succeeded, AgentExternalActionDraftStatus.executed);

        final failed = await confirmedDraft();
        final claimedAt = (await claim(failed)).draft!.executionStartedAt!;
        final mismatches = [
          await settles(failed, claimedAt.add(const Duration(microseconds: 1))),
          await settles(failed, claimedAt, confirmationToken: 'other'),
          await settles(failed, claimedAt, provider: 'google-drive'),
          await settles(
            failed,
            claimedAt,
            actionType: AgentExternalActionType.emailProviderDraftCreate,
          ),
        ];
        expect(mismatches, everyElement(isFalse));
        await expectStored(failed, AgentExternalActionDraftStatus.executing);

        expect(await settles(failed, claimedAt), isTrue);

        // The stored JSON round trip and the expiry time change nothing.
        final afterExpiry = now.add(const Duration(hours: 1));
        final guard = await repository.lookupConfirmedExternalActionDraft(
          runId: run.id,
          draftId: failed.id,
          confirmationToken: failed.confirmationToken,
          actionType: emailSend,
          provider: 'gmail',
          now: afterExpiry,
        );
        expect(guard.allowed, isFalse);
        expect(
          guard.status,
          AgentExternalActionDraftGuardStatus.outcomeUnknown,
        );
        expect(
          guard.safeMessage,
          'External action result is unknown. '
          'Check the provider before preparing it again.',
        );
        expect((await claim(failed)).applied, isFalse);
        expect(await settles(failed, claimedAt), isFalse);
        await expectStored(
          failed,
          AgentExternalActionDraftStatus.outcomeUnknown,
        );
        expect(
          (await storedState())
              .visibleDrafts(now: afterExpiry)
              .map((draft) => draft.id),
          contains(failed.id),
        );
      },
    );

    group('hasUnsettledEmailSend', () {
      const emailSend = AgentExternalActionType.emailSend;
      const executed = AgentExternalActionDraftStatus.executed;
      const outcomeUnknown = AgentExternalActionDraftStatus.outcomeUnknown;
      final now = DateTime.utc(2026, 6, 8, 12);
      const email = AgentEmailDraft(
        to: ['ann@example.test', 'bob@example.test'],
        cc: ['cid@example.test'],
        subject: 'Monthly report',
        body: 'Here is the report.\nRegards',
        status: AgentEmailDraftStatus.ready,
      );

      /// Stores a claimed draft in its own run and returns that run's id.
      Future<int> startSend({
        AgentEmailDraft email = email,
        AgentExternalActionType actionType = emailSend,
        AgentExternalActionDraftStatus status = outcomeUnknown,
        bool provenUnsent = false,
        bool confirmedRepeat = false,
        bool withKeys = true,
        String? bindingHash,
        int confirmedSecond = 0,
        int second = 1,
      }) async {
        final startedAt = now.add(Duration(seconds: second));
        final run = await repository.createRun(query: 'Q', title: 'T');
        final draft = await repository.createExternalActionDraft(
          runId: run.id,
          provider: 'gmail',
          actionType: actionType,
          targetSummary: 'Account 1',
          riskLevel: AgentExternalActionRiskLevel.high,
          sanitizedPayloadSummary: 'Reviewed action',
          expiresAt: now.add(const Duration(minutes: 5)),
          operationBindingHash: bindingHash ?? 'a' * 64,
          context: {
            if (withKeys) ...agentEmailMatchKeys(email),
            if (confirmedRepeat) agentRepeatsUnknownEmailSendKey: true,
          },
          now: now,
        );
        await repository.confirmExternalActionDraft(
          runId: run.id,
          draftId: draft.id,
          confirmationToken: draft.confirmationToken,
          now: now.add(Duration(seconds: confirmedSecond)),
        );
        final claim = await repository.markExternalActionDraftExecuting(
          runId: run.id,
          draftId: draft.id,
          confirmationToken: draft.confirmationToken,
          actionType: actionType,
          provider: 'gmail',
          now: startedAt,
        );
        final settled = status == executed
            ? await repository.markExternalActionDraftExecuted(
                runId: run.id,
                draftId: draft.id,
                confirmationToken: draft.confirmationToken,
                actionType: actionType,
                provider: 'gmail',
                now: startedAt,
              )
            : await repository.markExternalActionDraftOutcomeUnknown(
                runId: run.id,
                draftId: draft.id,
                confirmationToken: draft.confirmationToken,
                actionType: actionType,
                provider: 'gmail',
                executionStartedAt: claim.draft!.executionStartedAt!,
                provenUnsent: provenUnsent,
                now: startedAt,
              );
        expect(settled.applied, isTrue);
        return run.id;
      }

      // Another account or file only changes the binding hash.
      Future<bool> asksAbout(AgentEmailDraft email, {String? bindingHash}) =>
          repository.hasUnsettledEmailSend(
            matchKeys: agentEmailMatchKeys(email),
            operationBindingHash: bindingHash ?? 'b' * 64,
          );

      /// Changes the stored text of a run, as damage or another version would.
      Future<void> rewriteStored(
        int runId,
        String Function(String stored) change,
      ) async {
        final stored = (await repository.getRun(runId)).metadata!;
        await (db.update(db.agentRuns)..where((t) => t.id.equals(runId))).write(
          AgentRunsCompanion(metadata: Value(change(stored))),
        );
      }

      String cutOff(String stored) => stored.substring(0, stored.length - 1);

      String Function(String) withDraftFields(Map<String, Object?> fields) =>
          (stored) {
            final metadata = jsonDecode(stored) as Map<String, dynamic>;
            final state = metadata[agentExternalActionDraftsMetadataKey] as Map;
            ((state['drafts'] as List).single as Map).addAll(fields);
            return jsonEncode(metadata);
          };

      for (final (change, changed, same) in [
        ('nothing, from another account or file', email, true),
        (
          'the order, case and field of the recipients, and the text',
          email.copyWith(
            to: ['CID@example.test'],
            cc: ['bob@example.test'],
            bcc: ['ann@example.test', 'Bob@example.test'],
            body: 'The report is ready.',
          ),
          true,
        ),
        (
          'the spacing and case of the subject, and the text',
          email.copyWith(
            subject: '  monthly   REPORT ',
            body: 'The report is ready.',
          ),
          true,
        ),
        (
          'a space of the subject to U+0085, and the text',
          email.copyWith(
            subject: 'Monthly\u0085report',
            body: 'The report is ready.',
          ),
          true,
        ),
        (
          'the spacing and case of the text, and the subject',
          email.copyWith(
            subject: 'June report',
            body: 'Here is the report.   regards\n',
          ),
          true,
        ),
        ('the text', email.copyWith(body: 'The report is ready.'), true),
        ('the subject', email.copyWith(subject: 'June report'), true),
        ('an added recipient', email.copyWith(bcc: ['dan@example.test']), true),
        ('a removed recipient', email.copyWith(cc: []), true),
        (
          'the recipients and the subject',
          email.copyWith(cc: [], subject: 'June report'),
          false,
        ),
        (
          'the recipients and the text',
          email.copyWith(cc: [], body: 'The report is ready.'),
          false,
        ),
        (
          'the subject and the text',
          email.copyWith(subject: 'June report', body: 'It is ready.'),
          false,
        ),
      ]) {
        test(
          '${same ? 'asks' : 'does not ask'} after changing $change',
          () async {
            await startSend();
            expect(await asksAbout(changed), same);
          },
        );
      }

      test('matches a draft without keys only by its binding hash', () async {
        await startSend(withKeys: false);
        expect(await asksAbout(email), isFalse);
        expect(await asksAbout(email, bindingHash: 'a' * 64), isTrue);
      });

      test('ignores every other action type', () async {
        for (final type in AgentExternalActionType.values) {
          if (type != emailSend) await startSend(actionType: type);
        }
        expect(await asksAbout(email, bindingHash: 'a' * 64), isFalse);
      });

      test('an ordinary later send closes nothing', () async {
        await startSend(second: 1);
        await startSend(status: executed, second: 2);
        expect(await asksAbout(email), isTrue);
      });

      test('a sent email to another person hides no unknown one', () async {
        final toAnn = email.copyWith(to: ['ann@example.test'], cc: []);
        final toBob = email.copyWith(
          to: ['bob@example.test'],
          cc: [],
          subject: 'June report',
        );
        final next = toAnn.copyWith(subject: toBob.subject);
        await startSend(email: toAnn, second: 1);
        await startSend(email: toBob, status: executed, second: 2);
        expect(await asksAbout(next), isTrue);

        // Not even a confirmed repeat: it is not the email sent to Ann.
        await startSend(
          email: toBob,
          status: executed,
          confirmedRepeat: true,
          confirmedSecond: 3,
          second: 4,
        );
        expect(await asksAbout(next), isTrue);
      });

      test('a confirmed copy to another person closes nothing', () async {
        final toAnn = email.copyWith(to: ['ann@example.test'], cc: []);
        await startSend(email: toAnn, second: 1);
        await startSend(
          email: toAnn.copyWith(to: ['bob@example.test']),
          status: executed,
          confirmedRepeat: true,
          confirmedSecond: 2,
          second: 3,
        );
        expect(await asksAbout(toAnn), isTrue);
      });

      test('a confirmed repeat closes every earlier attempt', () async {
        // Stored first, so the times decide and not the stored order.
        await startSend(
          status: executed,
          confirmedRepeat: true,
          confirmedSecond: 3,
          second: 4,
        );
        await startSend(second: 1);
        await startSend(second: 2);
        expect(await asksAbout(email), isFalse);
      });

      for (final (moment, second) in [
        ('at the confirmation', 2),
        ('between the confirmation and the send', 3),
        ('at the same time', 4),
        ('later', 5),
      ]) {
        test('a confirmed repeat leaves one started $moment open', () async {
          await startSend(
            status: executed,
            confirmedRepeat: true,
            confirmedSecond: 2,
            second: 4,
          );
          await startSend(second: second);
          expect(await asksAbout(email), isTrue);
        });
      }

      test('a confirmed repeat is compared with the attempt itself', () async {
        await startSend(second: 1);
        await startSend(
          email: email.copyWith(body: 'The report is ready.'),
          status: executed,
          confirmedRepeat: true,
          confirmedSecond: 2,
          second: 3,
        );
        // Shares only the recipients with the repeat that closed the attempt.
        expect(await asksAbout(email.copyWith(subject: 'June')), isFalse);
      });

      test('closes an attempt without keys only by its binding hash', () async {
        await startSend(withKeys: false, second: 1);
        await startSend(
          status: executed,
          confirmedRepeat: true,
          bindingHash: 'c' * 64,
          confirmedSecond: 2,
          second: 3,
        );
        expect(await asksAbout(email, bindingHash: 'a' * 64), isTrue);
        await startSend(
          status: executed,
          confirmedRepeat: true,
          confirmedSecond: 4,
          second: 5,
        );
        expect(await asksAbout(email, bindingHash: 'a' * 64), isFalse);
      });

      test('a proven refusal neither asks nor settles an older one', () async {
        await startSend(provenUnsent: true, second: 1);
        expect(await asksAbout(email), isFalse);
        await startSend(second: 2);
        await startSend(provenUnsent: true, second: 3);
        expect(await asksAbout(email), isTrue);
      });

      for (final (record, change) in [
        ('broken run metadata', cutOff),
        ('an unknown status', withDraftFields({'status': 'delivered'})),
      ]) {
        test('asks about the same email after $record', () async {
          await rewriteStored(await startSend(), change);
          expect(await asksAbout(email), isTrue);
        });

        test('matches $record by its binding hash', () async {
          await rewriteStored(await startSend(withKeys: false), change);
          expect(await asksAbout(email), isFalse);
          expect(await asksAbout(email, bindingHash: 'a' * 64), isTrue);
        });

        test('does not ask about another email after $record', () async {
          await rewriteStored(await startSend(), change);
          final other = email.copyWith(
            subject: 'June report',
            body: 'It is ready.',
          );
          expect(await asksAbout(other), isFalse);
        });
      }

      for (final (record, provenUnsent, fields) in [
        ('that never started', false, {'executionStartedAt': null}),
        ('that was sent', false, {'status': 'executed'}),
        ('that was proven unsent', true, {'status': 'delivered'}),
        (
          'of another action type',
          false,
          // The summary keeps the run in the search for email sends.
          {'actionType': 'calendar_create', 'targetSummary': 'email_send'},
        ),
      ]) {
        test('does not ask after an unreadable draft $record', () async {
          await rewriteStored(
            await startSend(provenUnsent: provenUnsent),
            withDraftFields({'riskLevel': 'unknown', ...fields}),
          );
          expect(await asksAbout(email), isFalse);
        });
      }

      test('still asks after the first chat was deleted', () async {
        final runId = await startSend();
        await (db.update(db.agentRuns)..where((t) => t.id.equals(runId))).write(
          const AgentRunsCompanion(isDeleted: Value(true)),
        );
        expect(await asksAbout(email), isTrue);
      });
    });

    /// Stores an email send that a person has confirmed.
    Future<({int runId, AgentExternalActionDraft draft})> confirmedSend(
      AgentRunRepository runs,
      DateTime expiresAt,
    ) async {
      final run = await runs.createRun(query: 'Q', title: 'T');
      final draft = await runs.createExternalActionDraft(
        runId: run.id,
        provider: 'gmail',
        actionType: AgentExternalActionType.emailSend,
        targetSummary: 'Account 1',
        riskLevel: AgentExternalActionRiskLevel.high,
        sanitizedPayloadSummary: 'Reviewed action',
        expiresAt: expiresAt,
        operationBindingHash: 'a' * 64,
      );
      final confirmed = await runs.confirmExternalActionDraft(
        runId: run.id,
        draftId: draft.id,
        confirmationToken: draft.confirmationToken,
      );
      expect(confirmed.applied, isTrue);
      return (runId: run.id, draft: draft);
    }

    /// Stores a send of the same email that started and has no known result.
    Future<void> startUnsettledSend(AgentRunRepository runs) async {
      final send = await confirmedSend(
        runs,
        DateTime.now().add(const Duration(minutes: 5)),
      );
      final started = await runs.markExternalActionDraftExecuting(
        runId: send.runId,
        draftId: send.draft.id,
        confirmationToken: send.draft.confirmationToken,
        actionType: AgentExternalActionType.emailSend,
        provider: 'gmail',
      );
      expect(started.applied, isTrue);
    }

    Future<AgentExternalActionDraftMutationResult?> claimUnlessRepeated(
      AgentRunRepository runs,
      ({int runId, AgentExternalActionDraft draft}) send,
    ) => runs.markEmailSendExecutingUnlessRepeated(
      runId: send.runId,
      draftId: send.draft.id,
      confirmationToken: send.draft.confirmationToken,
      provider: 'gmail',
      operationBindingHash: 'a' * 64,
      matchKeys: const {},
    );

    for (final (name, earlierSend) in [
      ('a confirmation that expires during the lookup is refused', false),
      ('a confirmation that expires while a repeat is found is refused', true),
    ]) {
      test(name, () async {
        final slowLookup = _SlowEmailSendLookup();
        final slowDb = AppDatabase.forTesting(
          NativeDatabase.memory().interceptWith(slowLookup),
        );
        addTearDown(slowDb.close);
        // Opens the database before the two seconds start.
        await slowDb.customSelect('SELECT 1').get();
        final runs = AgentRunRepository(slowDb);
        if (earlierSend) await startUnsettledSend(runs);
        final expiresAt = DateTime.now().toUtc().add(
          const Duration(seconds: 2),
        );
        slowLookup.until = expiresAt;
        final send = await confirmedSend(runs, expiresAt);

        final claim = await claimUnlessRepeated(runs, send);

        expect(slowLookup.lookups, 1);
        expect(claim!.applied, isFalse);
        expect(claim.status, AgentExternalActionDraftMutationStatus.expired);
        expect(claim.draft!.executionStartedAt, isNull);
      });
    }

    test('a valid confirmation does not claim an unasked repeat', () async {
      await startUnsettledSend(repository);
      final send = await confirmedSend(
        repository,
        DateTime.now().add(const Duration(minutes: 5)),
      );
      expect(await claimUnlessRepeated(repository, send), isNull);
    });

    test('a stale outcome unknown receipt writes nothing to the run', () async {
      const emailSend = AgentExternalActionType.emailSend;
      final now = DateTime.utc(2026, 6, 8, 12);
      final run = await repository.createRun(
        query: 'Agent request (12 bytes)',
        title: 'Agent run',
      );
      Future<AgentExternalActionDraft> createDraft(Duration lifetime) {
        return repository.createExternalActionDraft(
          runId: run.id,
          provider: 'gmail',
          actionType: emailSend,
          targetSummary: 'Gmail account 1',
          riskLevel: AgentExternalActionRiskLevel.critical,
          sanitizedPayloadSummary: 'Send reviewed email',
          expiresAt: now.add(lifetime),
          now: now,
        );
      }

      final claimed = await createDraft(const Duration(minutes: 5));
      await createDraft(const Duration(minutes: 2));
      await repository.confirmExternalActionDraft(
        runId: run.id,
        draftId: claimed.id,
        confirmationToken: claimed.confirmationToken,
        now: now,
      );
      final claim = await repository.markExternalActionDraftExecuting(
        runId: run.id,
        draftId: claimed.id,
        confirmationToken: claimed.confirmationToken,
        actionType: emailSend,
        provider: 'gmail',
        now: now.add(const Duration(seconds: 1)),
      );
      final claimedAt = claim.draft!.executionStartedAt!;
      Future<AgentExternalActionDraftMutationResult> settle(
        String draftId,
        DateTime executionStartedAt,
      ) {
        return repository.markExternalActionDraftOutcomeUnknown(
          runId: run.id,
          draftId: draftId,
          confirmationToken: claimed.confirmationToken,
          actionType: emailSend,
          provider: 'gmail',
          executionStartedAt: executionStartedAt,
          now: now.add(const Duration(minutes: 3)),
        );
      }

      // The other draft is overdue by now, and any write to the run throws.
      final before = await repository.getRun(run.id);
      await db.customStatement('''
        CREATE TRIGGER refuse_run_writes BEFORE UPDATE ON agent_runs
        BEGIN SELECT RAISE(ABORT, 'refused by test'); END
      ''');
      final stale = await settle(
        claimed.id,
        claimedAt.subtract(const Duration(microseconds: 1)),
      );
      final missing = await settle('missing', claimedAt);

      expect(stale.applied, isFalse);
      expect(
        stale.status,
        AgentExternalActionDraftMutationStatus.invalidStatus,
      );
      expect(missing.status, AgentExternalActionDraftMutationStatus.notFound);
      final after = await repository.getRun(run.id);
      expect(after.metadata, before.metadata);
      expect(after.updatedAt, before.updatedAt);

      await db.customStatement('DROP TRIGGER refuse_run_writes');
      final exact = await settle(claimed.id, claimedAt);
      expect(exact.applied, isTrue);
      expect(
        exact.draft!.status,
        AgentExternalActionDraftStatus.outcomeUnknown,
      );
    });

    test('rejects and expires external action drafts safely', () async {
      final now = DateTime.utc(2026, 6, 8, 12);
      final run = await repository.createRun(
        query: 'Agent request (12 bytes)',
        title: 'Agent run',
      );
      final rejectedDraft = await repository.createExternalActionDraft(
        runId: run.id,
        provider: 'browser',
        actionType: AgentExternalActionType.browserSubmit,
        targetSummary: 'Visible checkout form',
        riskLevel: AgentExternalActionRiskLevel.critical,
        sanitizedPayloadSummary: 'Submit form with reviewed fields',
        expiresAt: now.add(const Duration(minutes: 5)),
        now: now,
      );
      final expiringDraft = await repository.createExternalActionDraft(
        runId: run.id,
        provider: 'calendar',
        actionType: AgentExternalActionType.calendarDelete,
        targetSummary: '1 calendar event',
        riskLevel: AgentExternalActionRiskLevel.high,
        sanitizedPayloadSummary: 'Delete selected event',
        expiresAt: now.add(const Duration(minutes: 5)),
        now: now,
      );

      final rejected = await repository.rejectExternalActionDraft(
        runId: run.id,
        draftId: rejectedDraft.id,
        now: now,
      );
      final expired = await repository.expireExternalActionDraft(
        runId: run.id,
        draftId: expiringDraft.id,
        now: now,
      );
      final lateConfirm = await repository.confirmExternalActionDraft(
        runId: run.id,
        draftId: rejectedDraft.id,
        confirmationToken: rejectedDraft.confirmationToken,
        now: now,
      );

      expect(rejected.applied, isTrue);
      expect(rejected.draft!.status, AgentExternalActionDraftStatus.rejected);
      expect(expired.applied, isTrue);
      expect(expired.draft!.status, AgentExternalActionDraftStatus.expired);
      expect(lateConfirm.applied, isFalse);
      expect(
        lateConfirm.status,
        AgentExternalActionDraftMutationStatus.invalidStatus,
      );
    });

    test(
      'terminal run updates are idempotent and keep safe metadata',
      () async {
        final run = await repository.createRun(
          query: 'Agent request (12 bytes)',
          title: 'Agent run',
        );

        final first = await repository.markRunTerminalIfActive(
          id: run.id,
          status: AgentRunStatus.completed,
          resultMarkdown: 'Final result',
          metadataPatch: const {'statusReason': 'completed'},
        );
        final second = await repository.markRunTerminalIfActive(
          id: run.id,
          status: AgentRunStatus.failed,
          errorMessage: 'Should not overwrite',
          metadataPatch: const {'statusReason': 'failed'},
        );

        final terminal = await repository.getRun(run.id);
        final metadata = repository.decodeMetadata(terminal.metadata);

        expect(first, isTrue);
        expect(second, isFalse);
        expect(terminal.status, AgentRunStatus.completed);
        expect(terminal.resultMarkdown, 'Final result');
        expect(terminal.errorMessage, isNull);
        expect(terminal.completedAt, isNotNull);
        expect(metadata['statusReason'], 'completed');
      },
    );

    test('sanitizes web sources and copies only bounded metadata', () async {
      final sourceRun = await repository.createRun(
        query: 'Agent request (12 bytes)',
        title: 'Source run',
      );
      final targetRun = await repository.createRun(
        query: 'Agent request (24 bytes)',
        title: 'Target run',
      );

      final source = await repository.addSanitizedWebSource(
        runId: sourceRun.id,
        url: 'https://example.com/report?token=secret-token#private',
        title: ' Report title \n with control chars ',
        snippet: 'Summary excerpt',
        metadata: const {'contentCharCount': 42, 'secret': 'do-not-store'},
      );

      expect(source, isNotNull);
      expect(source!.url, 'https://example.com/report');
      expect(source.title, 'Report title with control chars');
      expect(source.metadata, isNot(contains('do-not-store')));
      expect(source.metadata, contains('contentCharCount'));

      final copied = await repository.copySourcesToRun(
        sourceRunId: sourceRun.id,
        targetRunId: targetRun.id,
        sourceRunSyncId: sourceRun.syncId!,
      );
      final targetSources = await repository.getSources(targetRun.id);
      final copiedMetadata =
          jsonDecode(targetSources.single.metadata!) as Map<String, dynamic>;

      expect(copied, 1);
      expect(targetSources.single.url, 'https://example.com/report');
      expect(copiedMetadata, {'copiedFromRunSyncId': sourceRun.syncId});
      expect(
        jsonEncode(targetSources.single.toJson()),
        isNot(contains('secret-token')),
      );
    });

    test('rejects unsafe source URLs', () async {
      final run = await repository.createRun(
        query: 'Agent request (12 bytes)',
        title: 'Agent run',
      );

      for (final url in [
        'file:///C:/Users/example/secret.txt',
        'http://127.0.0.1/admin',
        'https://user:pass@example.com/report',
        'javascript:alert(1)',
      ]) {
        expect(
          await repository.addSanitizedWebSource(runId: run.id, url: url),
          isNull,
        );
        expect(
          await repository.addSanitizedBrowserSource(runId: run.id, url: url),
          isNull,
        );
      }
      expect(await repository.getSources(run.id), isEmpty);
    });

    test('dedupes repeated search, fetch, and browser source URLs', () async {
      final run = await repository.createRun(
        query: 'Agent request (12 bytes)',
        title: 'Agent run',
      );

      await repository.addSanitizedWebSource(
        runId: run.id,
        url: 'https://example.com/report?first=secret',
        title: 'First title',
        metadata: const {'source': 'agent_web_search'},
      );
      expect(
        await repository.addSanitizedWebSource(
          runId: run.id,
          url: 'https://example.com/report?second=secret#fragment',
          title: 'Second title',
          metadata: const {'source': 'agent_web_search'},
        ),
        isNull,
      );
      await repository.addSanitizedWebSource(
        runId: run.id,
        url: 'https://example.com/article?fetch=one',
        metadata: const {'source': 'agent_fetch_url'},
      );
      expect(
        await repository.addSanitizedWebSource(
          runId: run.id,
          url: 'https://example.com/article?fetch=two',
          metadata: const {'source': 'agent_fetch_url'},
        ),
        isNull,
      );
      await repository.addSanitizedBrowserSource(
        runId: run.id,
        url: 'https://example.com/pricing?session=secret',
        metadata: const {'statusCode': 200, 'secret': 'do-not-store'},
      );
      expect(
        await repository.addSanitizedBrowserSource(
          runId: run.id,
          url: 'https://example.com/pricing#details',
        ),
        isNull,
      );

      final sources = await repository.getSources(run.id);
      expect(sources.map((source) => source.url).toSet(), {
        'https://example.com/report',
        'https://example.com/article',
        'https://example.com/pricing',
      });
      final browserSource = sources.singleWhere(
        (source) => source.url == 'https://example.com/pricing',
      );
      expect(browserSource.title, isNull);
      expect(browserSource.snippet, isNull);
      expect(jsonDecode(browserSource.metadata!), {
        'source': 'agent_browser',
        'statusCode': 200,
      });
    });

    test('keeps different paths and can opt out of within-run dedup', () async {
      final run = await repository.createRun(
        query: 'Agent request (12 bytes)',
        title: 'Agent run',
      );

      await repository.addSanitizedWebSource(
        runId: run.id,
        url: 'https://example.com/one',
      );
      await repository.addSanitizedWebSource(
        runId: run.id,
        url: 'https://example.com/two',
      );
      await repository.addSanitizedWebSource(
        runId: run.id,
        url: 'https://example.com/one?again=true',
        dedupeWithinRun: false,
      );

      expect(await repository.getSources(run.id), hasLength(3));
    });

    test(
      'copySourcesToRun skips existing sanitized source identities',
      () async {
        final sourceRun = await repository.createRun(
          query: 'Agent request (12 bytes)',
          title: 'Source run',
        );
        final targetRun = await repository.createRun(
          query: 'Agent request (12 bytes)',
          title: 'Target run',
        );
        await repository.addSanitizedWebSource(
          runId: sourceRun.id,
          url: 'https://example.com/shared?child=true',
        );
        await repository.addSanitizedWebSource(
          runId: targetRun.id,
          url: 'https://example.com/shared?parent=true',
        );

        final copied = await repository.copySourcesToRun(
          sourceRunId: sourceRun.id,
          targetRunId: targetRun.id,
          sourceRunSyncId: sourceRun.syncId!,
        );

        expect(copied, 0);
        expect(await repository.getSources(targetRun.id), hasLength(1));
      },
    );

    test(
      'reconciles interrupted active runs without touching terminal rows',
      () async {
        const continuationState = {
          'version': 1,
          'messages': [
            {'role': 'assistant', 'byteCount': 42},
          ],
        };
        final queued = await repository.createRun(
          query: 'Agent request (12 bytes)',
          title: 'Queued run',
          metadata: const {'agentContinuationState': continuationState},
        );
        final running = await repository.createRun(
          query: 'Agent request (24 bytes)',
          title: 'Running run',
        );
        await repository.updateRun(
          id: running.id,
          status: AgentRunStatus.running,
        );
        final completed = await repository.createRun(
          query: 'Agent request (36 bytes)',
          title: 'Completed run',
        );
        await repository.markRunTerminalIfActive(
          id: completed.id,
          status: AgentRunStatus.completed,
        );
        final cancelled = await repository.createRun(
          query: 'Agent request (48 bytes)',
          title: 'Cancelled run',
        );
        await repository.markRunTerminalIfActive(
          id: cancelled.id,
          status: AgentRunStatus.cancelled,
        );

        final updated = await repository.reconcileInterruptedActiveRuns(
          safeMessage: AgentRunLifecycle.interruptedSafeMessage,
        );

        final reconciledQueued = await repository.getRun(queued.id);
        final reconciledRunning = await repository.getRun(running.id);
        final untouchedCompleted = await repository.getRun(completed.id);
        final untouchedCancelled = await repository.getRun(cancelled.id);

        expect(updated, 2);
        expect(reconciledQueued.status, AgentRunStatus.failed);
        expect(reconciledRunning.status, AgentRunStatus.failed);
        expect(untouchedCompleted.status, AgentRunStatus.completed);
        expect(untouchedCancelled.status, AgentRunStatus.cancelled);
        expect(
          reconciledRunning.errorMessage,
          'Interrupted when the app stopped',
        );
        expect(
          repository.decodeMetadata(reconciledRunning.metadata)['recoverable'],
          isTrue,
        );
        final queuedMetadata = repository.decodeMetadata(
          reconciledQueued.metadata,
        );
        expect(queuedMetadata['statusReason'], 'interrupted');
        expect(queuedMetadata['recoverable'], isTrue);
        expect(queuedMetadata['agentContinuationState'], continuationState);
      },
    );

    test(
      'watchActiveRuns filters and orders cross-conversation runs',
      () async {
        final older = await repository.createRun(
          query: 'Agent request (12 bytes)',
          title: 'Older active',
        );
        final newer = await repository.createRun(
          query: 'Agent request (24 bytes)',
          title: 'Newer active',
        );
        await repository.updateRun(
          id: newer.id,
          status: AgentRunStatus.running,
        );
        final completed = await repository.createRun(
          query: 'Agent request (36 bytes)',
          title: 'Completed',
        );
        await repository.markRunTerminalIfActive(
          id: completed.id,
          status: AgentRunStatus.completed,
        );
        await repository.createRun(
          query: 'Chat request',
          title: 'Chat run',
          runType: 'chat',
        );
        final deleted = await repository.createRun(
          query: 'Deleted request',
          title: 'Deleted run',
        );
        await (db.update(db.agentRuns)..where((t) => t.id.equals(deleted.id)))
            .write(const AgentRunsCompanion(isDeleted: Value(true)));
        await (db.update(
          db.agentRuns,
        )..where((t) => t.id.equals(older.id))).write(
          AgentRunsCompanion(createdAt: Value(DateTime.utc(2026, 1, 1))),
        );
        await (db.update(
          db.agentRuns,
        )..where((t) => t.id.equals(newer.id))).write(
          AgentRunsCompanion(createdAt: Value(DateTime.utc(2026, 1, 2))),
        );

        final runs = await repository.watchActiveRuns().first;

        expect(runs.map((run) => run.id), [newer.id, older.id]);
      },
    );

    test(
      'regression Recent limit follows visibility and observes new steps',
      () async {
        final task = await repository.createRun(
          query: 'task',
          title: 'task',
          runType: 'agent_v2',
          metadata: {'v2ToolCallCount': 1},
        );
        await repository.markRunTerminalIfActive(
          id: task.id,
          status: AgentRunStatus.completed,
        );
        final hidden = <AgentRun>[];
        for (var i = 0; i < 51; i++) {
          final run = await repository.createRun(
            query: 'answer',
            title: 'answer',
            runType: 'agent_v2',
            metadata: {'v2ToolCallCount': 0},
          );
          await repository.markRunTerminalIfActive(
            id: run.id,
            status: AgentRunStatus.completed,
          );
          hidden.add(run);
        }
        for (final run in [task, ...hidden]) {
          await (db.update(
            db.agentRuns,
          )..where((t) => t.id.equals(run.id))).write(
            AgentRunsCompanion(
              updatedAt: Value(
                DateTime.utc(2026, 1, 1).add(Duration(seconds: run.id)),
              ),
            ),
          );
        }
        expect(
          (await repository.watchRecentRuns().first).map((run) => run.id),
          [task.id],
        );
        final unfinished = await repository.createRun(
          query: 'unfinished',
          title: 'unfinished',
          runType: 'agent_v2',
        );
        final review = await repository.createRun(
          query: 'review',
          title: 'review',
          runType: 'agent_v2_review',
        );
        await repository.createStep(
          runId: review.id,
          stepIndex: 0,
          title: 'review',
        );
        // Drift stores timestamps at second precision; make the newer hidden
        // answers deterministic rather than relying on insertion-time ties.
        for (final run in [task, ...hidden, unfinished, review]) {
          await (db.update(
            db.agentRuns,
          )..where((t) => t.id.equals(run.id))).write(
            AgentRunsCompanion(
              updatedAt: Value(
                DateTime.utc(2026, 1, 1).add(Duration(seconds: run.id)),
              ),
            ),
          );
        }
        final before = await repository.watchRecentRuns(limit: 1).first;
        expect(before.map((run) => run.id), [task.id]);
        final next = repository
            .watchRecentRuns(limit: 1)
            .firstWhere((runs) => runs.any((run) => run.id == unfinished.id));
        await repository.createStep(
          runId: unfinished.id,
          stepIndex: 0,
          title: 'tool',
        );
        expect((await next).map((run) => run.id), [unfinished.id]);
      },
    );

    test('watchRecentRuns filters, orders, and limits runs', () async {
      final oldest = await repository.createRun(
        query: 'Agent request (12 bytes)',
        title: 'Oldest',
      );
      final middle = await repository.createRun(
        query: 'Agent request (24 bytes)',
        title: 'Middle',
      );
      final newest = await repository.createRun(
        query: 'Agent request (36 bytes)',
        title: 'Newest',
      );
      await repository.markRunTerminalIfActive(
        id: middle.id,
        status: AgentRunStatus.completed,
      );
      final chat = await repository.createRun(
        query: 'Chat request',
        title: 'Chat run',
        runType: 'chat',
      );
      final deleted = await repository.createRun(
        query: 'Deleted request',
        title: 'Deleted run',
      );
      final review = await repository.createRun(
        query: 'Review',
        title: 'Review',
        runType: 'agent_v2_review',
      );
      final curator = await repository.createRun(
        query: 'Curator',
        title: 'Curator',
        runType: 'agent_v2_curator',
      );
      final timestamps = {
        oldest.id: DateTime.utc(2026, 1, 1),
        middle.id: DateTime.utc(2026, 1, 2),
        newest.id: DateTime.utc(2026, 1, 3),
        chat.id: DateTime.utc(2026, 1, 5),
        deleted.id: DateTime.utc(2026, 1, 4),
        review.id: DateTime.utc(2026, 1, 6),
        curator.id: DateTime.utc(2026, 1, 7),
      };
      for (final entry in timestamps.entries) {
        await (db.update(
          db.agentRuns,
        )..where((t) => t.id.equals(entry.key))).write(
          AgentRunsCompanion(
            updatedAt: Value(entry.value),
            isDeleted: entry.key == deleted.id
                ? const Value(true)
                : const Value.absent(),
          ),
        );
      }

      final runs = await repository.watchRecentRuns(limit: 2).first;

      expect(runs.map((run) => run.id), [newest.id, middle.id]);
      expect(
        runs.singleWhere((run) => run.id == middle.id).status,
        AgentRunStatus.completed,
      );
    });
  });
}
