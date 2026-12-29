// SPDX-License-Identifier: MIT
import '../../shared/providers/connectivity_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/local_data/local_data_identity.dart';
import '../../core/errors/exceptions.dart';
import '../../core/local_data/local_data_partition_controller.dart';
import '../../services/hermes/hermes_relay_providers.dart';
import '../../services/hermes/hermes_relay_session.dart';
import '../../services/hermes/hermes_transfer_admission.dart';
import 'hermes_messenger_provider.dart';
import '../models/data/providers/recent_agents_provider.dart';
import 'hermes_media.dart';
import 'hermes_transfer_queue.dart';
import '../e2e/data/e2e_gateway_providers.dart';
import '../e2e/data/e2e_runtime_provider.dart';

/// Starts the transport outside the draft transaction, whose queue admission
/// depends on the same qualified session. Discovery alone never admits a send.
final hermesPrepareConversationProvider =
    Provider<Future<void> Function(String)>((ref) {
      final identity = ref.watch(localDataIdentityProvider);
      final barrier = ref.watch(localDataWorkAdmissionBarrierProvider);
      final generation = barrier.graphGeneration;
      void current() {
        if (!ref.mounted || ref.read(localDataIdentityProvider) != identity) {
          throw StateError('conversation_owner_changed');
        }
        barrier.requireGeneration(identity, generation);
      }

      return (gatewayId) async {
        current();
        ref.read(connectivityRefreshProvider)();
        ref.read(hermesRelaySendRequestedProvider.notifier).state = true;
        final repository = ref.read(hermesMessengerConversationsProvider);
        // Qualified in-memory admission already belongs to the current
        // recipient. Keep ordinary first sends independent of HTTP catch-up.
        if (repository != null &&
            repository.hasUsableConversationRoot(gatewayId)) {
          return;
        }
        final pins = await ref.read(hermesE2eGatewayStoreProvider).gateways();
        current();
        if (pins.containsKey(gatewayId)) {
          final runtime = await ref.read(hermesE2eRuntimeProvider.future);
          current();
          await runtime.prepareConversation(gatewayId);
        } else {
          final subscription = ref.listen(
            hermesRelaySessionProvider,
            (_, _) {},
          );
          try {
            final session = await ref.read(hermesRelaySessionProvider.future);
            current();
            if (session == null) {
              throw StateError('conversation_creation_unavailable');
            }
            await session.prepareConversation(gatewayId);
          } finally {
            subscription.close();
          }
        }
        current();
      };
    });

/// Holds the original account, route and recipient through one foreground send.
final class HermesForegroundSend {
  HermesForegroundSend._(
    this._queue,
    this._attempt,
    this._admitQueue,
    this._recordRecent,
  );
  final Future<void> Function() _recordRecent;
  final HermesQueueTransferOwner _queue;
  final HermesTransferAttempt _attempt;
  final Future<void> Function() _admitQueue;
  bool _queueAdmitted = false;

  Future<T> queue<T>(Future<T> Function() action) async {
    if (_queueAdmitted) throw StateError('Hermes send already admitted');
    _queueAdmitted = true;
    await _admitQueue();
    final result = await withHermesOwnedQueue(_queue, action);
    await _recordRecent();
    return result;
  }

  Future<T> dispatch<T>(Future<T> Function() action) async {
    await _attempt.verify();
    _attempt.verifyCurrent();
    return withHermesTransferAttempt(_attempt, action);
  }
}

/// Checks only local ownership and the chosen gateway's registered recipient.
Future<HermesForegroundSend> prepareHermesSend(
  ProviderContainer container,
  int conversationId, {
  required bool Function() callerIsCurrent,
  bool recordRecent = true,
  void Function(HermesSendAdmissionStage stage, Object error)? onFailure,
}) async {
  var stage = HermesSendAdmissionStage.identity;
  try {
    final identity = container.read(localDataIdentityProvider);
    final recents = recordRecent
        ? container.read(recentAgentsProvider.notifier)
        : null;
    final authority = container.read(hermesAccountAuthorityProvider);
    final barrier = container.read(localDataWorkAdmissionBarrierProvider);
    final admissionGeneration = barrier.graphGeneration;
    void partitionCurrent() {
      try {
        barrier.requireGeneration(identity, admissionGeneration);
        final lease = barrier.acquire(identity);
        lease.release();
      } on LocalDataWorkAdmissionException {
        throw const HermesMessengerException(
          HermesMessengerFailure.gatewayEpochMismatch,
        );
      }
    }

    final relay = container.read(hermesRelayClientProvider);
    final repository = container.read(hermesMessengerRepositoryProvider);
    final recovery = container.read(hermesRecoveryRepositoryProvider);
    void accountCurrent() {
      if (container.read(localDataIdentityProvider) != identity ||
          !identical(
            container.read(hermesAccountAuthorityProvider),
            authority,
          ) ||
          !identical(container.read(hermesRelayClientProvider), relay) ||
          !identical(
            container.read(hermesMessengerRepositoryProvider),
            repository,
          ) ||
          !identical(
            container.read(hermesRecoveryRepositoryProvider),
            recovery,
          )) {
        throw const HermesMessengerException(
          HermesMessengerFailure.gatewayEpochMismatch,
        );
      }
    }

    void current() {
      final operationStage = stage;
      stage = HermesSendAdmissionStage.identity;
      accountCurrent();
      stage = HermesSendAdmissionStage.partition;
      partitionCurrent();
      stage = HermesSendAdmissionStage.lifetime;
      if (!callerIsCurrent()) {
        throw const HermesMessengerException(
          HermesMessengerFailure.gatewayEpochMismatch,
        );
      }
      stage = operationStage;
    }

    current();
    container.read(connectivityRefreshProvider)();
    stage = HermesSendAdmissionStage.binding;
    final chosen = await repository.loadConversationBinding(conversationId);
    current();
    final pinned = await container
        .read(hermesE2eGatewayStoreProvider)
        .gateways();
    stage = HermesSendAdmissionStage.recovery;
    if (pinned.values.any((r) => r['legacySource'] == chosen.gatewayId)) {
      throw const HermesMessengerException(
        HermesMessengerFailure.recoveryBlocked,
      );
    }
    final encrypted = pinned.containsKey(chosen.gatewayId);
    current();
    if (encrypted) {
      stage = HermesSendAdmissionStage.runtimeNotReady;
      await container.read(hermesE2eRuntimeProvider.future);
      current();
    }
    stage = HermesSendAdmissionStage.recovery;
    if (relay == null && !encrypted) {
      throw const HermesMessengerException(
        HermesMessengerFailure.recoveryBlocked,
      );
    }
    if (!encrypted) {
      container.read(hermesRelaySendRequestedProvider.notifier).state = true;
    }
    stage = HermesSendAdmissionStage.binding;
    final conversation = await repository.loadConversationBinding(
      conversationId,
    );
    current();
    stage = HermesSendAdmissionStage.recovery;
    final recipient = await recovery.loadGatewayRecovery(
      conversation.gatewayId,
    );
    current();
    if (recipient == null ||
        !recipient.isReady ||
        recipient.deviceGeneration == null) {
      throw const HermesMessengerException(
        HermesMessengerFailure.recoveryBlocked,
      );
    }
    Future<void> verify() async {
      current();
      final next = await repository.loadConversationBinding(conversationId);
      current();
      final nextRecipient = await recovery.loadGatewayRecovery(
        conversation.gatewayId,
      );
      current();
      if (next.gatewayId != conversation.gatewayId ||
          next.channelId != conversation.channelId ||
          nextRecipient == null ||
          !nextRecipient.isReady ||
          nextRecipient.recipientId != recipient.recipientId ||
          nextRecipient.deviceGeneration != recipient.deviceGeneration) {
        throw const HermesMessengerException(
          HermesMessengerFailure.gatewayEpochMismatch,
        );
      }
    }

    return HermesForegroundSend._(
      HermesQueueTransferOwner(
        gatewayId: conversation.gatewayId,
        channelId: conversation.channelId,
        deviceId: recipient.recipientId,
        deviceGeneration: recipient.deviceGeneration,
        // An admitted transaction settles in its captured repository even when
        // newer UI intent replaces providers; an account switch still fences it.
        verifyCurrent: () {
          partitionCurrent();
          if (container.read(localDataIdentityProvider) != identity ||
              !identical(
                container.read(hermesAccountAuthorityProvider),
                authority,
              )) {
            throw const HermesMessengerException(
              HermesMessengerFailure.gatewayEpochMismatch,
            );
          }
        },
      ),
      HermesTransferAttempt(
        gatewayId: conversation.gatewayId,
        verify: verify,
        verifyCurrent: current,
      ),
      verify,
      () async {
        if (recents != null) {
          await recordRecentAgent(
            recents,
            conversation.gatewayId,
            isCurrent: () {
              accountCurrent();
              partitionCurrent();
              return true;
            },
          );
        }
      },
    );
  } on Object catch (error) {
    onFailure?.call(stage, error);
    rethrow;
  }
}

/// The unsaved composer uses the saved composer's exact queue admission.
/// A null asset is text left after a partially queued attachment batch.
final hermesDraftMessageSenderProvider = Provider<HermesDraftMessageSender>(
  (ref) => sendHermesDraftMessage,
);

typedef HermesDraftMessageSender =
    Future<int> Function(
      ProviderContainer container,
      String gatewayId,
      int? conversationId,
      HermesStoredMedia? asset,
      String caption,
      bool Function() isCurrent,
    );

Future<int> sendHermesDraftMessage(
  ProviderContainer container,
  String gatewayId,
  int? conversationId,
  HermesStoredMedia? asset,
  String caption,
  bool Function() isCurrent,
) async {
  final identity = container.read(localDataIdentityProvider);
  final recents = container.read(recentAgentsProvider.notifier);
  final barrier = container.read(localDataWorkAdmissionBarrierProvider);
  final generation = barrier.graphGeneration;
  final repository = container.read(hermesMessengerRepositoryProvider);
  final conversations = container.read(hermesMessengerConversationsProvider);
  if (conversations == null) {
    throw StateError('conversation_storage_unavailable');
  }
  void current() {
    barrier.requireGeneration(identity, generation);
    if (!isCurrent() ||
        container.read(localDataIdentityProvider) != identity ||
        !identical(
          container.read(hermesMessengerRepositoryProvider),
          repository,
        )) {
      throw const HermesMessengerException(
        HermesMessengerFailure.gatewayEpochMismatch,
      );
    }
  }

  current();
  final lease = barrier.acquire(identity);
  try {
    // Start the mailbox owner before opening the draft transaction. Its startup
    // may need its own database work and must not wait behind our transaction.
    if (conversationId == null) {
      await container.read(hermesPrepareConversationProvider)(gatewayId);
      current();
    }
    Future<void> queue(int id) async {
      final binding = await repository.loadConversationBinding(id);
      current();
      if (binding.gatewayId != gatewayId) {
        throw const HermesMessengerException(
          HermesMessengerFailure.gatewayEpochMismatch,
        );
      }
      final owner = await prepareHermesSend(
        container,
        id,
        recordRecent: false,
        callerIsCurrent: () {
          current();
          return true;
        },
      );
      current();
      await owner.queue(
        () => asset == null
            ? repository.queueText(conversationId: id, text: caption)
            : (repository as HermesMediaTransferRepository).queueMedia(
                conversationId: id,
                asset: asset.version,
                caption: caption,
              ),
      );
    }

    if (conversationId != null) {
      await queue(conversationId);
      await recordRecentAgent(
        recents,
        gatewayId,
        isCurrent: () {
          barrier.requireGeneration(identity, generation);
          return container.read(localDataIdentityProvider) == identity;
        },
      );
      return conversationId;
    }
    final result = await conversations.createConversationWithFirstMessage(
      gatewayId,
      queue,
    );
    if (result.value == null) {
      throw StateError(result.code ?? 'conversation_creation_unconfirmed');
    }
    await recordRecentAgent(
      recents,
      gatewayId,
      isCurrent: () {
        barrier.requireGeneration(identity, generation);
        return container.read(localDataIdentityProvider) == identity;
      },
    );
    return result.value!.localConversationId;
  } finally {
    lease.release();
  }
}
