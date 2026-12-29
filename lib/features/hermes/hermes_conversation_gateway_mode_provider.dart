// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../e2e/data/e2e_gateway_providers.dart';
import 'hermes_messenger_provider.dart';
import 'hermes_chat_lifecycle.dart';
import '../../services/hermes/hermes_relay_providers.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_events_hermes_chat_action.dart';
import '../../services/hermes/hermes_e2e_gateway_store.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../core/errors/exceptions.dart';
import '../../services/e2e/protocol/protocol.dart';

/// Reads the saved gateway pin, including while its transport is offline.
/// Send admission cannot resolve a conversation whose delete is pending.
final hermesConversationUsesE2eProvider = Provider<Future<bool> Function(int)>((
  ref,
) {
  final repository = ref.watch(hermesE2eRepositoryProvider);
  final pins = ref.watch(hermesE2eGatewayStoreProvider);
  return (id) async {
    final address = await repository.conversationMutationAddress(id);
    if (address == null) return false;
    return (await pins.gateways()).containsKey(address.gatewayId);
  };
});

/// Only local route facts are consulted; an absent/retired pin never permits
/// plaintext fallback. Temporary transport/storage failures preserve history.
final hermesConversationDeleteRemoteAvailableProvider =
    Provider<Future<bool> Function(int)>((ref) {
      final repository = ref.watch(hermesE2eRepositoryProvider);
      final pins = ref.watch(hermesE2eGatewayStoreProvider);
      final identity = ref.watch(localDataIdentityProvider);
      return (id) async {
        Never unavailable(String code, String reason) {
          final error = HermesConversationDeleteUnavailable(code);
          recordHermesChatActionEvent(
            LogEvents.uiHermesChatActionDegraded,
            operation: 'resolve_delete_recipient',
            conversationId: id,
            elapsed: Duration.zero,
            reason: reason,
            error: error,
            errorCode: code,
          );
          throw error;
        }

        final code = await repository.conversationDeleteRemoteBlockCode(id);
        if (code != null) throw HermesConversationDeleteUnavailable(code);
        final binding = await repository.loadConversationBinding(id);
        if ((await pins.gateways()).containsKey(binding.gatewayId)) {
          final record = await SecureProtocolStore(
            identity: identity,
            binding: binding.gatewayId,
            requireCurrent: pins.requireCurrent,
          ).readRecord();
          if (record.state == ProtocolRecordState.retired ||
              record.snapshot?['mailboxRemoved'] == true) {
            unavailable(
              AppErrorCode.hermesDeleteBindingMissing,
              record.state == ProtocolRecordState.retired
                  ? 'saved_binding_retired'
                  : 'saved_binding_revoked',
            );
          }
          return true;
        }
        try {
          await pins.requireLegacy(binding.gatewayId);
        } on HermesLegacyRouteBlocked catch (error) {
          // The lifecycle owns the diagnostic and local tombstone. Other
          // protected-storage errors do not prove the route has gone away.
          throw HermesConversationDeleteUnavailable(error.errorCode);
        }
        final recipient = await ref.read(
          hermesRelayLocalDeviceIdProvider.future,
        );
        final identityCode = await repository.conversationDeleteRemoteBlockCode(
          id,
          legacyRecipientId: recipient,
        );
        if (identityCode != null) {
          unavailable(identityCode, 'saved_recipient_missing');
        }
        // Legacy relay deletion requires an account. A Guest owns this saved
        // copy and can erase it without authorizing a remote mutation.
        if (identity.isGuest) {
          throw const HermesConversationDeleteUnavailable(
            AppErrorCode.syncAuthenticatedSessionMissing,
            reason: 'legacy_sign_in_required',
          );
        }
        return true;
      };
    });
