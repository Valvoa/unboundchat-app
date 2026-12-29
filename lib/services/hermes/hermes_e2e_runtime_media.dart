// SPDX-License-Identifier: MIT
part of 'hermes_e2e_runtime.dart';

extension _HermesE2eRuntimeMedia on HermesE2eRuntime {
  Future<String> _mediaStorageId(SecureProtocolStore store, String fileId) =>
      _media.mediaStorageId(store, fileId);

  Future<String> _mediaWireId(SecureProtocolStore store, String localId) =>
      _media.mediaWireId(store, localId);

  Future<void> _sendMedia(
    HermesOutboxAttemptFence attempt,
    HermesE2eGateway actor,
  ) => _media.sendMedia(attempt, actor);

  Future<HermesRemoteEvent> _receiveMedia(
    HermesRemoteEvent event,
    HermesGatewayRecoverySnapshot saved,
    SecureProtocolStore store,
    HermesE2eTransport transport,
  ) => _media.receiveMedia(event, saved, store, transport);

  Future<void> _cancelMedia(String id, HermesE2eGateway actor) =>
      _media.cancelMedia(id, actor);
}

/// Routes the existing Skip and retry controls through device-key authority.
extension HermesE2eMediaControls on HermesE2eRuntime {
  Future<void> updateMediaReceipt(
    HermesPendingMediaFile file, {
    required bool decline,
    required void Function() requireCaller,
  }) => _media.updateMediaReceipt(
    file,
    decline: decline,
    requireCaller: requireCaller,
  );
}
