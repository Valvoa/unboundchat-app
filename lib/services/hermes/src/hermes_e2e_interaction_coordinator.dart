// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:uuid/uuid.dart';

import '../../../core/errors/exceptions.dart';
import '../../../core/utils/log_ref.dart';
import '../../../features/hermes/drift_hermes_messenger_repository.dart';
import '../../../features/hermes/hermes_interactive_messenger.dart';
import '../../../features/hermes/hermes_prompt.dart';
import '../../e2e/protocol/protocol.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../hermes_e2e_event_projection.dart';
import '../hermes_e2e_gateway.dart';
import '../hermes_relay_protocol.dart';

/// Prompt and recovery interactions; session authority stays with callbacks.
final class HermesE2eInteractionCoordinator {
  HermesE2eInteractionCoordinator({
    required this.repository,
    required this.requireCurrent,
    required this.requireBinding,
    required this.gateway,
    required this.catchUpEvents,
  });

  final DriftHermesMessengerRepository repository;
  final void Function() requireCurrent;
  final void Function(String) requireBinding;
  final Future<HermesE2eGateway> Function(String) gateway;
  final Future<void> Function(String, HermesE2eGateway) catchUpEvents;

  Future<void> discardRecovery(int localMessageId) async {
    requireCurrent();
    final started = DateTime.now();
    AppLogger.instance.event(
      LogEvents.apiHermesCrashDiscardStarted,
      fields: {
        'stage': LogValue.token('crash_discard'),
        'messageId': LogValue.ref(LogRef.opaque(localMessageId.toString())),
      },
    );
    try {
      final target = await repository.prepareCrashDiscard(localMessageId);
      requireBinding(target.address.gatewayId);
      final actor = await gateway(target.address.gatewayId);
      final reply = await actor.request('recovery_discard', {
        'conversationId': target.address.remoteConversationId,
        'requestId': target.requestId,
      });
      if (reply['requestId'] != target.requestId) protocolFail('forbidden');
      AppLogger.instance.event(
        reply['state'] != 'unknown'
            ? LogEvents.apiHermesCrashDiscardOk
            : LogEvents.apiHermesCrashDiscardDegraded,
        fields: {
          'stage': LogValue.token('crash_discard'),
          'messageId': LogValue.ref(LogRef.opaque(localMessageId.toString())),
          'gateway': LogValue.ref(LogRef.gateway(target.address.gatewayId)),
          'requestId': LogValue.ref(LogRef.opaque(target.requestId)),
          'state': LogValue.token(reply['state'] as String),
          'elapsedMs': LogValue.elapsed(DateTime.now().difference(started)),
          if (reply['state'] == 'unknown') ...{
            'errorRuntimeType': LogValue.errorType(
              const HermesTurnInterruptedException(),
            ),
            'errorCode': LogValue.errorCode(AppErrorCode.hermesTurnInterrupted),
          },
        },
      );
    } on Object catch (error) {
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.apiHermesCrashDiscardTimedOut
            : LogEvents.apiHermesCrashDiscardDegraded,
        fields: {
          'stage': LogValue.token('crash_discard'),
          'messageId': LogValue.ref(LogRef.opaque(localMessageId.toString())),
          'elapsedMs': LogValue.elapsed(DateTime.now().difference(started)),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
          ...connectorRefusalFields(error),
        },
      );
      rethrow;
    } finally {
      await repository.finishCrashDiscard(localMessageId);
    }
  }

  Future<HermesPromptAnswerActionResult> answerPrompt({
    required int promptLocalMessageId,
    required String optionId,
  }) async {
    final shown = hermesShownPrompt;
    final target = await repository.loadPromptAnswerTarget(
      promptLocalMessageId,
    );
    final version = shown?.promptVersion;
    final blocked = version == null || shown == null
        ? 'prompt_not_shown'
        : shown.promptId != target.prompt.promptId
        ? 'prompt_not_shown'
        : version != target.prompt.promptVersion
        ? 'prompt_version_changed'
        : target.prompt.state != HermesPromptState.open
        ? 'prompt_not_open'
        : target.prompt.ownerEvidence != HermesPromptOwnerEvidence.matching
        ? 'prompt_owner_changed'
        : target.prompt.selectedOptionId != null ||
              (target.prompt.pendingAnswer != null &&
                  (!hermesShownAnswerRetry ||
                      target.prompt.pendingAnswer!.optionId != optionId ||
                      target.prompt.pendingAnswer!.state ==
                          HermesPromptPendingState.sending))
        ? 'answer_pending'
        : !target.prompt.options.any((option) => option.id == optionId)
        ? 'option_not_permitted'
        : !target.localPreparationReady
        ? 'readiness_not_ready'
        : null;
    if (blocked != null) {
      return HermesPromptAnswerActionResult(
        state:
            shown?.multiSelect != null &&
                const {
                  'prompt_not_open',
                  'prompt_version_changed',
                }.contains(blocked)
            ? HermesPromptAnswerActionState.unavailable
            : HermesPromptAnswerActionState.notAttempted,
        reason: blocked,
      );
    }
    final actor = await gateway(target.gatewayId);
    final s = await actor.transport.protocol.store.readSnapshot();
    final scope = protocolMap(s['appScope']);
    final attempt = await repository.preparePromptAnswer(
      target: target,
      optionId: optionId,
      deviceId: scope['deviceId'] as String,
      deviceGeneration: scope['deviceGeneration'] as String,
    );
    if (!attempt.claimed) {
      return HermesPromptAnswerActionResult(
        state: HermesPromptAnswerActionState.notAttempted,
        reason: 'answer_pending',
        answerId: attempt.answerId,
      );
    }
    try {
      final address = await repository.loadConversationAddress(
        (await repository.promptConversationId(promptLocalMessageId)),
      );
      if (address.value == null) {
        protocolFail('forbidden');
      }
      final result = await actor.request('actions', {
        'type': 'answer_prompt',
        'channelId': address.value!.rootChannelId,
        'conversationId': address.value!.remoteConversationId,
        'answerId': attempt.answerId,
        'promptMessageId': target.promptMessageId,
        'promptId': shown!.promptId,
        'optionId': optionId,
        if (shown.multiSelect != null && hermesShownAnswerText != null)
          'answerText': hermesShownAnswerText,
        'promptVersion': version,
      }, requestId: attempt.answerId.replaceAll('-', ''));
      if (result['type'] != 'prompt_answer_accepted' ||
          result['promptId'] != shown.promptId ||
          result['answerId'] != attempt.answerId ||
          result['promptVersion'] != version ||
          result['promptMessageId'] != target.promptMessageId ||
          result['optionId'] != optionId ||
          result['gatewayId'] != target.gatewayId ||
          result['conversationId'] != address.value!.remoteConversationId ||
          result['channelId'] != address.value!.rootChannelId) {
        protocolFail('forbidden');
      }
      await repository.finishPromptAnswerAttempt(
        attempt,
        HermesPromptAnswerOutcome.accepted(
          eventId: result['eventId'] as String,
          sequence: result['sequence'] as int,
        ),
      );
      return HermesPromptAnswerActionResult(
        state: shown.multiSelect == null
            ? HermesPromptAnswerActionState.submitted
            : HermesPromptAnswerActionState.submitUnknown,
        reason: shown.multiSelect == null
            ? 'submitted'
            : 'native_settlement_pending',
        answerId: attempt.answerId,
      );
    } on Object catch (error) {
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.apiHermesConnectTimedOut
            : LogEvents.apiHermesConnectDegraded,
        fields: {
          'stage': LogValue.token('prompt_answer'),
          'gateway': LogValue.ref(LogRef.gateway(target.gatewayId)),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
          'reason': LogValue.token(e2eFailureReason(error)),
          ...connectorRefusalFields(error),
        },
      );
      final refusal = error is HermesE2eRemoteRefusal && error.isDeterministic
          ? error
          : null;
      final outdated = const {
        'prompt_outdated',
        'prompt_not_open',
      }.contains(refusal?.connectorCode);
      await repository.finishPromptAnswerAttempt(
        attempt,
        refusal == null
            ? const HermesPromptAnswerOutcome.unknown()
            : HermesPromptAnswerOutcome.rejected(
                HermesPromptAnswerFailureReason.knownRejection,
                promptOutdated: outdated,
              ),
      );
      if (outdated) await _refreshPrompt(attempt, actor);
      return HermesPromptAnswerActionResult(
        state: refusal == null
            ? HermesPromptAnswerActionState.submitUnknown
            : outdated
            ? HermesPromptAnswerActionState.unavailable
            : HermesPromptAnswerActionState.failed,
        answerId: attempt.answerId,
        reason: refusal?.connectorCode ?? 'delivery_uncertain',
        connectorCode: refusal?.connectorCode,
        error: error,
      );
    }
  }

  Future<String?> settlePromptReply(
    String id,
    Map<String, dynamic> state,
    Map<String, dynamic> payload,
  ) async {
    final body = protocolMap(payload['body']);
    if (payload['operation'] != 'actions_result' ||
        body['type'] != 'prompt_answer_accepted') {
      return null;
    }
    final attempt = await repository.loadPendingPromptAnswerReceipt(
      gatewayId: id,
      promptMessageId: body['promptMessageId'] as String,
    );
    if (attempt == null) return 'no_match';
    final watch = Stopwatch()..start();
    final address = (await repository.loadConversationAddress(
      await repository.promptConversationId(attempt.target.localMessageId),
    )).value;
    final scope = protocolMap(state['appScope']);
    final matches =
        attempt.answerId == body['answerId'] &&
        payload['request_id'] == attempt.answerId.replaceAll('-', '') &&
        attempt.deviceId == scope['deviceId'] &&
        attempt.deviceGeneration == scope['deviceGeneration'] &&
        body['gatewayId'] == id &&
        body['channelId'] == address?.rootChannelId &&
        body['conversationId'] == address?.remoteConversationId &&
        body['promptId'] == attempt.target.prompt.promptId &&
        body['promptVersion'] == attempt.target.prompt.promptVersion &&
        body['optionId'] == attempt.optionId;
    if (!matches) {
      AppLogger.instance.event(
        LogEvents.apiHermesPromptReconciliationBlocked,
        fields: {
          'gateway': LogValue.ref(LogRef.gateway(id)),
          'answer': LogValue.ref(LogRef.opaque(attempt.answerId)),
          'reason': LogValue.token('answer_identity_mismatch'),
          'durationMs': LogValue.elapsed(watch.elapsed),
          'errorRuntimeType': LogValue.errorType(const FormatException()),
          'errorCode': LogValue.errorCode(AppErrorCode.hermesSendRefused),
        },
      );
      return 'no_match';
    }
    requireBinding(id);
    final settled = await repository.finishPromptAnswerAttempt(
      attempt,
      HermesPromptAnswerOutcome.accepted(
        eventId: body['eventId'] as String,
        sequence: body['sequence'] as int,
      ),
    );
    AppLogger.instance.event(
      LogEvents.apiHermesPromptReconciliationOk,
      fields: {
        'gateway': LogValue.ref(LogRef.gateway(id)),
        'answer': LogValue.ref(LogRef.opaque(attempt.answerId)),
        'settled': LogValue.flag(settled),
        'durationMs': LogValue.elapsed(watch.elapsed),
      },
    );
    return settled ? 'settled_prompt' : 'no_match';
  }

  Future<void> _refreshPrompt(
    HermesPromptAnswerAttempt attempt,
    HermesE2eGateway actor,
  ) async {
    final id = attempt.target.gatewayId;
    final watch = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.apiHermesPromptRefreshStarted,
      fields: {
        'gateway': LogValue.ref(LogRef.gateway(id)),
        'answer': LogValue.ref(LogRef.opaque(attempt.answerId)),
      },
    );
    try {
      final state = await actor.transport.protocol.store.readSnapshot();
      final scope = protocolMap(state['appScope']);
      final saved = await repository.loadGatewayRecovery(id);
      if (saved == null || !saved.isReady) protocolFail('recovery_blocked');
      var after = attempt.target.appliedSequence;
      var repaired = 0;
      for (var page = 0; page < 4; page++) {
        // A newer version may already have been quarantined before the refusal.
        // Replay from the reviewed projection, without moving receive/ACK back.
        final body = await actor.request('events', {
          'query': {
            'protocolVersion': 3,
            'accept': hermesRelaySupportedCapabilities
                .map((c) => c.wireName)
                .join(','),
            ...scope,
            'after': after,
            'limit': 100,
          },
        });
        if (body['deviceGeneration'] != scope['deviceGeneration']) {
          protocolFail('forbidden');
        }
        if (body['kind'] == 'gap') protocolFail('sequence_gap');
        final events = (body['events'] as List).map(protocolMap).toList();
        if (events.isEmpty) break;
        var found = false;
        for (final event in events) {
          if (event['messageId'] != attempt.target.promptMessageId ||
              event['metadata']['contentKind'] != 'prompt') {
            continue;
          }
          final parsed = hermesE2eRemoteEvent(event, id);
          if (await repository.applyOutdatedPromptRefresh(attempt, parsed)) {
            repaired++;
          }
          found =
              found ||
              parsed.prompt?.promptVersion !=
                  attempt.target.prompt.promptVersion;
        }
        if (found) break;
        final next = events.last['sequence'] as int;
        if (next <= after) protocolFail('sequence_gap');
        after = next;
      }
      await catchUpEvents(id, actor);
      AppLogger.instance.event(
        LogEvents.apiHermesPromptRefreshOk,
        fields: {
          'gateway': LogValue.ref(LogRef.gateway(id)),
          'answer': LogValue.ref(LogRef.opaque(attempt.answerId)),
          'repaired': LogValue.count(repaired),
          'durationMs': LogValue.elapsed(watch.elapsed),
        },
      );
    } on Object catch (error) {
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.apiHermesPromptRefreshTimedOut
            : LogEvents.apiHermesPromptRefreshFailed,
        fields: {
          'gateway': LogValue.ref(LogRef.gateway(id)),
          'durationMs': LogValue.elapsed(watch.elapsed),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(
            AppErrorCode.hermesPromptAnswerFailed,
          ),
          ...connectorRefusalFields(error),
        },
      );
    }
  }

  Future<HermesLiveStopResult> requestLiveStop({
    required int conversationId,
  }) async {
    final address = (await repository.loadConversationAddress(
      conversationId,
    )).value;
    if (address == null) {
      return const HermesLiveStopResult(
        state: HermesLiveStopState.unavailable,
        clientActionId: null,
      );
    }
    final id = const Uuid().v4();
    try {
      final result = await (await gateway(address.gatewayId))
          .request('actions', {
            'type': 'stop_run',
            'channelId': address.rootChannelId,
            'conversationId': address.remoteConversationId,
            'clientActionId': id,
          }, requestId: id.replaceAll('-', ''));
      if (result['clientActionId'] != id ||
          result['channelId'] != address.rootChannelId ||
          result['conversationId'] != address.remoteConversationId ||
          result['gatewayId'] != address.gatewayId ||
          result['state'] != 'requested') {
        protocolFail('forbidden');
      }
      return HermesLiveStopResult(
        state: HermesLiveStopState.requested,
        clientActionId: id,
      );
    } on Object catch (error) {
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.apiHermesConnectTimedOut
            : LogEvents.apiHermesConnectDegraded,
        fields: {
          'stage': LogValue.token('live_stop'),
          'gateway': LogValue.ref(LogRef.gateway(address.gatewayId)),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
          'reason': LogValue.token(e2eFailureReason(error)),
          ...connectorRefusalFields(error),
        },
      );
      return HermesLiveStopResult(
        state: HermesLiveStopState.unknown,
        clientActionId: id,
      );
    }
  }
}
