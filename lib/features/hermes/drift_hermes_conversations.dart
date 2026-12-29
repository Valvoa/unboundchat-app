// SPDX-License-Identifier: MIT
part of 'drift_hermes_messenger_repository.dart';

/// Only the authenticated E2E snapshot reader grants skip-and-drain authority.
/// Direct repository callers keep the strict, atomic rejection contract.
extension HermesConversationSnapshotQuarantine
    on DriftHermesMessengerRepository {
  /// Applies valid descriptors atomically while recording each semantic refusal.
  /// Storage and epoch failures keep their existing rejection policy.
  Future<HermesConversationResult<void>> applyConversationSnapshotQuarantining(
    HermesConversationSnapshot snapshot, {
    required HermesConversationDescriptorQuarantine quarantine,
    bool complete = true,
  }) => _applyConversationSnapshot(
    snapshot,
    complete: complete,
    quarantine: quarantine,
  );
}

extension _DriftHermesConversations on DriftHermesMessengerRepository {
  HermesConversationStore _createConversationStore() => HermesConversationStore(
    _context,
    _e2eStore,
    HermesConversationStoreHooks(
      validateDisplayName: _validateDisplayName,
      queueLocalMessage: _queueLocalMessage,
      historyDiagnostics: () => historyDiagnostics,
    ),
  );

  Future<void> _renameConversationLocally(int conversationId, String title) =>
      _conversationStore.renameConversationLocally(conversationId, title);

  Future<HermesConversationResult<HermesConversationDraft>> _createDraft(
    String gatewayId,
  ) => _conversationStore.createDraft(gatewayId);

  Future<bool> _conversationSendBlocked(int id) =>
      _conversationStore.conversationSendBlocked(id);

  Future<HermesConversationResult<void>> _applyConversationSnapshot(
    HermesConversationSnapshot snapshot, {
    required bool complete,
    HermesConversationDescriptorQuarantine? quarantine,
  }) => _conversationStore.applyConversationSnapshot(
    snapshot,
    complete: complete,
    quarantine: quarantine,
  );

  Future<void> _applyConversationDescriptor(
    HermesGatewayAccount gateway,
    HermesConversationSnapshotEntry entry, {
    HermesConversationDescriptorQuarantine? quarantine,
    bool reconcileMutations = true,
  }) => _conversationStore.applyConversationDescriptor(
    gateway,
    entry,
    quarantine: quarantine,
    reconcileMutations: reconcileMutations,
  );

  Future<HermesConversationResult<HermesConversationMutation>>
  _persistConversationMutation(int id, {required String kind, String? title}) =>
      _conversationStore.persistConversationMutation(
        id,
        kind: kind,
        title: title,
      );

  Future<String?> _conversationDeleteRemoteBlockCode(
    int id, {
    String? legacyRecipientId,
  }) => _conversationStore.conversationDeleteRemoteBlockCode(
    id,
    legacyRecipientId: legacyRecipientId,
  );

  Future<bool> _hasUnreferencedMedia() =>
      _conversationStore.hasUnreferencedMedia();

  Future<void> _deleteConversationLocally(int conversationId) =>
      _conversationStore.deleteConversationLocally(conversationId);
}
