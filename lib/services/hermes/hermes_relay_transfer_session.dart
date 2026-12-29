// SPDX-License-Identifier: MIT
part of 'hermes_relay_session.dart';

extension _HermesRelaySendLifetime on HermesRelaySession {
  HermesTransferAttempt _beginTransferAttempt(
    HermesOutboxAttemptFence outbox,
    GatewaySession state,
    void Function() onReadinessChanged,
  ) {
    final deviceId = state.deviceId;
    final generation = state.deviceGeneration;
    final lifecycle = state.deviceLifecycleGeneration;
    final topology = state.topologyRevision;
    var previouslyAdmitted = false;
    void current() {
      _verifyIdentity();
      if (_disposed ||
          _accountUnavailable ||
          state.retired ||
          !identical(_gateways[outbox.gatewayId], state) ||
          state.deviceId != deviceId ||
          state.deviceGeneration != generation ||
          state.deviceLifecycleGeneration != lifecycle) {
        throw const HermesMessengerException(
          HermesMessengerFailure.gatewayEpochMismatch,
        );
      }
    }

    void ready() {
      try {
        current();
        if (_outbox.waitingForGateway(outbox.gatewayId) ||
            !state.outboxReady ||
            state.topologyRevision != topology ||
            !_gatewayPersistenceIsCurrent(state)) {
          throw const HermesMessengerException(
            HermesMessengerFailure.gatewayEpochMismatch,
          );
        }
      } on HermesMessengerException {
        // A later adapter retry can be refused after an earlier HTTP call
        // reached the relay. Only the first refusal proves an unsent claim.
        if (!previouslyAdmitted) onReadinessChanged();
        rethrow;
      }
    }

    return HermesTransferAttempt(
      gatewayId: outbox.gatewayId,
      verify: () async {
        ready();
        final lookup = _repository;
        if (lookup is! HermesConversationBindingLookup) {
          previouslyAdmitted = true;
          return;
        }
        final conversationId = await (lookup as HermesConversationBindingLookup)
            .findConversationId(
              gatewayId: outbox.gatewayId,
              channelId: outbox.channelId,
            );
        ready();
        if (conversationId == null) {
          throw const HermesMessengerException(
            HermesMessengerFailure.channelNotFound,
          );
        }
        final conversation = await _repository.loadConversationBinding(
          conversationId,
        );
        ready();
        if (conversation.gatewayId != outbox.gatewayId ||
            conversation.channelId != outbox.channelId) {
          throw const HermesMessengerException(
            HermesMessengerFailure.gatewayEpochMismatch,
          );
        }
        final repository = _repository;
        if (repository is HermesConversationRepository &&
            _protocolDescriptor?.protocolVersion == 3) {
          final address = await (repository as HermesConversationRepository)
              .loadConversationAddress(conversationId);
          ready();
          if (address.value == null ||
              address.value!.remoteConversationId != outbox.channelId ||
              address.value!.rootChannelId != outbox.rootChannelId) {
            throw const HermesMessengerException(
              HermesMessengerFailure.channelUnavailable,
            );
          }
        }
        previouslyAdmitted = true;
      },
      verifyCurrent: current,
    );
  }
}
