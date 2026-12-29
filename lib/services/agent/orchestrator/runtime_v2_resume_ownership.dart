// SPDX-License-Identifier: MIT
part of '../agent_orchestrator_service.dart';

/// Owns a persisted resume before its first provider or budget read.
final class _ParkedResumeOwner {
  _ParkedResumeOwner(this.service, this.run, this.pause)
    : identity = service._runRepository.localDataIdentity,
      barrier = service._ref?.read(localDataWorkAdmissionBarrierProvider) {
    generation = barrier?.captureGeneration(identity);
    token = AgentRunCancellationToken(
      runId: run.id,
      syncId: run.syncId ?? run.id.toString(),
      initialMaxToolIterations: 500,
      zdrEnabled:
          service._runRepository.decodeMetadata(run.metadata)['zdrEnabled'] ==
          true,
      localDataIdentity: identity,
      admissionBarrier: barrier,
      accountWriteAllowed: (_) => current,
      acquireBackgroundLease: () => service._acquirePermissionResumeLease(
        token.syncId,
        model?.name ?? '',
        run.conversationId,
      ),
    );
    service.runtimeV2Register(
      runId: run.id,
      syncId: token.syncId,
      token: token,
      completion: completion.future,
    );
    removeCloseHook = barrier?.addCloseHook(() {
      token.cancel();
      return completion.future;
    });
    service._ref?.onDispose(token.cancel);
  }

  final AgentOrchestratorService service;
  final AgentRun run;
  final AgentPauseRecord pause;
  final LocalDataIdentity identity;
  final LocalDataWorkAdmissionBarrier? barrier;
  late final int? generation;
  late final AgentRunCancellationToken token;
  final completion = Completer<void>();
  void Function()? removeCloseHook;
  UnifiedModel? model;
  bool claimed = false;
  DateTime? claimedAt;
  bool handedOff = false;

  bool get current {
    final ref = service._ref;
    return (ref == null ||
            (ref.mounted &&
                ref.read(localDataIdentityProvider) == identity &&
                ref.read(localDataPartitionAccessProvider) ==
                    LocalDataPartitionAccess.ready)) &&
        (generation == null || barrier!.graphGeneration == generation) &&
        (service._accountWriteAllowed?.call(identity) ?? true);
  }

  Future<T> read<T>(Future<T> future) async {
    token.throwIfCancelled();
    final value = await Future.any<T>([
      future,
      _throwOnAgentSignal<T>(
        token.cancelled,
        const AgentRunCancelledException(),
      ),
    ]);
    token.throwIfCancelled();
    return value;
  }

  Future<T> mutate<T>(Future<T> Function() action) async {
    token.throwIfCancelled();
    if (generation != null) barrier!.requireGeneration(identity, generation!);
    final lease = barrier?.acquire(identity);
    try {
      return await action();
    } finally {
      lease?.release();
    }
  }

  Future<bool> revalidate() async {
    final fresh = await read(
      service._runRepository.getRunBySyncId(token.syncId),
    );
    final saved = await read(service._runRepository.pauses.get(run.id));
    return fresh != null &&
        fresh.id == run.id &&
        fresh.syncId == run.syncId &&
        !fresh.isDeleted &&
        (fresh.status == AgentRunStatus.running ||
            fresh.status == AgentRunStatus.queued) &&
        saved != null &&
        saved.belongsTo(identity) &&
        saved.claimedAt == null &&
        saved.sameResumeIntent(pause);
  }

  /// Captured database cleanup is joined even after ready admission closes.
  Future<void> cleanup(
    String reason, {
    AgentRunStatus status = AgentRunStatus.failed,
  }) async {
    final fresh = await service._runRepository.getRunBySyncId(token.syncId);
    final saved = await service._runRepository.pauses.get(run.id);
    if (fresh == null ||
        fresh.id != run.id ||
        fresh.syncId != run.syncId ||
        fresh.isDeleted ||
        saved == null ||
        !saved.belongsTo(identity) ||
        !saved.sameResumeIntent(pause) ||
        (claimed ? saved.claimedAt != claimedAt : saved.claimedAt != null)) {
      return;
    }
    await service._runRepository.updateStepIfActive(
      id: pause.stepId,
      status: AgentRunStepStatus.skipped,
      markCompleted: true,
    );
    await service._runRepository.markRunTerminalIfActive(
      id: run.id,
      status: status,
      metadataPatch: {
        AgentRunLifecycle.statusReason: reason,
        agentFailureCategoryMetadataKey:
            AgentFailureCategory.permissionDenied.jsonName,
      },
    );
  }

  void settle(Object? failure, StackTrace? stack) {
    if (failure != null) {
      completion.completeError(failure, stack);
    } else {
      removeCloseHook?.call();
      completion.complete();
    }
  }
}
