// SPDX-License-Identifier: MIT
const _localConversationReferencePrefix = 'local-conversation:';

/// A device-local cost-event attribution key used until cloud sync reserves
/// the conversation's real sync ID.
///
/// The sync queue replaces this value transactionally when it assigns the
/// conversation sync ID, so the local reference is never a cloud identity.
String localCostConversationReference(int conversationId) =>
    '$_localConversationReferencePrefix$conversationId';

/// Returns the local conversation ID encoded by [reference], if any.
int? localConversationIdFromCostReference(String? reference) {
  if (reference == null ||
      !reference.startsWith(_localConversationReferencePrefix)) {
    return null;
  }
  return int.tryParse(
    reference.substring(_localConversationReferencePrefix.length),
  );
}
