// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:uuid/uuid.dart';

import '../../../../core/errors/exceptions.dart';
import '../../../../core/utils/log_ref.dart';
import '../../../../core/async/bounded.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/database/tables.dart' show HermesOutboxReasonCode;
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../hermes/hermes_conversation_address.dart';
import '../../../hermes/hermes_conversation_repository.dart';
import '../../../hermes/hermes_interactive_messenger.dart';
import '../../../hermes/hermes_messenger.dart';
import '../../../hermes/hermes_native_control.dart';

/// One user intent. Repeated submits join it; outbox Retry keeps its saved ID.
final class HermesNativeControlRequest {
  HermesNativeControlRequest._(this._action, this._within, this._cleanup);

  final Future<HermesNativeControlSubmissionState> Function(bool Function())
  _action;
  final Duration _within;
  final Future<void> Function()? _cleanup;
  Future<HermesNativeControlSubmissionState>? _submission;
  bool _expired = false;

  /// Never queues a second command, even after an uncertain or failed result.
  Future<HermesNativeControlSubmissionState> submit() =>
      _submission ??= _submit();

  Future<HermesNativeControlSubmissionState> _submit() async {
    try {
      return await bounded(
        _action(() => !_expired),
        within: _within,
        onTimeout: LogEvents.performanceBoundedOperationFailed,
      );
      // log-hygiene: ignore bounded above already reports this timeout.
    } on TimeoutException {
      _expired = true;
      return HermesNativeControlSubmissionState.unconfirmed;
    } finally {
      await _cleanup?.call();
    }
  }
}

/// Conversation-scoped controls using the existing admitted queue and Stop.
///
/// Queue callbacks must retain the app's account, partition and route guards.
/// No reply prose is parsed: stock replies stay in the normal transcript.
final class HermesNativeControlsController {
  HermesNativeControlsController({
    required this.localConversationId,
    required this.address,
    required HermesConversationRepository repository,
    required Future<HermesQueuedText> Function(String text) queueText,
    required Stream<HermesConversationDelivery> Function() watchDelivery,
    required Future<HermesLiveStopResult> Function() requestStop,
    required bool Function() isCurrent,
    Duration? within,
  }) : _repository = repository,
       _queueText = queueText,
       _watchDelivery = watchDelivery,
       _requestStop = requestStop,
       _isCurrent = isCurrent,
       _within = within ?? InteractionBudgets.network,
       _renameWithin = within ?? InteractionBudgets.hermesRead;

  final int localConversationId;
  final HermesConversationAddress address;
  final HermesConversationRepository _repository;
  final Future<HermesQueuedText> Function(String text) _queueText;
  final Stream<HermesConversationDelivery> Function() _watchDelivery;
  final Future<HermesLiveStopResult> Function() _requestStop;
  final bool Function() _isCurrent;
  final Duration _within;
  final Duration _renameWithin;

  bool _checkpointListSubmitted = false;

  /// A list must be admitted before the dialog offers checkpoint restoration.
  bool get hasSubmittedCheckpointList => _checkpointListSubmitted;

  /// Used again after a dialog so stale screen callbacks cannot send.
  bool get isCurrent => _isCurrent();

  /// The repository owns both durable rename stages and its one title command.
  HermesNativeControlRequest rename(String name) {
    HermesNativeCommandBuilder.rename(name);
    StreamIterator<HermesConversationResult<HermesConversationMutation>?>?
    iterator;
    final requestId = const Uuid().v4();
    final elapsed = Stopwatch();
    String? actionId;
    var late = false;
    var finished = false;
    Object? failure;
    HermesNativeControlSubmissionState? terminal;
    Map<String, LogValue> fields(String state) => {
      'requestId': LogValue.ref(LogRef.opaque(requestId)),
      if (actionId != null)
        'clientActionId': LogValue.ref(LogRef.opaque(actionId!)),
      'conversationId': LogValue.count(localConversationId),
      'gateway': LogValue.ref(LogRef.gateway(address.gatewayId)),
      'elapsedMs': LogValue.elapsed(elapsed.elapsed),
      'state': LogValue.token(state),
    };
    return _request(
      () async {
        elapsed.start();
        AppLogger.instance.event(
          LogEvents.chatConversationRenameStarted,
          fields: fields('started'),
        );
        try {
          final result = await _repository.renameConversation(
            localConversationId,
            title: name,
          );
          actionId = result.value?.clientActionId;
          if (finished) return HermesNativeControlSubmissionState.unconfirmed;
          if (result.outcome == HermesConversationOutcome.pending &&
              actionId != null) {
            late = true;
            final events = StreamIterator(
              _repository.watchConversationMutationAction(actionId!),
            );
            iterator = events;
            while (await events.moveNext()) {
              if (finished || !isCurrent) {
                return terminal =
                    HermesNativeControlSubmissionState.unconfirmed;
              }
              final outcome = events.current?.outcome;
              if (outcome == HermesConversationOutcome.accepted ||
                  outcome == HermesConversationOutcome.rejected) {
                return terminal = outcome == HermesConversationOutcome.accepted
                    ? HermesNativeControlSubmissionState.submitted
                    : HermesNativeControlSubmissionState.failed;
              }
              // A transient unknown is still reconciling until the bounded deadline.
            }
          }
          return terminal = switch (result.outcome) {
            HermesConversationOutcome.accepted =>
              HermesNativeControlSubmissionState.submitted,
            HermesConversationOutcome.rejected =>
              HermesNativeControlSubmissionState.failed,
            _ => HermesNativeControlSubmissionState.unconfirmed,
          };
        } catch (error) {
          failure = error;
          rethrow;
        }
      },
      within: _renameWithin,
      cleanup: () async {
        finished = true;
        if (elapsed.isRunning) {
          final submitted =
              terminal == HermesNativeControlSubmissionState.submitted;
          final rejected =
              terminal == HermesNativeControlSubmissionState.failed;
          final timedOut =
              failure is TimeoutException ||
              terminal == null && failure == null;
          final state = submitted
              ? late
                    ? 'settled_late'
                    : 'ok'
              : timedOut
              ? 'timed_out'
              : rejected
              ? 'rejected'
              : 'unknown';
          AppLogger.instance.event(
            submitted
                ? LogEvents.chatConversationRenameOk
                : timedOut
                ? LogEvents.chatConversationRenameTimedOut
                : rejected
                ? LogEvents.chatConversationRenameFailed
                : LogEvents.chatConversationRenameDegraded,
            fields: {
              ...fields(state),
              if (terminal != HermesNativeControlSubmissionState.submitted)
                'errorRuntimeType': LogValue.errorType(
                  failure ??
                      (terminal == null
                          ? TimeoutException('rename_reconciliation')
                          : StateError('rename_unconfirmed')),
                ),
              if (terminal != HermesNativeControlSubmissionState.submitted)
                'errorCode': LogValue.errorCode(
                  rejected
                      ? AppErrorCode.conversationListRowInvalid
                      : AppErrorCode.remoteOperationOutcomeUnknownUnclassified,
                ),
            },
          );
        }
        try {
          await iterator?.cancel();
        } catch (error) {
          AppLogger.instance.event(
            LogEvents.chatConversationRenameDegraded,
            fields: {
              ...fields('observation_cleanup'),
              'errorRuntimeType': LogValue.errorType(error),
              'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
            },
          );
        }
      },
    );
  }

  /// Stock branches in place; this never creates or switches an app list row.
  HermesNativeControlRequest branchHere(String name) =>
      _text(HermesNativeCommandBuilder.branchHere(name));

  /// The reply lists filesystem checkpoints in the ordinary chat transcript.
  HermesNativeControlRequest checkpoints() =>
      _text(HermesNativeCommandBuilder.rollbackList(), checkpointList: true);

  /// Confirmation is explicit. This control never mutates the chat history.
  HermesNativeControlRequest rollbackTo(
    String checkpoint, {
    required bool confirmed,
  }) {
    if (!confirmed) throw ArgumentError('confirmation_required');
    return _text(HermesNativeCommandBuilder.rollbackTo(checkpoint));
  }

  /// Session-only override; no global flag or invented clear-default command.
  HermesNativeControlRequest modelOverride(String model, {String? provider}) =>
      _text(
        HermesNativeCommandBuilder.modelOverride(model, provider: provider),
      );

  /// Kept on the authenticated typed stop_run route; never sends slash text.
  HermesNativeControlRequest stop() => _request(() async {
    final result = await _requestStop();
    return switch (result.state) {
      HermesLiveStopState.requested =>
        HermesNativeControlSubmissionState.requested,
      HermesLiveStopState.unknown =>
        HermesNativeControlSubmissionState.unconfirmed,
      HermesLiveStopState.disconnected || HermesLiveStopState.unavailable =>
        HermesNativeControlSubmissionState.failed,
    };
  });

  HermesNativeControlRequest _request(
    Future<HermesNativeControlSubmissionState> Function() action, {
    Future<void> Function()? cleanup,
    Duration? within,
  }) => HermesNativeControlRequest._(
    (active) async {
      try {
        if (!active() || !isCurrent) {
          return HermesNativeControlSubmissionState.failed;
        }
        final route = await _repository.loadConversationAddress(
          localConversationId,
        );
        if (!active() ||
            !isCurrent ||
            route.outcome == HermesConversationOutcome.rejected ||
            route.value != null && route.value != address) {
          return HermesNativeControlSubmissionState.failed;
        }
        if (route.outcome != HermesConversationOutcome.accepted ||
            route.value == null) {
          return HermesNativeControlSubmissionState.unconfirmed;
        }
        return await action();
      } catch (error) {
        AppLogger.instance.event(LogEvents.uiActionFailed);
        // An unexpected transport/storage error cannot prove a hard refusal.
        return HermesNativeControlSubmissionState.unconfirmed;
      }
    },
    within ?? _within,
    cleanup,
  );

  HermesNativeControlRequest _text(String text, {bool checkpointList = false}) {
    StreamIterator<HermesConversationDelivery>? iterator;
    var finished = false;
    return _request(
      () async {
        HermesQueuedText queued;
        try {
          queued = await _queueText(text);
        } on HermesMessengerException {
          // The existing atomic queue rejected admission before any send.
          AppLogger.instance.event(LogEvents.chatHermesSendBlocked);
          return HermesNativeControlSubmissionState.failed;
        }
        if (finished) return HermesNativeControlSubmissionState.unconfirmed;
        // Keep observing the saved message, never queue again to learn its state.
        final events = StreamIterator(_watchDelivery());
        iterator = events;
        while (await events.moveNext()) {
          final delivery = events.current.messages[queued.localMessageId];
          final uncertain = switch (delivery?.reasonCode) {
            HermesOutboxReasonCode.legacyAttemptUnknown ||
            HermesOutboxReasonCode.interruptedAttempt ||
            HermesOutboxReasonCode.timedOut ||
            HermesOutboxReasonCode.networkUnavailable ||
            HermesOutboxReasonCode.malformedSuccess ||
            HermesOutboxReasonCode.restoredDeliveryUnknown ||
            HermesOutboxReasonCode.retryWindowExpired ||
            HermesOutboxReasonCode.clockInconsistent => true,
            _ => false,
          };
          final state = switch (delivery?.status) {
            HermesMessageDeliveryStatus.sent =>
              HermesNativeControlSubmissionState.submitted,
            HermesMessageDeliveryStatus.notSent when uncertain =>
              HermesNativeControlSubmissionState.unconfirmed,
            HermesMessageDeliveryStatus.notSent ||
            HermesMessageDeliveryStatus.canceled =>
              HermesNativeControlSubmissionState.failed,
            HermesMessageDeliveryStatus.needsReview ||
            HermesMessageDeliveryStatus.stoppedRetrying =>
              HermesNativeControlSubmissionState.unconfirmed,
            _ => null,
          };
          if (state != null) {
            if (checkpointList &&
                state == HermesNativeControlSubmissionState.submitted) {
              _checkpointListSubmitted = true;
            }
            return state;
          }
        }
        return HermesNativeControlSubmissionState.unconfirmed;
      },
      cleanup: () async {
        finished = true;
        try {
          await iterator?.cancel();
        } catch (error) {
          AppLogger.instance.event(LogEvents.uiActionFailed);
        }
      },
    );
  }
}
