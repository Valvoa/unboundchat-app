// SPDX-License-Identifier: MIT
part of 'drift_hermes_messenger_repository.dart';

/// The journal deliberately shares its action UUID with the stock command.
/// Only the encrypted request identity needs a separate operation namespace.
extension HermesE2eTextRequestIdentity on DriftHermesMessengerRepository {
  Future<String> e2eTextRequestId(String clientMessageId) =>
      _e2eStore.e2eTextRequestId(clientMessageId);

  HermesE2eStore _createE2eStore() => HermesE2eStore(
    _context,
    _mediaStore,
    HermesE2eStoreHooks(
      loadGatewayDeliverySnapshot: loadGatewayDeliverySnapshot,
      loadGatewayRecovery: loadGatewayRecovery,
      adoptRecipient: adoptRecipient,
      outboxForLocalMessage: _outboxForLocalMessage,
      historyDiagnostics: () => historyDiagnostics,
    ),
  );
}
