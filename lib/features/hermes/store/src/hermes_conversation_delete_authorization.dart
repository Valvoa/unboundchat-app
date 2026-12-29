// SPDX-License-Identifier: MIT
part of '../hermes_conversation_store.dart';

void _completeDeleteWrite(
  HermesConversationStore store,
  ({HermesChannelBinding binding, HermesGatewayAccount gateway}) bound,
  bool Function()? canWrite,
  HermesDeleteExpectation? expected,
) {
  final refusal = _deleteWriteRefusal(store, bound, canWrite, expected);
  if (refusal != null) throw _DeleteWriteInvalidated(refusal);
  store._accountAuthority.requireFreshMessageAdmission();
}

HermesConversationResult<HermesConversationMutation>? _deleteWriteRefusal(
  HermesConversationStore store,
  ({HermesChannelBinding binding, HermesGatewayAccount gateway}) bound,
  bool Function()? canWrite,
  HermesDeleteExpectation? expected,
) {
  if (expected != null) {
    final gatewayId = bound.gateway.gatewayId;
    final binding = bound.binding;
    if (gatewayId != expected.address.gatewayId ||
        binding.rootChannelId != expected.address.rootChannelId ||
        binding.channelId != expected.address.remoteConversationId ||
        binding.origin == 'history_import' ||
        binding.routeKind == HermesConversationRouteKind.legacyUnresolved) {
      return const HermesConversationResult.rejected(
        'conversation_route_changed',
        stage: HermesConversationRefusalStage.addressLoad,
      );
    }
    final admission = store._conversationAdmissions[gatewayId];
    final token = expected.admission;
    if (token == null ||
        !store.deleteAdmissions.isCurrent(expected) ||
        admission?.deviceGeneration != token.deviceGeneration ||
        bound.gateway.deviceGeneration != token.deviceGeneration ||
        admission?.capabilityRevision != token.capabilityRevision) {
      return hermesDeleteAdmissionRefusal;
    }
  }
  return canWrite?.call() == false ? hermesDeleteAdmissionRefusal : null;
}

Future<HermesConversationResult<HermesConversationMutation>?>
_validateCommittedDelete(
  HermesConversationStore store,
  int id,
  HermesGuardedDeleteWrite write,
  Stopwatch elapsed,
) async {
  try {
    final bound = await store._findChannelBinding(id);
    if (bound != null &&
        !store._accountAuthority.terminal &&
        identical(
          store.deleteAdmissions.writeFor(write.actionId, write.savedFence),
          write,
        ) &&
        _deleteWriteRefusal(store, bound, write.canWrite, write.expected) ==
            null) {
      return null;
    }

    // Revoke only this reservation. A concurrent replacement keeps its own
    // callback and fence. The captured database remains open for settlement.
    store.deleteAdmissions.forgetWrite(write);
    final refusedFence = write.savedFence + 1;
    final settled =
        await (store._db.update(store._db.hermesConversationMutations)..where(
              (t) =>
                  t.clientActionId.equals(write.actionId) &
                  t.attemptFence.equals(write.savedFence) &
                  t.lastOutcome.isIn(['pending', 'unknown']) &
                  t.restoreQuarantined.equals(false),
            ))
            .write(
              HermesConversationMutationsCompanion(
                attemptFence: Value(refusedFence),
                lastOutcome: const Value('rejected'),
                updatedAt: Value(store._now()),
              ),
            );
    if (settled == 0) {
      // A snapshot or drain may have accepted this exact action while its save
      // was committing. A newer pending save keeps its own dispatch authority.
      final current = await store.loadConversationMutation(write.actionId);
      return current?.outcome == HermesConversationOutcome.accepted
          ? current
          : hermesCommittedDeleteRefusal;
    }

    HermesOutboxDiagnosticSink(store.historyDiagnostics).event(
      LogEvents.syncHermesSessionDegraded,
      fields: {
        'operation': LogValue.token('conversation_delete_dispatch'),
        'reason': LogValue.token('admission_revoked'),
        'actionRef': LogValue.ref(LogRef.uuid(write.actionId)),
        'attemptCount': LogValue.count(refusedFence),
        'elapsedMs': LogValue.elapsed(elapsed.elapsed),
        'errorCode': LogValue.errorCode(
          AppErrorCode.hermesDeleteRemoteUnavailable,
        ),
      },
    );
    return hermesCommittedDeleteRefusal;
  } on Object catch (error) {
    // The waiting caller may already have timed out or retired. The save
    // still owns diagnostics for its captured journal operation.
    HermesOutboxDiagnosticSink(store.historyDiagnostics).event(
      LogEvents.syncHermesSessionFailed,
      fields: {
        'operation': LogValue.token('conversation_delete_dispatch'),
        'reason': LogValue.token('journal_settlement_failed'),
        'actionRef': LogValue.ref(LogRef.uuid(write.actionId)),
        'attemptCount': LogValue.count(write.savedFence),
        'elapsedMs': LogValue.elapsed(elapsed.elapsed),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(AppErrorCode.localDatabaseFailed),
      },
    );
    // A caller that is still waiting must not report this failure again.
    markHermesDeleteFailureReported(error);
    rethrow;
  }
}
