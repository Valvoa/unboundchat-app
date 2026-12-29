// SPDX-License-Identifier: MIT
part of '../agent_orchestrator_service.dart';

final class _AgentPausePayloadChanged implements Exception {
  const _AgentPausePayloadChanged();
}

final class _AgentPauseExpired implements Exception {
  const _AgentPauseExpired();
}

final class _AgentPauseAccountChanged implements Exception {
  const _AgentPauseAccountChanged();
}

final class _AgentPausePermissionRevoked implements Exception {
  const _AgentPausePermissionRevoked();
}

UnifiedModel _decodePausedModel(Object? raw) {
  if (raw is! Map<String, dynamic> ||
      raw['id'] is! String ||
      raw['name'] is! String ||
      raw['provider'] is! String) {
    throw const FormatException('Invalid saved agent model');
  }
  return UnifiedModel(
    id: raw['id'] as String,
    name: raw['name'] as String,
    provider: ApiProviderType.values.byName(raw['provider'] as String),
    contextLength: raw['contextLength'] as int?,
    supportsVision: raw['supportsVision'] == true,
    supportsFiles: raw['supportsFiles'] == true,
    supportsTools: raw['supportsTools'] == true,
    supportsZdr: raw['supportsZdr'] == true,
    promptPricing: (raw['promptPricing'] as num?)?.toDouble(),
    completionPricing: (raw['completionPricing'] as num?)?.toDouble(),
    webSearchPricing: (raw['webSearchPricing'] as num?)?.toDouble(),
  );
}

extension AgentPersistedPermissionPause on AgentOrchestratorService {
  Future<void> _settleSavedPause(
    AgentRun run,
    String reason, {
    AgentRunStatus status = AgentRunStatus.failed,
  }) async {
    if (!_canWrite()) return;
    await _runRepository.updateStepIfActive(
      id: (await _runRepository.pauses.get(run.id))?.stepId ?? -1,
      status: AgentRunStepStatus.skipped,
      markCompleted: true,
    );
    await _runRepository.markRunTerminalIfActive(
      id: run.id,
      status: status,
      metadataPatch: {
        AgentRunLifecycle.statusReason: reason,
        agentFailureCategoryMetadataKey:
            AgentFailureCategory.permissionDenied.jsonName,
      },
    );
  }

  Future<void> _recheckParkedPauses() async {
    DateTime? nextDeadline;
    for (final run in await _runRepository.getActiveRuns()) {
      if (_lifecycleRegistry.byRunId(run.id) != null ||
          _resumingPauses.contains(run.id)) {
        continue;
      }
      final pause = await _runRepository.pauses.get(run.id);
      if (pause == null) continue;
      if (!pause.belongsTo(_runRepository.localDataIdentity) ||
          !(_accountWriteAllowed?.call(_runRepository.localDataIdentity) ??
              true)) {
        await _settleSavedPause(run, 'permission_account_changed');
        continue;
      }
      if (!_permissionClock().toUtc().isBefore(pause.deadline.toUtc())) {
        await _settleSavedPause(
          run,
          AgentRunLifecycle.permissionWaitExpired,
          status: AgentRunStatus.cancelled,
        );
        continue;
      }
      if (pause.claimedAt != null) {
        await _settleSavedPause(run, 'permission_resume_unknown');
        continue;
      }
      final continuation = pause.continuation;
      if (!pause.isStructurallyValid || continuation == null) {
        await _settleSavedPause(run, 'permission_payload_changed');
        continue;
      }
      if (continuation['version'] != 2) {
        await _settleSavedPause(run, 'legacy_runtime_retired');
        continue;
      }
      final decoded = _runRepository.decodeMetadataWithValidity(run.metadata);
      if (decoded.isMalformed) {
        await _settleSavedPause(run, 'permission_payload_changed');
        continue;
      }
      final category = AgentPermissionCategory.values
          .where((value) => value.jsonName == pause.permissionCategory)
          .firstOrNull;
      if (category == null) {
        await _settleSavedPause(run, 'permission_payload_changed');
        continue;
      }
      final permissions = AgentPermissionState.fromRunMetadata(
        decoded.metadata,
      );
      final decision = pause.permissionScope == null
          ? permissions.decisionFor(category)
          : permissions.decisionForScope(category, pause.permissionScope!);
      final deniedOutput =
          decision == AgentPermissionDecision.deny && pause.isCodeOutputWrite;
      if (decision == AgentPermissionDecision.deny && !deniedOutput) {
        await _settleSavedPause(
          run,
          'permission_denied',
          status: AgentRunStatus.cancelled,
        );
      } else if (decision == AgentPermissionDecision.allow || deniedOutput) {
        _resumingPauses.add(run.id);
        unawaited(
          _resumeRuntimeV2Pause(run, pause, invocationDenied: deniedOutput)
              .catchError((Object error, StackTrace stackTrace) {
                _logger.event(
                  LogEvents.agentRunLifecycleCleanupDegraded,
                  error: error,
                  stackTrace: stackTrace,
                );
              })
              .whenComplete(() => _resumingPauses.remove(run.id)),
        );
      } else {
        final pending = permissions.pendingFor(
          category,
          scope: pause.permissionScope,
        );
        if (pending == null ||
            pending.capabilityName != pause.capability ||
            pending.expiresAt.toUtc() != pause.deadline.toUtc()) {
          await _settleSavedPause(run, 'permission_payload_changed');
        } else if (nextDeadline == null ||
            pause.deadline.isBefore(nextDeadline)) {
          nextDeadline = pause.deadline;
        }
      }
    }
    _parkedPauseTimer?.cancel();
    if (nextDeadline != null) {
      final until = nextDeadline.difference(_permissionClock());
      final delay = until < _permissionRecheckFloor
          ? _permissionRecheckFloor
          : until > const Duration(minutes: 1)
          ? const Duration(minutes: 1)
          : until;
      _parkedPauseTimer = _permissionTimer(
        delay,
        () => unawaited(recheckPermissionWaits()),
      );
    }
  }
}
