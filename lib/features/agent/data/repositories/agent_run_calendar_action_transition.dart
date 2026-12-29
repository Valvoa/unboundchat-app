// SPDX-License-Identifier: MIT
part of 'agent_run_repository.dart';

extension CalendarActionRecovery on AgentRunRepository {
  /// Only a proven refusal can reopen the exact claimed Calendar attempt.
  /// Comparing the persisted start prevents a late receipt reopening a retry.
  Future<AgentExternalActionDraftMutationResult>
  restoreCalendarActionAfterPreDispatchRefusal({
    required int runId,
    required String draftId,
    required String confirmationToken,
    required AgentExternalActionType actionType,
    required String operationBindingHash,
    required DateTime executionStartedAt,
    required CalendarPreDispatchRefusal receipt,
    DateTime? now,
  }) {
    return _mutateExternalActionDraft(
      runId: runId,
      draftId: draftId,
      now: now,
      mutate: (draft, timestamp) {
        if (draft.status != AgentExternalActionDraftStatus.executing ||
            draft.executionStartedAt != executionStartedAt ||
            !const {
              AgentExternalActionType.calendarCreate,
              AgentExternalActionType.calendarUpdate,
              AgentExternalActionType.calendarDelete,
            }.contains(actionType)) {
          return AgentExternalActionDraftMutation(
            status: AgentExternalActionDraftMutationStatus.invalidStatus,
            draft: draft,
          );
        }
        // Evaluate every binding after projecting the claimed state back to
        // confirmed: the normal guard short-circuits on executing status.
        final guard = AgentExternalActionDraftGuardResult.evaluate(
          draft: draft.copyWith(
            status: AgentExternalActionDraftStatus.confirmed,
          ),
          confirmationToken: confirmationToken,
          provider: 'calendar',
          actionType: actionType,
          now: timestamp,
          requiredOperationBindingHash: operationBindingHash,
        );
        if (!guard.allowed || !receipt.consume()) {
          return AgentExternalActionDraftMutation(
            status: AgentExternalActionDraftMutationStatus.invalidStatus,
            draft: draft,
          );
        }
        return AgentExternalActionDraftMutation(
          status: AgentExternalActionDraftMutationStatus.applied,
          draft: guard.draft,
          applied: true,
        );
      },
    );
  }
}

extension ExternalActionOutcomeUnknown on AgentRunRepository {
  /// Ends only the exact claimed attempt whose provider call failed.
  /// An executed, restored or re-claimed draft does not match and is kept.
  /// A mismatch returns before the shared update, which always writes the run.
  Future<AgentExternalActionDraftMutationResult>
  markExternalActionDraftOutcomeUnknown({
    required int runId,
    required String draftId,
    required String confirmationToken,
    required AgentExternalActionType actionType,
    required String provider,
    required DateTime executionStartedAt,
    bool provenUnsent = false,
    DateTime? now,
  }) {
    return _db.transaction(() async {
      final timestamp = (now ?? DateTime.now()).toUtc();
      final run = await getRun(runId);
      final stored = AgentExternalActionDraftState.fromRunMetadata(
        decodeMetadata(run.metadata),
      ).draftById(draftId);
      final guard = AgentExternalActionDraftGuardResult.evaluate(
        draft: stored,
        confirmationToken: confirmationToken,
        provider: provider,
        actionType: actionType,
        now: timestamp,
      );
      if (guard.status !=
              AgentExternalActionDraftGuardStatus.alreadyExecuting ||
          stored?.executionStartedAt != executionStartedAt) {
        return AgentExternalActionDraftMutationResult(
          run: run,
          draft: stored,
          applied: false,
          status: stored == null
              ? AgentExternalActionDraftMutationStatus.notFound
              : AgentExternalActionDraftMutationStatus.invalidStatus,
        );
      }
      return _mutateExternalActionDraft(
        runId: runId,
        draftId: draftId,
        now: timestamp,
        mutate: (draft, _) => AgentExternalActionDraftMutation(
          status: AgentExternalActionDraftMutationStatus.applied,
          draft: draft.copyWith(
            status: AgentExternalActionDraftStatus.outcomeUnknown,
            context: provenUnsent
                ? {...draft.context, agentEmailSendProvenUnsentKey: true}
                : null,
          ),
          applied: true,
        ),
      );
    });
  }
}

extension RepeatedEmailSend on AgentRunRepository {
  /// Whether a started send of this email still has no known result. Only a
  /// sent repeat to the same people closes it, and only when a person confirmed
  /// that repeat after the attempt started. An ordinary send does not: it can
  /// match in two parts and still be another email. Reads every run, because
  /// the repeat can come from another chat, after a restart or after the first
  /// chat was deleted. A draft that is only now being prepared or claimed was
  /// never started, so it does not count. A record this version cannot read
  /// counts when it carries a hash of this email; no repeat can close it.
  Future<bool> hasUnsettledEmailSend({
    required Map<String, String> matchKeys,
    required String operationBindingHash,
  }) async {
    final metadata = _db.agentRuns.metadata;
    final rows =
        await (_db.selectOnly(_db.agentRuns)
              ..addColumns([metadata])
              ..where(
                metadata.contains(AgentExternalActionType.emailSend.jsonName),
              ))
            .get();
    final hashes = [...matchKeys.values, operationBindingHash];
    final started = <AgentExternalActionDraft>[];
    for (final row in rows) {
      final stored = row.read(metadata)!;
      final decoded = decodeMetadataWithValidity(stored);
      final unreadable = decoded.isMalformed
          ? [stored]
          : _unreadableStartedEmailSends(decoded.metadata);
      if (unreadable.any((text) => hashes.any(text.contains))) return true;
      started.addAll(
        AgentExternalActionDraftState.fromRunMetadata(
          decoded.metadata,
        ).drafts.where((draft) => draft.executionStartedAt != null),
      );
    }
    return started.any(
      (attempt) =>
          attempt.status != AgentExternalActionDraftStatus.executed &&
          attempt.context[agentEmailSendProvenUnsentKey] != true &&
          attempt.sendsSameEmail(matchKeys, operationBindingHash) &&
          !started.any((repeat) => _closesEmailSend(repeat, attempt)),
    );
  }

  /// The stored text of drafts [AgentExternalActionDraft.tryFromJson] rejects,
  /// without those that are known not to be an unsettled email send.
  Iterable<String> _unreadableStartedEmailSends(Map<String, dynamic> metadata) {
    final state = metadata[agentExternalActionDraftsMetadataKey];
    final drafts = state is Map ? state['drafts'] : null;
    if (drafts is! List) return const [];
    return drafts
        .whereType<Map>()
        .where((draft) {
          final context = draft['context'];
          return AgentExternalActionDraft.tryFromJson(draft) == null &&
              draft['actionType'] ==
                  AgentExternalActionType.emailSend.jsonName &&
              draft['executionStartedAt'] != null &&
              draft['status'] !=
                  AgentExternalActionDraftStatus.executed.jsonName &&
              !(context is Map &&
                  context[agentEmailSendProvenUnsentKey] == true);
        })
        .map(jsonEncode);
  }

  bool _closesEmailSend(
    AgentExternalActionDraft repeat,
    AgentExternalActionDraft attempt,
  ) {
    final attemptKeys = {
      for (final key in const [
        agentEmailMatchWhoSubjectKey,
        agentEmailMatchWhoTextKey,
      ])
        if (attempt.context[key] case final String value) key: value,
    };
    return repeat.status == AgentExternalActionDraftStatus.executed &&
        repeat.repeatsUnknownEmailSend &&
        (repeat.decidedAt?.isAfter(attempt.executionStartedAt!) ?? false) &&
        repeat.sendsSameEmail(attemptKeys, attempt.operationBindingHash ?? '');
  }

  /// Claims a confirmed send. Returns null and changes nothing when an earlier
  /// send of the email became uncertain after this draft was prepared, so
  /// nobody was asked about the repeat.
  Future<AgentExternalActionDraftMutationResult?>
  markEmailSendExecutingUnlessRepeated({
    required int runId,
    required String draftId,
    required String confirmationToken,
    required String provider,
    required String operationBindingHash,
    required Map<String, String> matchKeys,
    DateTime? now,
  }) {
    const actionType = AgentExternalActionType.emailSend;
    return _db.transaction(() async {
      final guard = AgentExternalActionDraftGuardResult.evaluate(
        draft: AgentExternalActionDraftState.fromRunMetadata(
          decodeMetadata((await getRun(runId)).metadata),
        ).draftById(draftId),
        confirmationToken: confirmationToken,
        provider: provider,
        actionType: actionType,
        now: now ?? DateTime.now(),
        requiredOperationBindingHash: operationBindingHash,
      );
      if (guard.allowed &&
          !guard.draft!.repeatsUnknownEmailSend &&
          await hasUnsettledEmailSend(
            matchKeys: matchKeys,
            operationBindingHash: operationBindingHash,
          ) &&
          !guard.draft!.isExpiredAt(now ?? DateTime.now())) {
        return null;
      }
      // Takes the time again: the confirmation can expire during the lookup.
      return markExternalActionDraftExecuting(
        runId: runId,
        draftId: draftId,
        confirmationToken: confirmationToken,
        actionType: actionType,
        provider: provider,
        requiredOperationBindingHash: operationBindingHash,
        now: now,
      );
    });
  }
}
