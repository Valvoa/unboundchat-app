// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../../../core/async/bounded.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_events_hermes_chat_action.dart';
import '../../../hermes/hermes_conversation_address.dart';
import '../../../hermes/hermes_conversation_repository.dart';

const hermesDeleteAdmissionWaitLimit = Duration(seconds: 8);
const _operation = 'wait_delete_conversation_admission';

/// Await only a session-owned readiness signal, within the original deadline.
Future<HermesConversationResult<HermesConversationMutation>>
waitForHermesDeleteAdmission({
  required int id,
  required HermesDeleteAdmissions admissions,
  required Future<HermesConversationResult<HermesConversationMutation>>
  Function(
    int id, {
    required bool Function() canWrite,
    HermesDeleteExpectation? expected,
  })
  persistDelete,
  required HermesConversationAddress address,
  required HermesConversationResult<HermesConversationMutation> original,
  required bool Function() ownerIsCurrent,
  required Future<void> ownerCancelled,
  required Duration Function() elapsed,
  required void Function() onHandoff,
}) async {
  final gatewayId = address.gatewayId;
  final stopped = Completer<void>();
  var changed = Completer<void>();
  Duration? handoffElapsed;
  var ownerRetired = false;
  var outcome = HermesDeleteWaitOutcome.refused;
  void stopWaiting() {
    if (handoffElapsed == null && !stopped.isCompleted) stopped.complete();
  }

  final subscription = admissions.changesFor(gatewayId).listen((_) {
    if (!changed.isCompleted) changed.complete();
  });
  final remaining = hermesDeleteAdmissionWaitLimit - elapsed();
  final timer = Timer(remaining, stopWaiting);
  unawaited(
    ownerCancelled.then((_) {
      ownerRetired = true;
      stopWaiting();
    }),
  );

  recordHermesChatActionEvent(
    LogEvents.uiHermesChatActionStarted,
    operation: _operation,
    conversationId: id,
    elapsed: Duration.zero,
  );
  try {
    while (true) {
      if (ownerRetired || !ownerIsCurrent()) {
        outcome = HermesDeleteWaitOutcome.cancelled;
        throw const AsyncOperationCancelledException(
          'conversation_owner_changed',
        );
      }
      if (stopped.isCompleted || elapsed() >= hermesDeleteAdmissionWaitLimit) {
        outcome = HermesDeleteWaitOutcome.timedOut;
        return original;
      }
      if (changed.isCompleted) changed = Completer<void>();
      final admission = admissions.current(gatewayId);
      if (admission == null) {
        await Future.any([changed.future, stopped.future]);
        continue;
      }
      final result = await bounded(
        Future.any([
          persistDelete(
            id,
            expected: (address: address, admission: admission),
            canWrite: () =>
                !stopped.isCompleted &&
                !ownerRetired &&
                elapsed() < hermesDeleteAdmissionWaitLimit &&
                ownerIsCurrent(),
          ),
          stopped.future.then((_) => null),
        ]),
        within: InteractionBudgets.network,
        onTimeout: LogEvents.uiHermesChatActionTimedOut,
        reportedElsewhere: hermesDeleteFailureReported,
      );
      if (result == null || ownerRetired || !ownerIsCurrent()) continue;
      if (result.outcome != HermesConversationOutcome.accepted &&
          (stopped.isCompleted ||
              elapsed() >= hermesDeleteAdmissionWaitLimit)) {
        continue;
      }
      if (result.code == hermesThreadsUnavailable && !result.committedRefusal) {
        if (identical(admissions.current(gatewayId), admission)) {
          await Future.any([changed.future, stopped.future]);
        }
        continue;
      }
      if (result.outcome != HermesConversationOutcome.rejected) {
        handoffElapsed = elapsed();
        outcome = HermesDeleteWaitOutcome.ready;
        onHandoff();
      }
      return result;
    }
  } finally {
    timer.cancel();
    await subscription.cancel();
    final waited = handoffElapsed ?? elapsed();
    recordHermesChatActionEvent(
      switch (outcome) {
        HermesDeleteWaitOutcome.ready => LogEvents.uiHermesChatActionOk,
        HermesDeleteWaitOutcome.timedOut =>
          LogEvents.uiHermesChatActionTimedOut,
        HermesDeleteWaitOutcome.cancelled =>
          LogEvents.uiHermesChatActionCancelled,
        HermesDeleteWaitOutcome.refused => LogEvents.uiHermesChatActionDegraded,
      },
      operation: _operation,
      conversationId: id,
      elapsed: waited,
      waited: waited,
      waitOutcome: outcome,
    );
  }
}
