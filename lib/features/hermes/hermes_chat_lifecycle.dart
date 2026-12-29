// SPDX-License-Identifier: MIT
import 'dart:async';
import '../../core/async/bounded.dart';
import '../../core/errors/exceptions.dart';
import '../../core/config/interaction_budgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'hermes_management_controller.dart';

import '../../services/logging/log_events.dart';
import '../../services/logging/log_event.dart';
import '../../services/logging/log_events_hermes_chat_action.dart';
import 'hermes_management_models.dart';
import 'hermes_conversation_repository.dart';
import 'hermes_messenger.dart';

export 'hermes_management_repository.dart'
    show HermesCachedManagementParentKind, HermesCachedManagementTopology;

/// A remote management result retains its content-free refusal detail.
final class HermesChatActionException implements Exception {
  const HermesChatActionException(this.outcome, {this.problem});

  const HermesChatActionException.rejected()
    : outcome = HermesManagementOutcome.rejected,
      problem = null;

  const HermesChatActionException.unknown()
    : outcome = HermesManagementOutcome.unknown,
      problem = null;

  /// The controller's bounded result, including unknown admission.
  final HermesManagementOutcome outcome;

  /// Content-free refusal detail retained for exported diagnostics.
  final HermesManagementProblem? problem;
}

/// A cached archive read error still needs an event at its visible surface.
void reportHermesArchiveReadFailure(int conversationId, Object error) {
  final timedOut = error is TimeoutException;
  recordHermesChatActionEvent(
    timedOut
        ? LogEvents.uiHermesChatActionTimedOut
        : LogEvents.uiHermesChatActionFailed,
    operation: 'load_local_archive',
    conversationId: conversationId,
    elapsed: Duration.zero,
    error: error,
    reason: timedOut
        ? 'local_archive_read_timed_out'
        : 'local_archive_read_failed',
    errorCode: timedOut
        ? AppErrorCode.remoteOperationOutcomeUnknownUnclassified
        : AppErrorCode.asyncReadFailed,
  );
}

/// Remote restore requires a positive relay acknowledgement.
bool hermesChatActionConfirmed(HermesManagementResult result) =>
    switch (result.outcome) {
      HermesManagementOutcome.applied ||
      HermesManagementOutcome.appliedRefreshPending ||
      HermesManagementOutcome.alreadyAbsent => true,
      _ => false,
    };

/// Logs only operation codes and local row IDs, including unknown outcomes.
Future<T> runHermesChatAction<T>({
  required int conversationId,
  required String operation,
  required Future<T> Function() action,
}) async {
  final elapsed = Stopwatch()..start();
  void record(LogEvent event, {Object? error, String? reason}) =>
      recordHermesChatActionEvent(
        event,
        operation: operation,
        conversationId: conversationId,
        elapsed: elapsed.elapsed,
        error: error,
        reason: reason,
        stage: error is HermesConversationDeleteException ? error.stage : null,
        routeCondition: error is HermesConversationDeleteException
            ? error.routeCondition
            : null,
        errorCode: operation == 'delete_local_media'
            ? AppErrorCode.hermesDeleteMediaCleanupFailed
            : operation == 'delete_local_copy'
            ? AppErrorCode.hermesDeleteLocalFailed
            : operation.startsWith('delete_') ||
                  operation.startsWith('resolve_delete_')
            ? AppErrorCode.hermesDeleteRemoteUnavailable
            : AppErrorCode.remoteOperationOutcomeUnknownUnclassified,
      );

  record(LogEvents.uiHermesChatActionStarted);
  try {
    final value = await action();
    record(LogEvents.uiHermesChatActionOk);
    return value;
  } on Object catch (error) {
    final unknown =
        error is HermesChatActionException &&
            error.outcome == HermesManagementOutcome.unknown ||
        error is HermesConversationDeleteException &&
            error.outcome != HermesConversationOutcome.rejected;
    record(
      error is AsyncOperationCancelledException
          ? LogEvents.uiHermesChatActionCancelled
          : error is TimeoutException
          ? LogEvents.uiHermesChatActionTimedOut
          : unknown
          ? LogEvents.uiHermesChatActionDegraded
          : LogEvents.uiHermesChatActionFailed,
      error: error,
      reason: error is HermesChatActionException
          ? (error.problem?.name ?? error.outcome.name)
          : error is HermesConversationDeleteException
          ? error.reason ?? error.outcome.name
          : error is AsyncOperationCancelledException
          ? 'conversation_owner_changed'
          : error is HermesMessengerException
          ? error.reason.name
          : error is TimeoutException
          ? 'timed_out'
          : 'operation_failed',
    );
    rethrow;
  }
}

/// The controller has already bounded the remote wait and reconciled it.
void requireHermesChatConfirmation(HermesManagementResult result) {
  if (hermesChatActionConfirmed(result)) return;
  if (result.problem == HermesManagementProblem.timedOut) {
    throw TimeoutException('hermes_chat_action_unconfirmed');
  }
  throw HermesChatActionException(result.outcome, problem: result.problem);
}

/// Retains the existing controller for as long as the chat needs Restore.
final hermesChatRestoreProvider =
    Provider.autoDispose<Future<void> Function(String, String)>((ref) {
      final controller = ref.watch(hermesManagementControllerProvider.notifier);
      return (gatewayId, channelId) async {
        requireHermesChatConfirmation(
          await controller.setArchived(gatewayId, channelId, false),
        );
      };
    });

/// Unknown outcomes need the existing uncertain-result feedback.
bool isHermesChatActionUnknown(Object error) =>
    error is TimeoutException ||
    error is HermesChatActionException &&
        error.outcome == HermesManagementOutcome.unknown;

/// Pending work is not a confirmed deletion, even if it has been queued.
final class HermesConversationDeleteException
    with LoggableError
    implements Exception {
  const HermesConversationDeleteException(
    this.outcome, {
    this.reason,
    this.stage,
    this.routeCondition,
  });
  final HermesConversationOutcome outcome;

  /// Source-owned admission detail; remote bodies never enter this field.
  final String? reason;
  final HermesConversationRefusalStage? stage;
  final HermesConversationRouteCondition? routeCondition;

  @override
  String get errorCode => AppErrorCode.hermesDeleteRemoteUnavailable;
}

/// A local route refusal carries a stable diagnostic without transport content.
final class HermesConversationDeleteUnavailable
    with LoggableError
    implements Exception {
  const HermesConversationDeleteUnavailable(
    this.errorCode, {
    this.reason = 'route_gone',
  });
  @override
  final String errorCode;
  final String reason;
}

/// Known remote unavailability can authorize local-only deletion.
Future<void> deleteHermesChat({
  required int conversationId,
  required HermesMessengerRepository repository,
  required Future<bool> Function(int) usesE2e,
  Future<bool> Function(int)? usesDurableDelete,
  Future<bool> Function(int)? remoteDeleteAvailable,
  required Future<HermesManagementResult> Function(String, String)
  deleteChannel,
  required Future<HermesConversationOutcome> Function(int) deleteConversation,
  required void Function() requireCurrent,
  bool boundDurableDelete = true,
}) => runHermesChatAction(
  conversationId: conversationId,
  operation: 'delete_chat',
  action: () async {
    Future<T> wait<T>(Future<T> work, Duration within) => bounded(
      work,
      within: within,
      onTimeout: LogEvents.uiHermesChatActionTimedOut,
    );
    final remoteElapsed = Stopwatch()..start();
    try {
      if (remoteDeleteAvailable != null &&
          !await wait(
            remoteDeleteAvailable(conversationId),
            InteractionBudgets.storage,
          )) {
        throw const HermesChatActionException.rejected();
      }
      final encrypted = await runHermesChatAction(
        conversationId: conversationId,
        operation: 'resolve_delete_mode',
        action: () => wait(usesE2e(conversationId), InteractionBudgets.storage),
      );
      final durable = !encrypted && usesDurableDelete != null
          ? await runHermesChatAction(
              conversationId: conversationId,
              operation: 'resolve_delete_route',
              action: () => wait(
                usesDurableDelete(conversationId),
                InteractionBudgets.storage,
              ),
            )
          : false;
      requireCurrent();
      if (encrypted || durable) {
        await runHermesChatAction(
          conversationId: conversationId,
          operation: encrypted
              ? 'delete_encrypted_conversation'
              : 'delete_relay_conversation',
          action: () async {
            final deleting = deleteConversation(conversationId);
            final outcome = await (boundDurableDelete
                ? wait(deleting, InteractionBudgets.network)
                : deleting);
            if (outcome != HermesConversationOutcome.accepted) {
              throw HermesConversationDeleteException(outcome);
            }
          },
        );
        // Saved v3 identities, including legacy routes, belong to the mutation
        // owner. A channel 404 cannot confirm their conversation tombstone.
        return;
      }
      await runHermesChatAction(
        conversationId: conversationId,
        operation: 'delete_relay_channel',
        action: () async {
          final binding = await wait(
            repository.loadConversationBinding(conversationId),
            InteractionBudgets.storage,
          );
          requireCurrent();
          requireHermesChatConfirmation(
            await wait(
              deleteChannel(binding.gatewayId, binding.channelId),
              InteractionBudgets.network,
            ),
          );
        },
      );
      // log-hygiene: ignore recordHermesChatActionEvent below owns this fallback.
    } on HermesConversationDeleteUnavailable catch (error) {
      // Route retirement and absent account authority are definitive here.
      // Offline and uncertain remote outcomes still require confirmation.
      requireCurrent();
      recordHermesChatActionEvent(
        LogEvents.uiHermesChatActionDegraded,
        operation: 'delete_remote_copy',
        conversationId: conversationId,
        elapsed: remoteElapsed.elapsed,
        error: error,
        reason: error.reason,
        errorCode: error.errorCode,
      );
    }
    requireCurrent();
    await runHermesChatAction(
      conversationId: conversationId,
      operation: 'delete_local_copy',
      action: () => repository.deleteConversationLocally(conversationId),
    );
  },
);
