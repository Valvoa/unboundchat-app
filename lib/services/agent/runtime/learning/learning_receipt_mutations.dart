// SPDX-License-Identifier: MIT
part of 'learning_coordinator_impl.dart';

extension _LearningReceiptMutations on LearningCoordinatorImpl {
  Future<ReviewActions> _recoverJobReviewActions(AgentLearningJob job) async {
    final result = jobs.decodeResult(job);
    var prior = ReviewActions(
      actions: [
        for (final raw in result['actions'] as List? ?? const [])
          if (raw is Map) LearningAction.fromJson(raw.cast<String, dynamic>()),
      ],
      skillBase: {
        for (final entry in (result['skillBase'] as Map? ?? const {}).entries)
          if (entry.key is String && entry.value is int)
            entry.key as String: entry.value as int,
      },
    );
    final reviewIds = await runs.learningRunIds(job.jobUuid);
    final linkedId = job.reviewRunId;
    if (linkedId != null && !reviewIds.contains(linkedId)) {
      reviewIds.add(linkedId);
    }
    reviewIds.sort();
    for (final id in reviewIds) {
      prior = _merge(prior, await forks.recoverActions(id));
    }
    return prior;
  }

  Future<void> _mutateReceipt(
    LearningReceipt receipt,
    LearningAction action, {
    required bool approve,
  }) async {
    var cancelled = false;
    final completion = Completer<void>();
    final removeHook = registerStartOwner?.call(
      () => cancelled = true,
      completion.future,
    );
    void requireCurrent() {
      if (cancelled) throw const AgentRunCancelledException();
    }

    try {
      final job = await jobs.atomicReceipt(
        memory: memory,
        skills: skills,
        requireCurrent: requireCurrent,
        action: () async {
          final globalSkills = await skills.snapshotForScope(projectId: null);
          requireCurrent();
          return approve
              ? _approveReceipt(receipt, action)
              : _undoReceipt(receipt, action, globalSkills);
        },
      );
      AppLogger.instance.event(
        LogEvents.agentRuntimeLearningUndoOk,
        fields: {
          ..._jobFields(job),
          'action': LogValue.token(approve ? 'approve' : action.kind.name),
        },
      );
    } finally {
      // Drift has joined commit/rollback before returning this operation.
      // The close hook waits completion; the operation never waits its hook.
      removeHook?.call();
      completion.complete();
    }
  }

  Future<AgentLearningJob> _undoReceipt(
    LearningReceipt receipt,
    LearningAction action,
    SkillRepository globalSkills,
  ) async {
    final (job, result, index) = await _locate(receipt, action);
    switch (action.kind) {
      case LearningActionKind.memoryAdded ||
          LearningActionKind.userProfileAdded:
        final raw = action.memoryUndoJson;
        if (raw == null) {
          throw const LearningActionException(
            AppErrorCode.agentLearningActionUnknown,
          );
        }
        final outcome = await memory.undo(
          MemoryUndoToken.fromJson(raw),
          actor: MemoryWriteActor.user,
        );
        if (outcome.response['success'] != true) _conflict(action);
      case LearningActionKind.memoryProposalStaged:
        // Undo of a staged proposal is Discard: nothing was applied.
        break;
      case LearningActionKind.skillMarkedStale ||
          LearningActionKind.skillArchived:
        final name = action.skillName;
        final prior = action.priorSkillState;
        final version = action.versionNumber;
        final expected = action.kind == LearningActionKind.skillMarkedStale
            ? SkillState.stale
            : SkillState.archived;
        // Legacy receipts have no transition proof. Never infer it from the
        // current catalog, which may already contain a newer user decision.
        if (name == null ||
            version == null ||
            !SkillState.values.any((state) => state.name == prior) ||
            globalSkills.getPackage(name)?.state != expected) {
          _conflict(action);
        }
        final history = await globalSkills.versions(name);
        if (history.isEmpty ||
            !history.first.isCurrent ||
            history.first.versionNumber != version) {
          _conflict(action);
        }
        await globalSkills.setState(name, SkillState.values.byName(prior!));
      case LearningActionKind.skillCreated ||
          LearningActionKind.skillPatched ||
          LearningActionKind.skillFileWritten ||
          LearningActionKind.skillFileRemoved ||
          LearningActionKind.skillDeleted:
        await _undoSkill(action, result, globalSkills);
    }
    await _resolve(job, result, index);
    return job;
  }

  Future<AgentLearningJob> _approveReceipt(
    LearningReceipt receipt,
    LearningAction action,
  ) async {
    if (action.kind != LearningActionKind.memoryProposalStaged ||
        action.proposalJson == null) {
      throw const LearningActionException(
        AppErrorCode.agentLearningActionUnknown,
      );
    }
    final (job, result, index) = await _locate(receipt, action);
    final proposal = MemoryProposal.fromJson(action.proposalJson!);
    final outcome = await memory.applyProposal(proposal);
    if (outcome.response['success'] != true) _conflict(action);
    final undo = outcome.undo;
    if (outcome.changed && undo != null) {
      final actions = (result['actions'] as List? ?? const []).toList();
      actions.add(
        LearningAction(
          kind: undo.target == HermesMemoryTarget.memory
              ? LearningActionKind.memoryAdded
              : LearningActionKind.userProfileAdded,
          label: memoryActionLabel(undo.target),
          memoryUndoJson: undo.toJson(),
        ).toJson(),
      );
      result['actions'] = actions;
    }
    await _resolve(job, result, index);
    return job;
  }

  Future<void> _undoSkill(
    LearningAction action,
    Map<String, Object?> result,
    SkillRepository globalSkills,
  ) async {
    final name = action.skillName;
    final version = action.versionNumber;
    final base = (result['skillBase'] as Map?)?[name];
    if (name == null || version == null || base is! int) {
      throw const LearningActionException(
        AppErrorCode.agentLearningActionUnknown,
      );
    }

    final history = await globalSkills.versions(name);
    if (history.isEmpty ||
        !history.first.isCurrent ||
        history.first.versionNumber != version) {
      _conflict(action);
    }
    if (base == 0) {
      // The review created it: archive, never delete.
      await globalSkills.commit(
        [SkillMutation(name, null)],
        actor: SkillActor.user,
        reason: 'rollback',
      );
    } else {
      await globalSkills.rollback(name, base, actor: SkillActor.user);
    }
  }

  Never _conflict(LearningAction action) {
    AppLogger.instance.event(
      LogEvents.agentRuntimeLearningUndoBlocked,
      fields: {
        'action': LogValue.name(action.kind),
        'errorCode': LogValue.errorCode(AppErrorCode.agentLearningUndoConflict),
        'failureType': LogValue.errorType(
          const LearningActionException(AppErrorCode.agentLearningUndoConflict),
        ),
      },
    );
    throw const LearningActionException(AppErrorCode.agentLearningUndoConflict);
  }

  Future<(AgentLearningJob, Map<String, Object?>, int)> _locate(
    LearningReceipt receipt,
    LearningAction action,
  ) async {
    final job = await jobs.byUuid(receipt.jobUuid);
    if (job == null) {
      throw const LearningActionException(
        AppErrorCode.agentLearningActionUnknown,
      );
    }
    final result = jobs.decodeResult(job);
    final resolved = _resolved(result);
    final wanted = jsonEncode(action.toJson());
    final actions = result['actions'] as List? ?? const [];
    for (var i = 0; i < actions.length; i++) {
      if (resolved.contains(i)) continue;
      if (jsonEncode(actions[i]) == wanted) return (job, result, i);
    }
    throw const LearningActionException(
      AppErrorCode.agentLearningActionUnknown,
    );
  }

  Future<void> _resolve(
    AgentLearningJob job,
    Map<String, Object?> result,
    int index,
  ) async {
    result['resolved'] = [..._resolved(result), index];
    await jobs.writeResult(job.id, result);
  }

  Set<int> _resolved(Map<String, Object?> result) => {
    for (final value in result['resolved'] as List? ?? const [])
      if (value is int) value,
  };
}
