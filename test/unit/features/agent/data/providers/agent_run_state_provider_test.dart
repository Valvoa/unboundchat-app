// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_recovery.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/agent/domain/agent_connector_auth_recovery.dart';
import 'package:unboundchat/features/agent/domain/agent_external_action_draft.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/services/agent/agent_orchestrator_models.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';

import '../../../../../helpers/test_database.dart';

void main() {
  late AppDatabase db;
  late AgentRunRepository repository;
  late ProviderContainer container;

  const capability = AgentCapabilityDefinition(
    name: 'agent_workspace_write_file',
    description: 'Write a workspace artifact.',
    parameters: {'type': 'object'},
    requiredPermissionCategory: AgentPermissionCategory.workspaceArtifactWrite,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.cheap,
  );

  setUp(() {
    db = createTestDatabase();
    repository = AgentRunRepository(db);
    container = ProviderContainer(
      overrides: [databaseProvider.overrideWithValue(db)],
    );
  });

  tearDown(() async {
    container.dispose();
    await db.close();
  });

  test('permission action cannot revive an expired parent', () async {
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
    final actions = AgentRunPermissionActions(
      AgentPermissionService(repository),
    );
    await actions.allowOnceForRun(
      runId: run.id,
      category: AgentPermissionCategory.browserSubmit,
    );
    await actions.allowOnceForRun(
      runId: run.id,
      category: AgentPermissionCategory.browserSubmit,
    );
    final stored = await repository.getRun(run.id);
    expect(stored.status, AgentRunStatus.cancelled);
    expect(stored.localRevision, 1);
    expect(
      repository.decodeMetadata(stored.metadata)['statusReason'],
      'permission_wait_expired',
    );
  });

  test('derives confirmation-needed state from run metadata', () async {
    final run = await repository.createRun(query: 'query', title: 'title');
    // Ask every time prompts for writes while workspace reads still run.
    await repository.updateRun(
      id: run.id,
      metadata: {
        agentPermissionsMetadataKey: AgentChatSettings(
          permissionModes: {
            AgentPermissionCategory.workspaceArtifactWrite:
                AgentPermissionMode.askFirst,
          },
        ).toPermissionState().toJson(),
      },
    );
    final pinnedRun = await repository.getRun(run.id);
    final updated = await AgentPermissionService(
      repository,
    ).requestConfirmation(run: pinnedRun, capability: capability);
    final permissions = AgentPermissionState.fromRunMetadata(
      repository.decodeMetadata(updated.metadata),
    );

    final state = AgentRunTimelineState.fromRun(
      syncId: run.syncId!,
      run: updated,
      steps: const [],
      permissionState: permissions,
      metadata: repository.decodeMetadata(updated.metadata),
    );

    expect(state.status, AgentRunFeatureStatus.waitingForPermission);
    expect(state.needsConfirmation, isTrue);
    expect(state.canCancel, isTrue);
    expect(state.permissionState.pendingRequests, hasLength(1));
    expect(
      state.permissionState.pendingRequests.single.category,
      AgentPermissionCategory.workspaceArtifactWrite,
    );
  });

  test('derives cancelling state from lifecycle metadata', () async {
    final run = await repository.createRun(query: 'query', title: 'title');
    await repository.updateRun(
      id: run.id,
      metadata: {AgentRunLifecycle.statusReason: AgentRunLifecycle.cancelling},
    );
    final updated = await repository.getRun(run.id);

    final state = AgentRunTimelineState.fromRun(
      syncId: run.syncId!,
      run: updated,
      steps: const [],
      permissionState: AgentPermissionState.empty,
      metadata: repository.decodeMetadata(updated.metadata),
    );

    expect(state.status, AgentRunFeatureStatus.cancelling);
    expect(state.canCancel, isTrue);
  });

  test('derives browser recovery state from safe metadata', () async {
    final run = await repository.createRun(query: 'query', title: 'title');
    final recovery = AgentBrowserRecovery.pending(
      reason: AgentBrowserBlockedReason.captchaRequired,
      action: AgentBrowserRecoveryAction.openBrowser,
      sessionId: 'browser-session-1',
      host: 'example.com',
      path: '/account',
      createdAt: DateTime.utc(2026, 7, 1, 10),
    );
    await repository.updateRun(
      id: run.id,
      metadata: {
        AgentRunLifecycle.statusReason:
            AgentRunLifecycle.browserRecoveryPending,
        agentBrowserRecoveryMetadataKey: recovery.toJson(),
      },
    );
    final updated = await repository.getRun(run.id);

    final state = AgentRunTimelineState.fromRun(
      syncId: run.syncId!,
      run: updated,
      steps: const [],
      permissionState: AgentPermissionState.empty,
      metadata: repository.decodeMetadata(updated.metadata),
    );

    expect(state.status, AgentRunFeatureStatus.browserRecoveryNeeded);
    expect(state.needsConfirmation, isTrue);
    expect(state.browserRecoveryNeeded, isTrue);
    expect(state.canCancel, isTrue);
    expect(
      state.browserRecovery?.reason,
      AgentBrowserBlockedReason.captchaRequired,
    );
    expect(jsonEncode(updated.metadata), isNot(contains('token=')));
  });

  test('parses connector auth recovery from metadata without gating '
      'status', () async {
    final run = await repository.createRun(query: 'query', title: 'title');
    final recovery = AgentConnectorAuthRecovery(
      reason: AgentConnectorAuthBlockedReason.notConnected,
      family: AgentConnectorFamily.gmail,
      scopeClass: AgentConnectorScopeClass.read,
      capabilityName: 'agent_connector_search_gmail',
      createdAt: DateTime.utc(2026, 7, 3, 9),
    );
    await repository.updateRun(
      id: run.id,
      status: AgentRunStatus.completed,
      metadata: {agentConnectorAuthRecoveryMetadataKey: recovery.toJson()},
    );
    final updated = await repository.getRun(run.id);

    final state = AgentRunTimelineState.fromRun(
      syncId: run.syncId!,
      run: updated,
      steps: const [],
      permissionState: AgentPermissionState.empty,
      metadata: repository.decodeMetadata(updated.metadata),
    );

    // A connector-auth failure never blocks the run status; the parsed
    // recovery only drives the Connect Google card.
    expect(state.status, AgentRunFeatureStatus.completed);
    expect(state.needsConfirmation, isFalse);
    expect(state.connectorAuthRecovery, isNotNull);
    expect(state.connectorAuthRecovery!.family, AgentConnectorFamily.gmail);
    expect(
      state.connectorAuthRecovery!.scopeClass,
      AgentConnectorScopeClass.read,
    );
  });

  test(
    'terminal runs ignore stale pending browser recovery metadata',
    () async {
      final run = await repository.createRun(query: 'query', title: 'title');
      final recovery = AgentBrowserRecovery.pending(
        reason: AgentBrowserBlockedReason.captchaRequired,
        action: AgentBrowserRecoveryAction.openBrowser,
        createdAt: DateTime.utc(2026, 7, 1, 10),
      );
      await repository.updateRun(
        id: run.id,
        status: AgentRunStatus.completed,
        metadata: {
          AgentRunLifecycle.statusReason:
              AgentRunLifecycle.browserRecoveryPending,
          agentBrowserRecoveryMetadataKey: recovery.toJson(),
        },
      );
      final updated = await repository.getRun(run.id);

      final state = AgentRunTimelineState.fromRun(
        syncId: run.syncId!,
        run: updated,
        steps: const [],
        permissionState: AgentPermissionState.empty,
        metadata: repository.decodeMetadata(updated.metadata),
      );

      expect(state.status, AgentRunFeatureStatus.completed);
      expect(state.browserRecoveryNeeded, isFalse);
    },
  );

  test(
    'derives confirmation-needed state from active external action drafts',
    () async {
      final now = DateTime.now().toUtc();
      final run = await repository.createRun(query: 'query', title: 'title');
      await repository.updateRun(id: run.id, status: AgentRunStatus.running);
      final draft = await repository.createExternalActionDraft(
        runId: run.id,
        provider: 'mail-provider',
        actionType: AgentExternalActionType.emailSend,
        targetSummary: '1 reviewed recipient',
        riskLevel: AgentExternalActionRiskLevel.high,
        sanitizedPayloadSummary: 'Send reviewed email summary',
        expiresAt: now.add(const Duration(minutes: 5)),
        now: now,
      );
      final updated = await repository.getRun(run.id);
      final metadata = repository.decodeMetadata(updated.metadata);

      final state = AgentRunTimelineState.fromRun(
        syncId: run.syncId!,
        run: updated,
        steps: const [],
        permissionState: AgentPermissionState.empty,
        metadata: metadata,
        now: now,
      );

      expect(state.status, AgentRunFeatureStatus.confirmationNeeded);
      expect(state.needsConfirmation, isTrue);
      expect(state.canCancel, isTrue);
      expect(state.pendingExternalActionDrafts.single.id, draft.id);
      expect(state.visibleExternalActionDrafts.single.id, draft.id);

      await container
          .read(agentRunExternalActionActionsProvider)
          .confirmDraft(runId: run.id, draft: draft);
      final drafts = await repository.listExternalActionDrafts(
        runId: run.id,
        now: now,
      );
      expect(drafts.single.status, AgentExternalActionDraftStatus.confirmed);
    },
  );

  test('derives retrying state from active run progress', () async {
    final run = await repository.createRun(query: 'query', title: 'title');
    await repository.updateRun(
      id: run.id,
      status: AgentRunStatus.running,
      progressLabel: AgentOrchestratorProgress.retrying,
    );
    final updated = await repository.getRun(run.id);

    final state = AgentRunTimelineState.fromRun(
      syncId: run.syncId!,
      run: updated,
      steps: const [],
      permissionState: AgentPermissionState.empty,
      metadata: repository.decodeMetadata(updated.metadata),
    );

    expect(state.status, AgentRunFeatureStatus.retrying);
    expect(state.canCancel, isTrue);
  });

  test(
    'derives interrupted recoverable state from lifecycle metadata',
    () async {
      final run = await repository.createRun(query: 'query', title: 'title');
      await repository.markRunTerminalIfActive(
        id: run.id,
        status: AgentRunStatus.failed,
        errorMessage: AgentRunLifecycle.interruptedSafeMessage,
        metadataPatch: const {
          AgentRunLifecycle.statusReason: AgentRunLifecycle.interrupted,
          AgentRunLifecycle.recoverable: true,
          AgentRunLifecycle.safeMessage:
              AgentRunLifecycle.interruptedSafeMessage,
        },
      );
      final updated = await repository.getRun(run.id);

      final state = AgentRunTimelineState.fromRun(
        syncId: run.syncId!,
        run: updated,
        steps: const [],
        permissionState: AgentPermissionState.empty,
        metadata: repository.decodeMetadata(updated.metadata),
      );

      expect(state.status, AgentRunFeatureStatus.interruptedRecoverable);
      expect(state.canContinue, isTrue);
    },
  );

  test(
    'timeline stream refreshes run metadata while steps keep changing',
    () async {
      final run = await repository.createRun(query: 'query', title: 'title');
      final values = <AsyncValue<AgentRunTimelineState>>[];
      final subscription = container.listen(
        agentRunTimelineProvider(run.syncId!),
        (_, next) => values.add(next),
        fireImmediately: true,
      );
      addTearDown(subscription.close);

      await _waitFor(() => _latestState(values)?.run?.id == run.id);
      await repository.updateRun(id: run.id, status: AgentRunStatus.running);
      await _waitFor(
        () => _latestState(values)?.status == AgentRunFeatureStatus.running,
      );

      final step = await repository.createStep(
        runId: run.id,
        stepIndex: 0,
        title: 'Planning',
        status: AgentRunStepStatus.running,
      );
      await _waitFor(() => _latestState(values)?.steps.length == 1);

      // Ask every time prompts for writes while workspace reads still run.
      await repository.updateRun(
        id: run.id,
        metadata: {
          agentPermissionsMetadataKey: AgentChatSettings(
            permissionModes: {
              AgentPermissionCategory.workspaceArtifactWrite:
                  AgentPermissionMode.askFirst,
            },
          ).toPermissionState().toJson(),
        },
      );
      final activeRun = await repository.getRun(run.id);
      await AgentPermissionService(
        repository,
      ).requestConfirmation(run: activeRun, capability: capability);

      await _waitFor(() {
        final state = _latestState(values);
        final pending = state?.permissionState.pendingRequests;
        return state?.status == AgentRunFeatureStatus.waitingForPermission &&
            state?.needsConfirmation == true &&
            state?.canCancel == true &&
            pending?.length == 1 &&
            pending?.first.category ==
                AgentPermissionCategory.workspaceArtifactWrite;
      });

      await repository.markRunTerminalIfActive(
        id: run.id,
        status: AgentRunStatus.completed,
        resultMarkdown: 'Done',
        metadataPatch: const {
          AgentRunLifecycle.statusReason: AgentRunLifecycle.cancelling,
        },
        clearProgressLabel: false,
      );

      await _waitFor(() {
        final state = _latestState(values);
        return state?.status == AgentRunFeatureStatus.completed &&
            state?.canCancel == false &&
            state?.needsConfirmation == false;
      });

      await repository.updateStep(
        id: step.id,
        status: AgentRunStepStatus.running,
        detail: 'Updated after completion',
      );

      await _waitFor(() {
        final state = _latestState(values);
        final steps = state?.steps;
        return state?.status == AgentRunFeatureStatus.completed &&
            steps?.length == 1 &&
            steps?.first.detail == 'Updated after completion';
      });
      final terminal = _latestState(values)!;
      expect(terminal.canCancel, isFalse);
      expect(terminal.needsConfirmation, isFalse);
      expect(terminal.permissionState.pendingRequests, hasLength(1));
    },
  );
}

AgentRunTimelineState? _latestState(
  List<AsyncValue<AgentRunTimelineState>> values,
) {
  for (final value in values.reversed) {
    final state = value.when(
      data: (item) => item,
      error: (_, _) => null,
      loading: () => null,
    );
    if (state != null) return state;
  }
  return null;
}

Future<void> _waitFor(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 2));
  while (DateTime.now().isBefore(deadline)) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  fail('Condition was not met before timeout');
}
