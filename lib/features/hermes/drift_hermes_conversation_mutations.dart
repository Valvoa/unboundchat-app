// SPDX-License-Identifier: MIT
part of 'drift_hermes_messenger_repository.dart';

mixin _DriftHermesConversationMutations
    implements HermesConversationRepository, HermesGuardedConversationDelete {
  HermesConversationStore get _conversationStore;
  HermesE2eStore get _e2eStore;

  @override
  HermesDeleteAdmissions get deleteAdmissions =>
      _conversationStore.deleteAdmissions;

  @override
  Future<HermesConversationResult<HermesConversationMutation>>
  persistGuardedConversationDelete(
    int id, {
    required bool Function() canWrite,
    HermesDeleteExpectation? expected,
    bool allowLocalDraft = false,
  }) => _conversationStore.persistConversationMutation(
    id,
    kind: 'delete',
    canWrite: canWrite,
    expected: expected,
    allowLocalDraft: allowLocalDraft,
  );

  @override
  void setE2eGateways(Set<String> ids) => _e2eStore.setE2eGateways(ids);

  @override
  Future<HermesConversationAddress?> conversationMutationAddress(int id) =>
      _conversationStore.conversationMutationAddress(id);

  @override
  Future<List<HermesConversationMutationData>> pendingConversationMutations(
    String gatewayId,
  ) => _conversationStore.pendingConversationMutations(gatewayId);

  @override
  Future<HermesConversationMutationData?> claimConversationMutation(
    String actionId, {
    bool dispatchesGuardedDelete = false,
    int? selectedFence,
  }) => _conversationStore.claimConversationMutation(
    actionId,
    dispatchesGuardedDelete: dispatchesGuardedDelete,
    selectedFence: selectedFence,
  );

  @override
  Future<bool> finishConversationMutation(
    HermesConversationMutationData attempt, {
    required HermesConversationOutcome outcome,
    HermesConversationSnapshotEntry? descriptor,
    bool deleteDispatchRefused = false,
  }) => _conversationStore.finishConversationMutation(
    attempt,
    outcome: outcome,
    descriptor: descriptor,
    deleteDispatchRefused: deleteDispatchRefused,
  );

  @override
  Future<void> resumeConversationTitle(String actionId) =>
      _conversationStore.resumeConversationTitle(actionId);

  @override
  Stream<HermesConversationResult<HermesConversationMutation>?>
  watchConversationMutation(int id) =>
      _conversationStore.watchConversationMutation(id);

  @override
  Future<HermesConversationResult<HermesConversationMutation>?>
  loadConversationMutation(String clientActionId) =>
      _conversationStore.loadConversationMutation(clientActionId);
  @override
  Future<HermesQueuedText> queueModelOverride(
    int conversationId, {
    required String modelId,
    String? providerId,
  }) => _conversationStore.queueModelOverride(
    conversationId,
    modelId: modelId,
    providerId: providerId,
  );

  @override
  Stream<HermesRequestedModel?> watchRequestedModel(int conversationId) =>
      _conversationStore.watchRequestedModel(conversationId);
}
